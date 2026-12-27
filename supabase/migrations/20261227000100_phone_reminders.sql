-- Phone call reminders for Gabriel: at a set time, his phone rings and a voice reads a short message.
--
-- Everything lives in the private schema, which the API can't reach, so nobody using the site can
-- see or schedule a call. The one exception: a reminder that never got through is emailed, and Admins
-- can read sent emails in the Outbox. The number to call is a secret of the phone-reminders function and is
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
  id uuid primary key default gen_random_uuid(), -- unguessable: comes back when a key is pressed during the call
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
  values (p_at, p_at, trim(regexp_replace(p_message, '\s+', ' ', 'g'))) returning id into new_id;
  return format('Call %s is set for %s', new_id, private.fmt_dt(p_at));
end $$;

/** True if the call was still waiting and is now canceled. */
create function private.cancel_call(p_id bigint) returns boolean
language plpgsql volatile security definer set search_path = '' as $$
begin
  update private.phone_reminders set status = 'canceled' where id = p_id and status = 'scheduled';
  return found;
end $$;

/** Stop trying, and email Gabriel the reminder instead. Does nothing if it is already settled. */
create function private.give_up_call(p_id bigint, p_reason text) returns void
language plpgsql volatile security definer set search_path = '' as $$
declare r private.phone_reminders;
begin
  update private.phone_reminders set status = 'failed'
   where id = p_id and status in ('scheduled', 'calling') returning * into r;
  if not found then return; end if;
  insert into public.outbox (template, to_email, to_name, to_person, subject, body)
  select 'phone_reminder_failed', f.email, f.display_name, f.person, 'Missed phone reminder',
         format(E'Your phone reminder for %s didn''t reach you.\n\n%s\n\nWhat happened: %s',
                private.fmt_dt(r.call_at), r.message, p_reason)
    from public.family f where f.person = 'gabriel' and f.email is not null;
end $$;

/** A call wasn't confirmed: try again at p_next, or give up after 3 tries. */
create function private.retry_call(p_id bigint, p_reason text, p_next timestamptz) returns void
language plpgsql volatile security definer set search_path = '' as $$
begin
  if (select count(*) from private.phone_attempts where reminder_id = p_id) >= 3 then
    perform private.give_up_call(p_id, 'three calls, and the last one ended with: ' || p_reason);
  else
    update private.phone_reminders set status = 'scheduled', next_try_at = p_next where id = p_id and status = 'calling';
  end if;
end $$;

/** Runs every minute: settles calls nobody confirmed, gives up on badly late ones, and wakes the function if one is due. */
create function private.kick_phone_reminders() returns void
language plpgsql volatile security definer set search_path = '' as $$
declare r private.phone_reminders;
begin
  -- Ringing and both readings of the message take under 2 minutes. No key press by then means it wasn't heard:
  -- no answer, busy and voicemail all look the same here.
  for r in select * from private.phone_reminders where status = 'calling' and next_try_at < now() - interval '2 minutes' loop
    perform private.retry_call(r.id, 'nobody pressed a key', now());
  end loop;
  for r in select * from private.phone_reminders where status = 'scheduled' and next_try_at < now() - interval '30 minutes' loop
    perform private.give_up_call(r.id, 'the call could not be placed in time');
  end loop;

  if exists (select 1 from private.phone_reminders where status = 'scheduled' and next_try_at <= now()) then
    perform net.http_post(
      -- Both functions live side by side, so the address follows from the one already set up.
      url := (select replace(value, '/send-outbox', '/phone-reminders') from private.config where key = 'send_outbox_url'),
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

/** Called by the phone-reminders function when a key was pressed, even if a retry is already waiting. */
create function public.confirm_phone_attempt(p_attempt uuid) returns void
language plpgsql volatile security definer set search_path = '' as $$
declare r_id bigint;
begin
  update private.phone_attempts set result = 'confirmed' where id = p_attempt returning reminder_id into r_id;
  update private.phone_reminders set status = 'answered' where id = r_id and status in ('scheduled', 'calling');
end $$;

/** Called by the phone-reminders function when Telnyx refused to place the call. */
create function public.fail_phone_attempt(p_attempt uuid, p_reason text) returns void
language plpgsql volatile security definer set search_path = '' as $$
declare r_id bigint;
begin
  update private.phone_attempts set result = left(p_reason, 200)
   where id = p_attempt and result is null returning reminder_id into r_id;
  if found then perform private.retry_call(r_id, left(p_reason, 200), now() + interval '2 minutes'); end if;
end $$;

revoke execute on function private.schedule_call(timestamptz, text), private.cancel_call(bigint),
  private.give_up_call(bigint, text), private.retry_call(bigint, text, timestamptz),
  private.kick_phone_reminders() from public, anon, authenticated;
revoke execute on function public.claim_phone_reminder(text), public.confirm_phone_attempt(uuid),
  public.fail_phone_attempt(uuid, text) from public, anon, authenticated;
grant execute on function public.claim_phone_reminder(text), public.confirm_phone_attempt(uuid),
  public.fail_phone_attempt(uuid, text) to service_role;

-- A job of its own, so trouble here can never hold up the site's own reminders and emails.
select cron.schedule('phone-reminders', '* * * * *', 'select private.kick_phone_reminders();');
