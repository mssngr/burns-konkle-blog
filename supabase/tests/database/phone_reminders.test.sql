-- Tests for 20261227000100_phone_reminders.sql. Run with `supabase test db`.
begin;
select plan(29);

update public.family set email = 'gabriel@example.test' where person = 'gabriel';

create function pg_temp.secret() returns text language sql as
  $$ select value from private.config where key = 'cron_secret' $$;

/** Pretend this reminder came due a moment ago. */
create function pg_temp.make_due(txt text, ago interval default '1 minute') returns void language sql as
  $$ update private.phone_reminders set next_try_at = now() - ago where message = txt $$;

create function pg_temp.state(txt text) returns text language sql as
  $$ select status from private.phone_reminders where message = txt $$;

/** The call in progress. */
create function pg_temp.current_attempt() returns uuid language sql as
  $$ select id from private.phone_attempts order by tried_at desc, result nulls first limit 1 $$;

/** Start the due call, then let time pass with no key pressed. */
create function pg_temp.ignored_call(txt text) returns void language plpgsql as $$
begin
  perform pg_temp.make_due(txt);
  perform public.claim_phone_reminder(pg_temp.secret());
  perform pg_temp.make_due(txt, '3 minutes');
  perform private.kick_phone_reminders();
end $$;

create function pg_temp.emails() returns int language sql as
  $$ select count(*)::int from public.outbox where template = 'phone_reminder_failed' $$;

-- ---------------------------------------------------------------- who can use it

select ok(not has_table_privilege('authenticated', 'private.phone_reminders', 'select'), 'accounts can''t read reminders');
select ok(not has_function_privilege('authenticated', 'private.schedule_call(timestamptz, text)', 'execute'), 'accounts can''t schedule calls');
select ok(not has_function_privilege('anon', 'public.claim_phone_reminder(text)', 'execute'), 'visitors can''t start calls');
select ok(not has_function_privilege('anon', 'public.confirm_phone_attempt(uuid)', 'execute'), 'visitors can''t confirm calls');
select ok(has_function_privilege('service_role', 'public.claim_phone_reminder(text)', 'execute'), 'the function can claim calls');
select throws_ok($$select * from public.claim_phone_reminder('wrong')$$, 'forbidden', 'a wrong secret is refused');

-- ---------------------------------------------------------------- scheduling

select throws_ok($$select private.schedule_call(now() - interval '1 minute', 'late')$$, 'That time has already passed', 'no calls in the past');
select throws_ok($$select private.schedule_call(now() + interval '2 years', 'far')$$, 'That is more than a year away', 'no calls years away');
select throws_ok($$select private.schedule_call(now() + interval '1 hour', '  ')$$, '23514', null, 'no empty messages');
select matches(private.schedule_call('2027-07-01 16:00 America/Denver'::timestamptz, 'later'), 'Thu, Jul 1 at 4 PM', 'the reply says when, in Mountain Time');
select is(private.cancel_call((select id from private.phone_reminders where message = 'later')), true, 'a waiting call can be canceled');
select is(private.cancel_call((select id from private.phone_reminders where message = 'later')), false, 'only once');

-- ---------------------------------------------------------------- calling

select private.schedule_call(now() + interval '1 hour', 'one');
select private.schedule_call(now() + interval '1 hour', 'two');
select is_empty($$select * from public.claim_phone_reminder(pg_temp.secret())$$, 'nothing is called early');

create function pg_temp.wakes() returns int language sql as
  $$ select count(*)::int from net.http_request_queue where url like '%/functions/v1/phone-reminders' $$;
select private.kick_phone_reminders();
select is(pg_temp.wakes(), 0, 'the function sleeps while nothing is due');

select pg_temp.make_due('one', '2 minutes'), pg_temp.make_due('two');
select private.kick_phone_reminders();
select is(pg_temp.wakes(), 1, 'and is woken when a call is due');
select results_eq($$select message from public.claim_phone_reminder(pg_temp.secret())$$, $$values ('one')$$, 'the earliest due reminder goes first');
select is_empty($$select * from public.claim_phone_reminder(pg_temp.secret())$$, 'one call at a time');

select public.confirm_phone_attempt(pg_temp.current_attempt());
select is(pg_temp.state('one'), 'answered', 'pressing a key settles the reminder');

-- Nobody presses a key: no answer, busy and voicemail all end this way.
select public.claim_phone_reminder(pg_temp.secret());
select private.kick_phone_reminders();
select is(pg_temp.state('two'), 'calling', 'a call in progress is left alone');
select pg_temp.make_due('two', '3 minutes');
select private.kick_phone_reminders();
select is(pg_temp.state('two'), 'scheduled', 'a call nobody confirms (voicemail too) is tried again');
select pg_temp.ignored_call('two');
select is(pg_temp.emails(), 0, 'no email while there are tries left');
select pg_temp.ignored_call('two');
select is(pg_temp.state('two'), 'failed', 'three tries at most');
select private.kick_phone_reminders();
select private.give_up_call((select id from private.phone_reminders where message = 'two'), 'again');
select results_eq($$select to_email, body like '%two%' from public.outbox where template = 'phone_reminder_failed'$$,
  $$values ('gabriel@example.test', true)$$, 'then the reminder is emailed, once');

-- ---------------------------------------------------------------- refusals and late news

select private.schedule_call(now() + interval '1 hour', 'refused');
select pg_temp.make_due('refused');
create temp table refused as select attempt from public.claim_phone_reminder(pg_temp.secret());
select public.fail_phone_attempt((select attempt from refused), 'Telnyx 403');
select ok((select status = 'scheduled' and next_try_at > now() from private.phone_reminders where message = 'refused'),
  'a call Telnyx refuses is tried again after a pause');
select public.confirm_phone_attempt((select attempt from refused));
select is(pg_temp.state('refused'), 'answered', 'a late key press still counts, and stops the next try');

select lives_ok($$select public.confirm_phone_attempt(gen_random_uuid())$$, 'an unknown call id does nothing');

select private.schedule_call(now() + interval '1 hour', 'stale');
select pg_temp.make_due('stale', '31 minutes');
select private.kick_phone_reminders();
select is(pg_temp.state('stale'), 'failed', 'a call half an hour late is emailed instead');

-- ---------------------------------------------------------------- the daily limit

delete from private.phone_attempts;
insert into private.phone_attempts (reminder_id, result)
  select (select id from private.phone_reminders where message = 'one'), 'confirmed' from generate_series(1, 9);
select private.schedule_call(now() + interval '1 hour', E'tenth\ncall');
select pg_temp.make_due('tenth call');
select results_eq($$select message from public.claim_phone_reminder(pg_temp.secret())$$, $$values ('tenth call')$$,
  'the 10th call in 24 hours goes out, on one line');
select public.confirm_phone_attempt(pg_temp.current_attempt());
select private.schedule_call(now() + interval '1 hour', 'eleventh');
select pg_temp.make_due('eleventh');
select is_empty($$select * from public.claim_phone_reminder(pg_temp.secret())$$, 'the 11th doesn''t');

select * from finish();
rollback;
