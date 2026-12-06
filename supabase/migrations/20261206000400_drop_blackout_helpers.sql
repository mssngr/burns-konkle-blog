-- Cleanup after 20261206000200_remove_overnight_blackout.sql, which left private.in_blackout()
-- returning false and private.require_open_hours() as a no-op. Redefine every function that called
-- them (latest definitions, unchanged apart from dropping those calls and the calendars'
-- always-false 'blackout' key), then drop the two helpers. No behavior change.

create or replace function public.visit_calendar(p_type int, p_from date, p_days int default 7)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  hs time := (private.setting('visiting_hours') ->> 'start')::time;
  he time := (private.setting('visiting_hours') ->> 'end')::time;
  inc interval := make_interval(mins => (private.setting('increment_minutes'))::int);
  cutoff timestamptz := now() + make_interval(hours => (private.setting('cutoff_hours'))::int);
  cap int := (private.setting('weekly_cap'))::int;
  paused boolean := private.is_paused();
  types int[];
  from_ts timestamptz;
  to_ts timestamptz;
  out jsonb := '[]';
  weeks jsonb := '{}';
  d date;
  p timestamptz;
  st text;
  why text;
begin
  p_days := least(greatest(p_days, 1), 42);
  select array_agg(distinct x) into types
  from public.capacity_groups g, unnest(g.type_ids) x where p_type = any (g.type_ids);
  from_ts := p_from::timestamp at time zone private.tz();
  to_ts := (p_from + p_days)::timestamp at time zone private.tz();

  for d in select generate_series(p_from, p_from + p_days - 1, interval '1 day')::date loop
    if not weeks ? private.week_start(d::timestamp at time zone private.tz())::text then
      weeks := weeks || jsonb_build_object(private.week_start(d::timestamp at time zone private.tz())::text,
        cardinality(private.week_keys(private.week_start(d::timestamp at time zone private.tz()))));
    end if;
    for p in select generate_series((d + hs)::timestamp at time zone private.tz(),
                                    (d + he)::timestamp at time zone private.tz() - inc, inc) loop
      why := null;
      if paused then why := 'paused';
      elsif p < cutoff then why := 'closed';
      elsif private.is_blocked('visits', p, p + inc) then why := 'blocked';
      elsif (weeks ->> private.week_start(p)::text)::int >= cap then why := 'week_full';
      end if;
      if why is not null then st := 'red';
      elsif exists (select 1 from public.capacity_groups g where p_type = any (g.type_ids)
                    and private.peak(g.key, p, p + inc) >= g.max_people) then st := 'purple';
      elsif exists (select 1 from public.bookings b where b.status = 'submitted' and b.type_id = any (types)
                    and b.starts_at < p + inc and b.ends_at > p) then st := 'orange';
      elsif exists (select 1 from public.bookings b where b.status = 'draft' and b.type_id = any (types)
                    and b.starts_at < p + inc and b.ends_at > p) then st := 'yellow';
      elsif exists (select 1 from public.bookings b where b.status = 'approved' and b.type_id = any (types)
                    and b.starts_at < p + inc and b.ends_at > p) then st := 'blue';
      else st := 'green';
      end if;
      out := out || jsonb_build_object('t', p, 's', st, 'r', why);
    end loop;
  end loop;

  return jsonb_build_object(
    'type', p_type,
    'from', from_ts,
    'to', to_ts,
    'paused', paused,
    'weeks', weeks,
    'weekly_cap', cap,
    'slots', out);
end $$;

create or replace function public.create_visit_request(
  p_type int, p_starts_at timestamptz, p_ends_at timestamptz,
  p_name text, p_email text, p_phone text default null, p_consent boolean default false,
  p_offer_token text default null
) returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare
  vid uuid;
  b public.bookings;
  src uuid;
  src_b public.bookings;
  oid uuid;
