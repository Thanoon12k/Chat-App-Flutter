-- Staged for isolated-project testing; do not apply to production without
-- the storage compatibility, client, notification, and moderation checks in
-- docs/play-release-gate.md.
begin;
-- A public bucket bypasses RLS for downloads. Preserve object paths (including
-- historic URLs) so new clients can authenticate to the same object.
update storage.buckets set public = false where id = 'chat-media';

create table public.chat_terms_acceptance (
  user_id uuid primary key references auth.users(id) on delete cascade,
  accepted_at timestamptz not null default now(),
  version int not null check (version = 1)
);
alter table public.chat_terms_acceptance enable row level security;
grant select, insert on public.chat_terms_acceptance to authenticated;
create policy "chat terms read own" on public.chat_terms_acceptance for select to authenticated
  using (user_id = (select auth.uid()));
create policy "chat terms accept own" on public.chat_terms_acceptance for insert to authenticated
  with check (user_id = (select auth.uid()));

create table public.chat_blocks (
  blocker_id uuid not null references auth.users(id) on delete cascade,
  blocked_id uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (blocker_id, blocked_id), check (blocker_id <> blocked_id)
);
create index chat_blocks_other_idx on public.chat_blocks(blocked_id,blocker_id);
alter table public.chat_blocks enable row level security;
grant select, insert, delete on public.chat_blocks to authenticated;
create policy "chat blocks read own" on public.chat_blocks for select to authenticated
  using (blocker_id = (select auth.uid()));
create policy "chat blocks add own" on public.chat_blocks for insert to authenticated
  with check (blocker_id = (select auth.uid()));
create policy "chat blocks remove own" on public.chat_blocks for delete to authenticated
  using (blocker_id = (select auth.uid()));

-- Helpers are private; callers cannot query arbitrary users' relationships.
create schema if not exists chat_safety_private;
revoke all on schema chat_safety_private from public;
grant usage on schema chat_safety_private to authenticated;
create function chat_safety_private.has_terms() returns boolean language sql stable
security invoker set search_path = '' as $$
  select exists(select 1 from public.chat_terms_acceptance t where t.user_id = (select auth.uid()) and t.version = 1)
$$;
create function chat_safety_private.is_blocked(other uuid) returns boolean language sql stable
security definer set search_path = '' as $$
  select exists(select 1 from public.chat_blocks b
    where (b.blocker_id=(select auth.uid()) and b.blocked_id=other)
       or (b.blocker_id=other and b.blocked_id=(select auth.uid())))
$$;
create function chat_safety_private.may_send(conv uuid) returns boolean language sql stable
security definer set search_path = '' as $$
  select (select auth.uid()) is not null
  and not exists(
    select 1 from public.chat_conversations c join public.chat_members m on m.conversation_id=c.id
    where c.id=conv and c.kind='direct' and m.user_id<>(select auth.uid())
    and chat_safety_private.is_blocked(m.user_id)
  )
$$;
revoke all on all functions in schema chat_safety_private from public, anon;
grant execute on all functions in schema chat_safety_private to authenticated;

-- For legacy paths, compare canonical generated object URLs only. New uploads
-- continue to store this stable identifier, never a signed temporary URL.
create or replace function chat_safety_private.media_path(url text)
returns text language sql immutable security invoker set search_path = '' as $$
  select case when url ~ '^https://[^/]+/storage/v1/object/public/chat-media/[0-9a-f-]+/(msg|avatar)-[0-9]+[.](jpg|png|webp|gif)$'
    then split_part(url, '/storage/v1/object/public/chat-media/', 2) else null end
$$;
revoke all on function chat_safety_private.media_path(text) from public, anon;
grant execute on function chat_safety_private.media_path(text) to authenticated;

create policy "chat media authenticated reads" on storage.objects for select to authenticated
using (bucket_id='chat-media' and (
  owner_id=(select auth.uid())::text
  or (select public.chat_is_admin())
  or exists (select 1 from public.chat_profiles p
             where chat_safety_private.media_path(p.avatar_url)=name
                and not chat_safety_private.is_blocked(p.id))
  or exists (select 1 from public.chat_messages msg
             where chat_safety_private.media_path(msg.image_url)=name
               and public.chat_is_member(msg.conversation_id)
               and not chat_safety_private.is_blocked(msg.sender_id))
));

