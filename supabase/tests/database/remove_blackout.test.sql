-- Tests for 20261206000200_remove_overnight_blackout.sql. Run with `supabase test db`.
begin;
select plan(3);

select is((select count(*)::int from public.settings where key = 'blackout'), 0,
  'the blackout setting is gone');
select is(private.in_blackout(timestamptz '2026-12-07 10:00:00+00'), false,
  'the middle of the night (3 AM Mountain) is not a blackout');
select lives_ok($$select private.require_open_hours()$$,
  'booking is never blocked for being outside open hours');

select * from finish();
rollback;