begin
  if not coalesce(p_consent, false) then
    raise exception 'Please agree to receive emails about your request' using errcode = 'P0001';
  end if;
  vid := private.upsert_visitor(p_name, p_email, p_phone, p_consent);
  perform private.require_not_banned(vid);
  perform private.check_window(p_type, p_starts_at, p_ends_at, private.name_key(p_name));
  if p_offer_token is not null then
    select id into oid from public.offers where token = p_offer_token;
  end if;

  insert into public.bookings (type_id, visitor_id, profile_id, name, starts_at, ends_at, offer_id)
  values (p_type, vid, auth.uid(), trim(p_name), p_starts_at, p_ends_at, oid)
  returning * into b;

  -- Profile shortcut: copy rule agreements and general answers from a recent approved visit.
  src := private.recent_agreement_source(auth.uid());
  if src is not null then
    insert into public.rule_agreements (booking_id, rule_id, revision)
    select b.id, rule_id, revision from public.rule_agreements where booking_id = src;
    select * into src_b from public.bookings where id = src;
    update public.bookings
       set answers = jsonb_strip_nulls(jsonb_build_object('bring', src_b.answers ->> 'bring', 'notes', src_b.answers ->> 'notes')),
           attendees = src_b.attendees
     where id = b.id returning * into b;
  end if;

  perform private.email_guest('visit_saved', vid, private.booking_vars(b));
  perform private.email_family('family_visit_started', private.booking_vars(b));
  perform private.log('visit.started', format('%s started a request: %s, %s', b.name, (select name from public.booking_types where id = b.type_id), private.fmt_range(b.starts_at, b.ends_at)),
                      jsonb_build_object('booking_id', b.id), 'guest: ' || b.name);
  return jsonb_build_object('token', b.token, 'skipped_rules', src is not null);
end $$;

create or replace function public.submit_visit_request(p_token text) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare b public.bookings; t public.booking_types; approved boolean := false; flagged boolean;
begin
  b := private.booking_by_token(p_token);
  if b.status <> 'draft' then
    raise exception 'This request was already sent' using errcode = 'P0001';
  end if;
  perform private.require_not_banned(b.visitor_id);
  if not private.rules_complete(b.id) then raise exception 'Please agree to every rule first' using errcode = 'P0001'; end if;
  if not private.answers_complete(b) then raise exception 'Please answer every question first' using errcode = 'P0001'; end if;
  select * into t from public.booking_types where id = b.type_id;
  update public.bookings set status = 'submitted', submitted_at = now() where id = b.id returning * into b;
  flagged := private.flag_count(b.visitor_id) = 1;

  perform private.email_guest('visit_submitted', b.visitor_id, private.booking_vars(b));
  if flagged then
    perform private.email_family('family_flagged_request', private.booking_vars(b));
  elsif t.approval = 'acknowledge' then
    perform private.email_family('family_trip_submitted', private.booking_vars(b));
  else
    perform private.email_family('family_visit_ready', private.booking_vars(b));
  end if;
  perform private.log('visit.submitted', format('%s finished a request: %s, %s', b.name, t.name, private.fmt_range(b.starts_at, b.ends_at)),
                      jsonb_build_object('booking_id', b.id), 'guest: ' || b.name);

  -- A held (early) approval is released now that everything is finished.
  if b.preapproved_by is not null then
    begin
      approved := private.finalize_approval(b.id);
    exception when others then
      approved := false; -- stays orange; the family sees why on the dashboard
    end;
  end if;
  return jsonb_build_object('status', case when approved then 'approved' else 'submitted' end);
end $$;

