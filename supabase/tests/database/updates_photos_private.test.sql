-- Tests for 20261206000300_updates_photos_private.sql. Run with `supabase test db`.
begin;
select plan(11);

insert into auth.users (id, email) values ('00000000-0000-0000-0000-0000000000a1', 'reader@example.com');
insert into storage.objects (bucket_id, name, owner)
values ('updates', 'p1/photo.jpg', null),
       ('notes', '00000000-0000-0000-0000-0000000000c1/photo.jpg', null);

select is((select public from storage.buckets where id = 'updates'), false,
  'the updates bucket is private');

-- Signed out
set local role anon;
select set_config('request.jwt.claims', '', true);
select is((select count(*)::int from storage.objects where bucket_id = 'updates'), 0,
  'signed-out visitors cannot read update photos');

-- Signed in, but not family
set local role authenticated;
select set_config('request.jwt.claims',
  '{"sub":"00000000-0000-0000-0000-0000000000a1","email":"reader@example.com","role":"authenticated"}', true);
select is((select count(*)::int from storage.objects where bucket_id = 'updates'), 1,
  'any signed-in account can read update photos');
select is((select count(*)::int from storage.objects where bucket_id = 'notes'), 0,
  'signed-in non-family accounts still cannot read unpublished note photos');
select throws_ok(
  $$insert into storage.objects (bucket_id, name) values ('updates', 'p1/other.jpg')$$,
  '42501', null, 'non-family accounts cannot upload update photos');

-- Signed in as family. Family members are matched by email and must have a
-- confirmed email and a live session (private.is_confirmed()).
reset role;
update public.family set email = person || '@example.test';
insert into auth.users (id, email) values
  ('00000000-0000-0000-0000-0000000000f1', 'micala@example.test'),   -- family, confirmed
  ('00000000-0000-0000-0000-0000000000f2', 'vincent@example.test');  -- family, unconfirmed
insert into auth.sessions (id, user_id) values
  ('00000000-0000-0000-0000-0000000000f1', '00000000-0000-0000-0000-0000000000f1'),
  ('00000000-0000-0000-0000-0000000000f2', '00000000-0000-0000-0000-0000000000f2');
update private.email_confirmations set confirmed_at = now()
where user_id = '00000000-0000-0000-0000-0000000000f1';

-- Unconfirmed family: can read like any account, but is not family yet.
set local role authenticated;
select set_config('request.jwt.claims',
  '{"sub":"00000000-0000-0000-0000-0000000000f2","email":"vincent@example.test","session_id":"00000000-0000-0000-0000-0000000000f2","role":"authenticated"}', true);
select throws_ok(
  $$insert into storage.objects (bucket_id, name) values ('updates', 'p1/unconfirmed.jpg')$$,
  '42501', null, 'unconfirmed family members cannot upload update photos');
-- Newer storage versions block direct DELETEs on storage.objects unless this is set.
select set_config('storage.allow_delete_query', 'true', true);
select is_empty(
  $$delete from storage.objects where bucket_id = 'updates' and name = 'p1/photo.jpg' returning 1$$,
  'unconfirmed family members cannot delete update photos');

-- Confirmed family: read, upload and delete.
select set_config('request.jwt.claims',
  '{"sub":"00000000-0000-0000-0000-0000000000f1","email":"micala@example.test","session_id":"00000000-0000-0000-0000-0000000000f1","role":"authenticated"}', true);
select is((select count(*)::int from storage.objects where bucket_id = 'updates'), 1,
  'family members can read update photos');
select lives_ok(
  $$insert into storage.objects (bucket_id, name) values ('updates', 'p1/family.jpg')$$,
  'family members can upload update photos');
select is((select count(*)::int from storage.objects where bucket_id = 'updates' and name = 'p1/family.jpg'), 1,
  'the uploaded update photo is visible to its uploader');
select results_eq(
  $$delete from storage.objects where bucket_id = 'updates' and name = 'p1/photo.jpg' returning name$$,
  $$values ('p1/photo.jpg')$$,
  'family members can delete update photos');

select * from finish();
rollback;