drop policy "chat messages read by members" on public.chat_messages;
create policy "chat messages read by members" on public.chat_messages for select to authenticated
using (public.chat_is_member(conversation_id) and not chat_safety_private.is_blocked(sender_id));

drop policy "chat messages send by members" on public.chat_messages;
create policy "chat messages send by members" on public.chat_messages for insert to authenticated
with check (sender_id=(select auth.uid()) and public.chat_is_member(conversation_id)
  and chat_safety_private.has_terms() and not public.chat_is_banned()
  and chat_safety_private.may_send(conversation_id)
  and (image_url is null or (chat_safety_private.media_path(image_url) like (select auth.uid())::text || '/msg-%'
    and exists (select 1 from storage.objects o where o.bucket_id='chat-media'
            and o.name=chat_safety_private.media_path(image_url) and o.owner_id=(select auth.uid())::text))));

-- Commons too: terms and block state apply to profile comments and reactions.
drop policy "chat comments readable" on public.chat_profile_comments;
create policy "chat comments readable" on public.chat_profile_comments for select to authenticated
using (not chat_safety_private.is_blocked(author_id) and not chat_safety_private.is_blocked(profile_id));
drop policy "chat comments write own" on public.chat_profile_comments;
create policy "chat comments write own" on public.chat_profile_comments for insert to authenticated
with check (author_id=(select auth.uid()) and chat_safety_private.has_terms()
  and not public.chat_is_banned() and not chat_safety_private.is_blocked(profile_id));
drop policy "chat stars give" on public.chat_profile_stars;
create policy "chat stars give" on public.chat_profile_stars for insert to authenticated
with check (giver_id=(select auth.uid()) and chat_safety_private.has_terms()
  and not public.chat_is_banned() and not chat_safety_private.is_blocked(profile_id));

create table public.chat_reports (
  id bigint generated always as identity primary key,
  reporter_id uuid references auth.users(id) on delete set null,
  target_kind text not null check (target_kind in ('message','profile','comment','room')),
  target_id text not null,
  reason text not null check (reason in ('harassment','spam','sexual','child_safety','violence','other')),
  details text not null default '' check (char_length(details)<=1000),
  state text not null default 'open' check(state in ('open','reviewed','resolved')),
  created_at timestamptz not null default now()
);
create index chat_reports_open_idx on public.chat_reports(state,created_at);
alter table public.chat_reports enable row level security;
revoke all on public.chat_reports from anon,authenticated;
grant insert,select on public.chat_reports to authenticated;
grant update(state) on public.chat_reports to authenticated;
grant usage, select on sequence public.chat_reports_id_seq to authenticated;
create policy "chat report submit accessible target" on public.chat_reports for insert to authenticated
with check (reporter_id=(select auth.uid()) and state='open' and (
 (target_kind='message' and exists(select 1 from public.chat_messages m where m.id::text=target_id and public.chat_is_member(m.conversation_id)))
 or (target_kind='profile' and exists(select 1 from public.chat_profiles p where p.id::text=target_id))
 or (target_kind='comment' and exists(select 1 from public.chat_profile_comments c where c.id::text=target_id))
 or (target_kind='room' and exists(select 1 from public.chat_conversations x where x.id::text=target_id and x.kind='room' and public.chat_is_member(x.id)))
));
create policy "chat report read own or admin" on public.chat_reports for select to authenticated
using(reporter_id=(select auth.uid()) or (select public.chat_is_admin()));
create policy "chat report admin resolve" on public.chat_reports for update to authenticated
using ((select public.chat_is_admin())) with check ((select public.chat_is_admin()));

-- A deletion request is not a deletion. Complete it only through storage API
-- cleanup, auth-user deletion, cascade verification and backup handling.
create table public.chat_deletion_requests (
  user_id uuid primary key references auth.users(id) on delete cascade,
  requested_at timestamptz not null default now()
);
alter table public.chat_deletion_requests enable row level security;
grant select, insert on public.chat_deletion_requests to authenticated;
create policy "chat deletion request own" on public.chat_deletion_requests for insert to authenticated
with check(user_id=(select auth.uid()));
create policy "chat deletion request read" on public.chat_deletion_requests for select to authenticated
using (user_id=(select auth.uid()) or (select public.chat_is_admin()));
commit;