create or replace function public.propose_visit_change(p_token text, p_starts_at timestamptz, p_ends_at timestamptz, p_attendees jsonb default null, p_note text default null)
returns void language plpgsql volatile security definer set search_path = '' as $$
declare b public.bookings; v jsonb; n int;
begin
  b := private.booking_by_token(p_token);
  if b.status not in ('submitted', 'approved') then
    raise exception 'Only a sent or approved request can be changed' using errcode = 'P0001';
  end if;
  perform private.require_not_banned(b.visitor_id);
  if exists (select 1 from public.booking_changes where booking_id = b.id and status = 'pending') then
    raise exception 'There''s already a change waiting for an answer' using errcode = 'P0001';
  end if;
  if p_starts_at = b.starts_at and p_ends_at = b.ends_at
     and (p_attendees is null or private.clean_attendees(p_attendees) = b.attendees) then
    raise exception 'That is the same as your current booking. Change the time or who''s coming first' using errcode = 'P0001';
  end if;
  perform private.check_change(b, p_starts_at, p_ends_at, p_attendees);
  insert into public.booking_changes (booking_id, proposed_by, starts_at, ends_at, attendees, note)
  values (b.id, 'guest', p_starts_at, p_ends_at, p_attendees, nullif(trim(coalesce(p_note, '')), ''));
  n := case when p_attendees is not null then jsonb_array_length(private.clean_attendees(p_attendees)) end;
  v := private.booking_vars(b) || jsonb_build_object(
    'old', private.fmt_range(b.starts_at, b.ends_at),
    'new', private.fmt_range(p_starts_at, p_ends_at) ||
           case when n is not null then format(', %s %s', n, case when n = 1 then 'person' else 'people' end) else '' end);
  perform private.email_family('family_change_requested', v);
  perform private.log('visit.change_requested', format('%s proposed a change: %s', b.name, v ->> 'new'),
                      jsonb_build_object('booking_id', b.id), 'guest: ' || b.name);
end $$;

create or replace function public.respond_visit_change(p_token text, p_accept boolean) returns void
language plpgsql volatile security definer set search_path = '' as $$
declare b public.bookings; c public.booking_changes;
begin
  b := private.booking_by_token(p_token);
  select * into c from public.booking_changes where booking_id = b.id and status = 'pending' and proposed_by <> 'guest';
  if not found then raise exception 'There''s no change waiting for you' using errcode = 'P0001'; end if;
  if p_accept then
    b := private.apply_change(c);
  end if;
  update public.booking_changes set status = case when p_accept then 'accepted' else 'declined' end,
         decided_at = now(), decided_by = 'guest' where id = c.id;

  perform private.email_family(case when p_accept then 'family_change_accepted' else 'family_change_declined' end,
                               private.booking_vars(b));
  perform private.log(case when p_accept then 'visit.change_accepted' else 'visit.change_declined' end,
                      format('%s %s the family''s proposed change', b.name, case when p_accept then 'accepted' else 'declined' end),
                      jsonb_build_object('booking_id', b.id), 'guest: ' || b.name);
end $$;

create or replace function public.meal_calendar(p_from date, p_days int default 14) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare out jsonb := '[]'; d date; s jsonb; m public.meal_signups; st text; why text; st_ts timestamptz; en_ts timestamptz;
begin
  p_days := least(greatest(p_days, 1), 62);
  for d in select generate_series(p_from, p_from + p_days - 1, interval '1 day')::date loop
    for s in select * from jsonb_array_elements(private.setting('meal_slots')) loop
      st_ts := private.meal_start(d, s ->> 'key');
      en_ts := private.meal_end(d, s ->> 'key');
      select * into m from public.meal_signups where date = d and slot_key = s ->> 'key' and status in ('draft', 'submitted', 'approved');
      why := null;
      if private.is_paused() then why := 'paused';
      elsif not exists (select 1 from public.meal_dates where date = d) then why := 'not_open';
      elsif private.is_blocked('meals', st_ts, en_ts) then why := 'blocked';
      elsif st_ts <= now() and m.id is null then why := 'past';
      end if;
      st := case
        when m.status = 'approved' then 'purple'
        when why is not null then 'red'
        when m.status = 'submitted' then 'orange'
        when m.status = 'draft' then 'yellow'
        else 'green' end;
      -- Red outranks everything except a booked slot that already happened or is locked in.
      if why in ('paused', 'blocked') and m.status <> 'approved' then st := 'red'; end if;
      out := out || jsonb_build_object('date', d, 'slot', s ->> 'key', 'label', s ->> 'label',
        'start', st_ts, 'end', en_ts, 's', st, 'r', why,
        'name', case when m.status = 'approved' then m.name end);
    end loop;
  end loop;
  return jsonb_build_object('slots', out, 'paused', private.is_paused());
