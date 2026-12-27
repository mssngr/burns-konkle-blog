-- Phone call reminders for Gabriel: at a set time, his phone rings and a voice reads a short message.
--
-- Everything lives in the private schema, which the API can't reach, so nobody using the site can
-- see or schedule a call. The number to call is a secret of the phone-reminders function and is
-- never stored here. To use it (SQL editor or a Supabase connector):
--
--   select private.schedule_call('2027-01-04 16:00 America/Denver', 'Time to leave for the airport');
--   select private.cancel_call(12);

create table private.phone_reminders (
  id bigint generated always as identity primary key,
  created_at timestamptz not null default now(),
  call_at timestamptz not null,
  next_try_at timestamptz not null,
  message text not null check (char_length(trim(message)) between 1 and 300),
  status text not null default 'scheduled' check (status in ('scheduled', 'calling', 'answered', 'failed', 'canceled'))
);
create index phone_reminders_open on private.phone_reminders (next_try_at) where status in ('scheduled', 'calling');

create table private.phone_attempts (
  id uuid primary key default gen_random_uuid(), -- unguessable: Telnyx quotes it when it reports the result
  reminder_id bigint not null references private.phone_reminders on delete cascade,
  tried_at timestamptz not null default now(),
  result text
);
create index phone_attempts_reminder on private.phone_attempts (reminder_id);
create index phone_attempts_tried_at on private.phone_attempts (tried_at);

revoke all on private.phone_reminders, private.phone_attempts from public, anon, authenticated;

create function private.schedule_call(p_at timestamptz, p_message text) returns text
language plpgsql volatile security definer set search_path = '' as $$
declare new_id bigint;
begin
  if p_at <= now() then raise exception 'That time has already passed'; end if;
  if p_at > now() + interval '1 year' then raise exception 'That is more than a year away'; end if;
  insert into private.phone_reminders (call_at, next_try_at, message)
  values (p_at, p_at, trim(p_message)) returning id into new_id;
  return format('Call %s is set for %s', new_id, private.fmt_dt(p_at));
end $$;

/** True if the call was still waiting and is now canceled. */
create function private.cancel_call(p_id bigint) returns boolean
language plpgsql volatile security definer set search_path = '' as $$
begin
  update private.phone_reminders set status = 'canceled' where id = p_id and status = 'scheduled';
  return found;
end $$;

/** Stop trying, and email Gabriel the reminder instead. */
create function private.give_up_call(p_id bigint, p_reason text) returns void
language plpgsql volatile security definer set search_path = '' as $$
declare r private.phone_reminders;
begin
  update private.phone_reminders set status = 'failed' where id = p_id returning * into r;
  insert into public.outbox (template, to_email, to_name, to_person, subject, body)
  select 'phone_reminder_failed', f.email, f.display_name, f.person,
         'Missed call reminder: ' || r.message,
         format(E'Your phone reminder for %s didn''t reach you.\n\n%s\n\nWhat happened: %s',
                private.fmt_dt(r.call_at), r.message, p_reason)
    from public.family f where f.person = 'gabriel' and f.email is not null;
end $$;

/** Runs every minute: gives up on lost or badly late calls, then wakes the function if one is due. */
create function private.kick_phone_reminders() returns void
language plpgsql volatile security definer set search_path = '' as $$
declare r private.phone_reminders;
begin
  for r in select * from private.phone_reminders where status = 'calling' and next_try_at < now() - interval '10 minutes' loop
    perform private.give_up_call(r.id, 'the phone company never said how the call ended');
  end loop;
  for r in select * from private.phone_reminders where status = 'scheduled' and next_try_at < now() - interval '30 minutes' loop
    perform private.give_up_call(r.id, 'the call could not be placed in time');
  end loop;

  if exists (select 1 from private.phone_reminders where status = 'scheduled' and next_try_at <= now()) then
    perform net.http_post(
      url := (select value from private.config where key = 'phone_reminders_url'),
      headers := jsonb_build_object('Content-Type', 'application/json',
                                    'x-cron-secret', (select value from private.config where key = 'cron_secret')),
      body := '{}'::jsonb,
      timeout_milliseconds := 20000);
  end if;
end $$;

/**
 * Called by the phone-reminders function: hands over one due reminder and starts an attempt.
 * One call at a time, and at most 10 attempts in any 24 hours, whatever is in the table.
 */
create function public.claim_phone_reminder(p_secret text) returns table (attempt uuid, message text)
language plpgsql volatile security definer set search_path = '' as $$
declare r private.phone_reminders;
begin
  if not public.outbox_secret_ok(p_secret) then raise exception 'forbidden'; end if;
  perform pg_advisory_xact_lock(hashtext('phone_reminders'));
  if exists (select 1 from private.phone_reminders where status = 'calling') then return; end if;
  if (select count(*) from private.phone_attempts where tried_at > now() - interval '24 hours') >= 10 then return; end if;

  select * into r from private.phone_reminders
   where status = 'scheduled' and next_try_at <= now() order by next_try_at, id limit 1;
  if not found then return; end if;

  update private.phone_reminders set status = 'calling', next_try_at = now() where id = r.id;
  return query insert into private.phone_attempts (reminder_id) values (r.id) returning id, r.message;
end $$;

/** Called by the phone-reminders function with how an attempt ended. Unanswered calls get 3 tries, 2 minutes apart. */
create function public.record_phone_attempt(p_attempt uuid, p_result text) returns void
language plpgsql volatile security definer set search_path = '' as $$
declare r_id bigint; tries int;
begin
  update private.phone_attempts set result = left(p_result, 200)
   where id = p_attempt and result is null returning reminder_id into r_id;
  if not found then return; end if; -- unknown, or already recorded

  if p_result = 'completed' then
    update private.phone_reminders set status = 'answered' where id = r_id and status = 'calling';
    return;
  end if;

  select count(*) into tries from private.phone_attempts where reminder_id = r_id;
  if tries < 3 then
    update private.phone_reminders set status = 'scheduled', next_try_at = now() + interval '2 minutes'
     where id = r_id and status = 'calling';
  else
    perform private.give_up_call(r_id, format('3 calls did not get through (last result: %s)', left(p_result, 200)));
  end if;
end $$;

revoke execute on function private.schedule_call(timestamptz, text), private.cancel_call(bigint),
  private.give_up_call(bigint, text), private.kick_phone_reminders() from public, anon, authenticated;
revoke execute on function public.claim_phone_reminder(text), public.record_phone_attempt(uuid, text)
  from public, anon, authenticated;
grant execute on function public.claim_phone_reminder(text), public.record_phone_attempt(uuid, text) to service_role;

-- The new function sits beside send-outbox, so its address follows from that one, locally and live.
insert into private.config (key, value)
select 'phone_reminders_url', replace(value, '/send-outbox', '/phone-reminders')
  from private.config where key = 'send_outbox_url';

-- A job of its own, so trouble here can never hold up the site's own reminders and emails.
select cron.schedule('phone-reminders', '* * * * *', 'select private.kick_phone_reminders();');
