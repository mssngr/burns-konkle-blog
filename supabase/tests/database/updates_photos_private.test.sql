-- Tests for 20261206000200_updates_photos_private.sql. Run with `supabase test db`.
begin;
select plan(6);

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
select is((select count(*)::int from pg_policies
  where schemaname = 'storage' and tablename = 'objects' and policyname = 'family sees update photos'), 0,
  'the family-only read policy is replaced');

select * from finish();
rollback;