end $$;

create or replace function public.create_meal_signup(p_date date, p_slot text, p_name text, p_email text, p_phone text default null,
                                          p_consent boolean default false, p_offer_token text default null)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare vid uuid; m public.meal_signups; oid uuid;
begin
  if not coalesce(p_consent, false) then
    raise exception 'Please agree to receive emails about your sign-up' using errcode = 'P0001';
  end if;
  if private.meal_slot(p_slot) is null then raise exception 'Please pick a slot' using errcode = 'P0001'; end if;
  if private.is_paused() then raise exception 'Sign-ups are paused right now. Please check back soon.' using errcode = 'P0001'; end if;
  if not exists (select 1 from public.meal_dates where date = p_date) then
    raise exception 'That date isn''t open for meals' using errcode = 'P0001';
  end if;
  if private.meal_start(p_date, p_slot) <= now() then raise exception 'That slot has already started' using errcode = 'P0001'; end if;
  if private.is_blocked('meals', private.meal_start(p_date, p_slot), private.meal_end(p_date, p_slot)) then
    raise exception 'That slot isn''t available' using errcode = 'P0001';
  end if;
  vid := private.upsert_visitor(p_name, p_email, p_phone, p_consent);
  perform private.require_not_banned(vid);
  if p_offer_token is not null then select id into oid from public.offers where token = p_offer_token; end if;
  begin
    insert into public.meal_signups (date, slot_key, visitor_id, name, offer_id)
    values (p_date, p_slot, vid, trim(p_name), oid) returning * into m;
  exception when unique_violation then
    raise exception 'Someone just took that slot. Please pick another.' using errcode = 'P0001';
  end;
  perform private.email_guest('meal_signup', vid, private.meal_vars(m));
  perform private.email_family('family_meal_signup', private.meal_vars(m));
  perform private.log('meal.signup', format('%s signed up for %s, %s', m.name, private.meal_vars(m) ->> 'slot', private.meal_vars(m) ->> 'date'),
                      jsonb_build_object('meal_id', m.id), 'guest: ' || m.name);
  return jsonb_build_object('token', m.token);
end $$;

create or replace function public.confirm_meal_signup(p_token text, p_dish text, p_dietary_ok boolean) returns void
language plpgsql volatile security definer set search_path = '' as $$
declare m public.meal_signups;
begin
  m := private.meal_by_token(p_token);
  if m.status <> 'draft' then raise exception 'This sign-up was already confirmed or closed' using errcode = 'P0001'; end if;
  if coalesce(trim(p_dish), '') = '' then raise exception 'Please tell us what you''ll bring' using errcode = 'P0001'; end if;
  if not coalesce(p_dietary_ok, false) then raise exception 'Please confirm it follows the dietary needs' using errcode = 'P0001'; end if;
  update public.meal_signups set status = 'submitted', dish = trim(p_dish), dietary_ok = true, confirmed_at = now()
   where id = m.id returning * into m;
  perform private.email_family('family_meal_confirmed', private.meal_vars(m));
  perform private.log('meal.confirmed', format('%s confirmed %s for %s', m.name, m.dish, private.meal_vars(m) ->> 'date'),
                      jsonb_build_object('meal_id', m.id), 'guest: ' || m.name);
end $$;

drop function private.require_open_hours();
drop function private.in_blackout(timestamptz);
