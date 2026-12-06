-- Tests for 20261206000100_updates_require_sign_in.sql. Run with `supabase test db`.
begin;
select plan(5);

insert into auth.users (id, email) values ('00000000-0000-0000-0000-0000000000a1', 'reader@example.com');
insert into public.posts (id, author, kind, title)
values ('00000000-0000-0000-0000-0000000000b1', 'vincent', 'message', 'Hello');
insert into public.posts (id, author, kind, game)
values ('00000000-0000-0000-0000-0000000000b2', 'vincent', 'poll', '{"question":"?","options":["a","b"]}');

-- Signed out
set local role anon;
select set_config('request.jwt.claims', '', true);
select is((select count(*)::int from public.posts), 0, 'signed-out visitors see no posts');
select throws_ok(
  $$select public.answer_post('00000000-0000-0000-0000-0000000000b2', 'abcdefghijklmnop', 'a')$$,
  'P0001', 'Please sign in first', 'signed-out visitors cannot answer a poll');

select throws_ok(
  $$select public.post_results('00000000-0000-0000-0000-0000000000b2', 'abcdefghijklmnop')$$,
  'P0001', 'Please sign in first', 'signed-out visitors cannot read poll results');

-- Signed in
set local role authenticated;
select set_config('request.jwt.claims',
  '{"sub":"00000000-0000-0000-0000-0000000000a1","email":"reader@example.com","role":"authenticated"}', true);
select is((select count(*)::int from public.posts), 2, 'signed-in accounts see posts');
select is((public.answer_post('00000000-0000-0000-0000-0000000000b2', 'abcdefghijklmnop', 'a') ->> 'answered')::boolean,
  true, 'signed-in accounts can answer a poll');

select * from finish();
rollback;
