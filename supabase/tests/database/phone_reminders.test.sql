-- Tests for 20261227000100_phone_reminders.sql. Run with `supabase test db`.
begin;
select plan(24);

update public.family set email = 'gabriel@example.test' where person = 'gabriel';

create function pg_temp.secret() returns text language sql as
  $$ select value from private.config where key = 'cron_secret' $$;

/** Pretend this reminder came due a moment ago. */
create function pg_temp.make_due(txt text, ago interval default '1 minute') returns void language sql as
  $$ update private.phone_reminders set next_try_at = now() - ago where message = txt $$;

create function pg_temp.state(txt text) returns text language sql as
  $$ select status from private.phone_reminders where message = txt $$;

create function pg_temp.report(res text) returns void language sql as
  $$ select public.record_phone_attempt(id, res) from private.phone_attempts where result is null $$;

-- ---------------------------------------------------------------- who can use it

select ok(not has_table_privilege('authenticated', 'private.phone_reminders', 'select'), 'accounts can''t read reminders');
select ok(not has_function_privilege('authenticated', 'private.schedule_call(timestamptz, text)', 'execute'), 'accounts can''t schedule calls');
select ok(not has_function_privilege('anon', 'public.claim_phone_reminder(text)', 'execute'), 'visitors can''t start calls');
select ok(not has_function_privilege('anon', 'public.record_phone_attempt(uuid, text)', 'execute'), 'visitors can''t record results');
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

select pg_temp.make_due('one', '2 minutes'), pg_temp.make_due('two');
select results_eq($$select message from public.claim_phone_reminder(pg_temp.secret())$$, $$values ('one')$$, 'the earliest due reminder goes first');
select is_empty($$select * from public.claim_phone_reminder(pg_temp.secret())$$, 'one call at a time');

select pg_temp.report('completed');
select is(pg_temp.state('one'), 'answered', 'an answered call is finished');

-- Not answered: tries again, then emails.
select count(*) from public.claim_phone_reminder(pg_temp.secret());
select pg_temp.report('no-answer');
select is(pg_temp.state('two'), 'scheduled', 'an unanswered call is tried again');
select ok((select next_try_at > now() from private.phone_reminders where message = 'two'), 'after a pause');
do $$ begin
  for i in 1..2 loop
    perform pg_temp.make_due('two');
    perform public.claim_phone_reminder(pg_temp.secret());
    perform pg_temp.report('busy');
  end loop;
end $$;
select is(pg_temp.state('two'), 'failed', 'three tries at most');
select results_eq($$select to_email from public.outbox where template = 'phone_reminder_failed' and subject like '%two'$$,
  $$values ('gabriel@example.test')$$, 'then the reminder is emailed, once');

-- ---------------------------------------------------------------- safety nets

select private.schedule_call(now() + interval '1 hour', 'lost');
select pg_temp.make_due('lost');
do $$ begin perform public.claim_phone_reminder(pg_temp.secret()); end $$;
select private.kick_phone_reminders();
select is(pg_temp.state('lost'), 'calling', 'a call in progress is left alone');
select pg_temp.make_due('lost', '11 minutes');
select private.kick_phone_reminders();
select is(pg_temp.state('lost'), 'failed', 'a call with no reported result is given up');

select private.schedule_call(now() + interval '1 hour', 'stale');
select pg_temp.make_due('stale', '31 minutes');
select private.kick_phone_reminders();
select is(pg_temp.state('stale'), 'failed', 'a call half an hour late is emailed instead');

select private.schedule_call(now() + interval '1 hour', 'eleventh');
select pg_temp.make_due('eleventh');
insert into private.phone_attempts (reminder_id, result)
  select (select id from private.phone_reminders where message = 'one'), 'completed' from generate_series(1, 10);
select is_empty($$select * from public.claim_phone_reminder(pg_temp.secret())$$, 'at most 10 calls in 24 hours');

select * from finish();
rollback;
