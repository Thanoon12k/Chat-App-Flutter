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

-- Isolated helper to avoid RLS recursion between message INSERT and
-- storage SELECT. It only answers ownership of the caller's own object path.
create function chat_safety_private.owns_message_image(url text)
returns boolean language sql stable security definer set search_path = '' as $$
  select (select auth.uid()) is not null
    and chat_safety_private.media_path(url) like (select auth.uid())::text || '/msg-%'
    and exists (select 1 from storage.objects o
      where o.bucket_id='chat-media' and o.name=chat_safety_private.media_path(url)
        and o.owner_id=(select auth.uid())::text)
$$;
revoke all on function chat_safety_private.owns_message_image(text) from public,anon;
grant execute on function chat_safety_private.owns_message_image(text) to authenticated;

create policy "chat media authenticated reads" on storage.objects for select to authenticated
using (bucket_id='chat-media' and (
  owner_id=(select auth.uid())::text
  or (select public.chat_is_admin())
  or exists (select 1 from public.chat_profiles p
             where chat_safety_private.media_path(p.avatar_url)=storage.objects.name
                and storage.objects.name like p.id::text || '/avatar-%'
                and not chat_safety_private.is_blocked(p.id))
  or exists (select 1 from public.chat_messages msg
             where chat_safety_private.media_path(msg.image_url)=storage.objects.name
               and storage.objects.name like msg.sender_id::text || '/msg-%'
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
  and (image_url is null or chat_safety_private.owns_message_image(image_url)));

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

-- Pending deletion freezes further app content and Storage writes while a
-- verified request is processed. Deletion and report controls stay available.
create or replace function chat_safety_private.has_terms()
returns boolean language sql stable security invoker set search_path = '' as $$
  select exists(select 1 from public.chat_terms_acceptance t
    where t.user_id=(select auth.uid()) and t.version=1)
    and not exists(select 1 from public.chat_deletion_requests d
    where d.user_id=(select auth.uid()))
$$;
drop policy "chat media upload own folder" on storage.objects;
create policy "chat media upload own folder" on storage.objects for insert to authenticated
with check (bucket_id='chat-media' and (storage.foldername(name))[1]=(select auth.uid())::text
  and chat_safety_private.has_terms() and not public.chat_is_banned());
drop policy "chat media update own" on storage.objects;
create policy "chat media update own" on storage.objects for update to authenticated
using (bucket_id='chat-media' and owner_id=(select auth.uid())::text and chat_safety_private.has_terms())
with check(bucket_id='chat-media' and owner_id=(select auth.uid())::text
  and (storage.foldername(name))[1]=(select auth.uid())::text and chat_safety_private.has_terms());

-- Apply the same terms and block checks to legacy clients calling these RPCs.
create or replace function public.chat_start_direct(p_other uuid)
returns uuid language plpgsql security definer set search_path = '' as $$
declare v_id uuid; v_uid uuid := auth.uid(); v_key text;
begin
  if v_uid is null then raise exception 'not authenticated'; end if;
  if not chat_safety_private.has_terms() or public.chat_is_banned() then raise exception 'community access unavailable'; end if;
  if chat_safety_private.is_blocked(p_other) then raise exception 'contact unavailable'; end if;
  if p_other = v_uid then raise exception 'cannot chat with yourself'; end if;
  if not exists (select 1 from public.chat_profiles where id = p_other) then raise exception 'user not found'; end if;
  v_key := least(v_uid::text, p_other::text) || ':' || greatest(v_uid::text, p_other::text);
  select id into v_id from public.chat_conversations where direct_key = v_key;
  if v_id is null then
    insert into public.chat_conversations (kind, direct_key, created_by)
    values ('direct', v_key, v_uid) returning id into v_id;
  end if;
  insert into public.chat_members (conversation_id, user_id) values (v_id, v_uid), (v_id, p_other)
  on conflict do nothing;
  return v_id;
end $$;


create or replace function public.chat_create_room(p_name text, p_description text default '', p_password text default null)
returns uuid language plpgsql security definer set search_path = '' as $$
declare v_id uuid; v_uid uuid := auth.uid();
begin
  if v_uid is null then raise exception 'not authenticated'; end if;
  if not chat_safety_private.has_terms() or public.chat_is_banned() then raise exception 'community access unavailable'; end if;
  insert into public.chat_conversations (kind, name, description, password_hash, created_by)
  values ('room', trim(p_name), coalesce(p_description,''),
          case when coalesce(p_password,'') = '' then null
               else extensions.crypt(p_password, extensions.gen_salt('bf')) end,
          v_uid)
  returning id into v_id;
  insert into public.chat_members (conversation_id, user_id) values (v_id, v_uid);
  return v_id;
end $$;


create or replace function public.chat_join_room(p_room uuid, p_password text default null)
returns boolean language plpgsql security definer set search_path = '' as $$
declare v_hash text; v_uid uuid := auth.uid();
begin
  if v_uid is null then raise exception 'not authenticated'; end if;
  if not chat_safety_private.has_terms() or public.chat_is_banned() then raise exception 'community access unavailable'; end if;
  select password_hash into v_hash from public.chat_conversations
   where id = p_room and kind = 'room';
  if not found then raise exception 'room not found'; end if;
  if v_hash is not null and not exists (select 1 from public.chat_members where conversation_id = p_room and user_id = v_uid)
     and (p_password is null or extensions.crypt(p_password, v_hash) <> v_hash) then
    return false;
  end if;
  insert into public.chat_members (conversation_id, user_id) values (p_room, v_uid)
  on conflict do nothing;
  return true;
end $$;


create or replace function public.chat_my_conversations()
returns table (id uuid, kind text, title text, image_url text, other_user uuid,
               last_message text, last_message_at timestamptz, unread int)
language sql stable security definer set search_path = '' as $$
  select c.id, c.kind,
         coalesce(case when c.kind = 'direct' then op.name else c.name end, '—') as title,
         case when c.kind = 'direct' then op.avatar_url else c.image_url end as image_url,
         op.id as other_user,
         visible.last_message, coalesce(visible.created_at,c.created_at),
         (select count(*)::int from public.chat_messages msg
           where msg.conversation_id = c.id and msg.created_at > me.last_read_at
             and msg.sender_id <> me.user_id and not chat_safety_private.is_blocked(msg.sender_id)) as unread
    from public.chat_members me
    join public.chat_conversations c on c.id = me.conversation_id
    left join lateral (
      select p.id, p.name, p.avatar_url from public.chat_members om
        join public.chat_profiles p on p.id = om.user_id
       where c.kind = 'direct' and om.conversation_id = c.id and om.user_id <> me.user_id
       limit 1) op on true
   left join lateral (
     select coalesce(nullif(trim(m.body),''),'📷 صورة') last_message,m.created_at
     from public.chat_messages m where m.conversation_id=c.id
       and not chat_safety_private.is_blocked(m.sender_id)
     order by m.created_at desc limit 1
   ) visible on true
   where me.user_id = (select auth.uid())
   and (c.kind <> 'direct' or not chat_safety_private.is_blocked(op.id))
   order by coalesce(visible.created_at,c.created_at) desc;
$$;


-- Terms required to create or alter profile content.
drop policy "chat profile insert own" on public.chat_profiles;
create policy "chat profile insert own" on public.chat_profiles for insert to authenticated
with check(id=(select auth.uid()) and chat_safety_private.has_terms());
drop policy "chat profile update own" on public.chat_profiles;
create policy "chat profile update own" on public.chat_profiles for update to authenticated
using (id=(select auth.uid())) with check(id=(select auth.uid()) and chat_safety_private.has_terms() and not public.chat_is_banned());
-- The security-definer summaries expose only authorized message previews;
-- don't allow ordinary REST select to disclose stale blocked text or hashes.
revoke select on public.chat_conversations from anon, authenticated;
grant select (id,kind,name,description,image_url,created_by,created_at,last_message_at)
on public.chat_conversations to authenticated;
commit;
