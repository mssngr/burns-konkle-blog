-- The Baby & Micala updates (and their photos' posts, polls and guesses) are now
-- for signed-in accounts only. Previously anyone, signed in or not, could read posts
-- and answer polls.

drop policy "anyone reads posts" on public.posts;
create policy "signed-in reads posts" on public.posts for select to authenticated using (true);

create or replace function public.post_results(p_post uuid, p_responder text) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare p public.posts; mine text;
begin
  if auth.uid() is null then raise exception 'Please sign in first' using errcode = 'P0001'; end if;
  select * into p from public.posts where id = p_post;
  select answer into mine from public.post_responses where post_id = p_post and responder = p_responder;
  if mine is null and not private.is_family() then return jsonb_build_object('answered', false); end if;
  return jsonb_build_object('answered', mine is not null, 'mine', mine) || private.post_results(p);
end $$;

create or replace function public.answer_post(p_post uuid, p_responder text, p_answer text, p_name text default null) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare p public.posts;
begin
  if auth.uid() is null then raise exception 'Please sign in first' using errcode = 'P0001'; end if;
  select * into p from public.posts where id = p_post and kind in ('poll', 'guess');
  if not found then raise exception 'That post doesn''t take answers' using errcode = 'P0001'; end if;
  if coalesce(trim(p_answer), '') = '' then raise exception 'Please pick or enter an answer' using errcode = 'P0001'; end if;
  if p.kind = 'poll' and not (p.game -> 'options') ? p_answer then raise exception 'Please pick one of the options' using errcode = 'P0001'; end if;
  insert into public.post_responses (post_id, responder, name, answer)
  values (p.id, p_responder, nullif(trim(coalesce(p_name, '')), ''), left(trim(p_answer), 200))
  on conflict (post_id, responder) do nothing;
  return public.post_results(p.id, p_responder);
end $$;
