-- Tests for 20261206000200_remove_overnight_blackout.sql and
-- 20261206000400_drop_blackout_helpers.sql. Run with `supabase test db`.
begin;
select plan(9);

select is((select count(*)::int from public.settings where key = 'blackout'), 0,
  'the blackout setting is gone');

select hasnt_function('private', 'in_blackout', array['timestamp with time zone'],
  'private.in_blackout is dropped');
select hasnt_function('private', 'require_open_hours', 'private.require_open_hours is dropped');

select is(public.visit_calendar(1, current_date + 30, 1) ? 'blackout', false,
  'visit_calendar reports no blackout key');
select is(public.meal_calendar(current_date + 30, 1) ? 'blackout', false,
  'meal_calendar reports no blackout key');

-- Nothing that books or signs up refers to open hours any more.
select is((select count(*)::int from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and p.prosrc ilike '%open_hours%'), 0,
  'no public function checks open hours');

-- The sign-up flow works at any hour, 3 AM Mountain included: the flow has no
-- time-of-day gate, so it behaves the same whenever the test runs.
insert into public.meal_dates (date) values (current_date + 10) on conflict do nothing;

select lives_ok($$select public.create_meal_signup(current_date + 10, 'morning', 'Night Owl', 'owl@example.com', null, true)$$,
  'a meal sign-up can be started at any hour');
select is((select count(*)::int from public.meal_signups where name = 'Night Owl' and status = 'draft'), 1,
  'the sign-up was saved as a draft');
select lives_ok($$select public.confirm_meal_signup((select token from public.meal_signups where name = 'Night Owl'), 'Soup', true)$$,
  'a meal sign-up can be confirmed at any hour');

select * from finish();
rollback;
