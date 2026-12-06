-- Update photos are no longer reachable by URL alone: the `updates` bucket is
-- private and the app reads photos through signed URLs. Posts are visible to
-- every signed-in account, so their photos are too (replacing the family-only
-- read policy from 20261106003000_community_ui.sql). Uploads and deletes stay
-- family-only.
update storage.buckets set public = false where id = 'updates';

drop policy if exists "family sees update photos" on storage.objects;
create policy "signed-in accounts see update photos" on storage.objects for select to authenticated
  using (bucket_id = 'updates');
