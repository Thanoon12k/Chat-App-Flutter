-- Synthetic PostgreSQL harness. No real users, network or Storage API.
-- This checks SQL authorization semantics but not Supabase Storage download,
-- signed CDN URL expiry, Edge Functions, FCM, migrations against production.
create role authenticated; create role anon;
create schema auth; create schema storage; create schema extensions;
create extension if not exists pgcrypto schema extensions;
create table auth.users(id uuid primary key);
create function auth.uid() returns uuid language sql stable as $$
 select nullif(current_setting('request.jwt.claim.sub',true),'')::uuid
$$;
grant usage on schema auth,storage to authenticated,anon;
grant execute on function auth.uid() to authenticated,anon;
create table storage.buckets(id text primary key,name text,public bool,file_size_limit bigint,allowed_mime_types text[]);
create table storage.objects(name text,bucket_id text,owner_id text,primary key(bucket_id,name));
create function storage.foldername(name text) returns text[] language sql immutable as $$
select array_remove(string_to_array(name,'/'),split_part(name,'/',array_length(string_to_array(name,'/'),1)))
$$;
alter table storage.objects enable row level security;
grant select,insert,update,delete on storage.objects to authenticated;
create publication supabase_realtime;
\ir ../schema.sql
\ir ../admin.sql
grant select,insert,update,delete on all tables in schema public to authenticated;
grant usage,select on all sequences in schema public to authenticated;
\ir ../play_safety_staged.sql
insert into auth.users(id) values('00000000-0000-0000-0000-000000000001'),('00000000-0000-0000-0000-000000000002'),('00000000-0000-0000-0000-000000000003');
insert into public.chat_profiles(id,name) select id, 'Test '||right(id::text,1) from auth.users;
insert into public.chat_terms_acceptance(user_id,version) select id,1 from auth.users;
insert into public.chat_conversations(id,kind,direct_key,created_by)
 values('10000000-0000-0000-0000-000000000001','direct','test-pair','00000000-0000-0000-0000-000000000001');
insert into public.chat_members(conversation_id,user_id) select '10000000-0000-0000-0000-000000000001',id
from auth.users where right(id::text,1) in ('1','2');
insert into storage.objects values('00000000-0000-0000-0000-000000000001/msg-123.jpg','chat-media','00000000-0000-0000-0000-000000000001');
insert into public.chat_messages(conversation_id,sender_id,image_url)
values('10000000-0000-0000-0000-000000000001','00000000-0000-0000-0000-000000000001',
'https://synthetic.test/storage/v1/object/public/chat-media/00000000-0000-0000-0000-000000000001/msg-123.jpg');
do $$begin if exists(select 1 from storage.buckets where id='chat-media' and public) then raise exception 'bucket not private'; end if; end$$;
set role authenticated;
select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-000000000003',false);
do $$begin
if exists(select 1 from storage.objects where bucket_id='chat-media') then raise exception 'outsider sees conversation media'; end if;
if exists(select 1 from chat_messages) then raise exception 'outsider sees messages'; end if;
update chat_profiles set avatar_url='https://synthetic.test/storage/v1/object/public/chat-media/00000000-0000-0000-0000-000000000001/msg-123.jpg' where id=auth.uid();
if exists(select 1 from storage.objects where bucket_id='chat-media') then raise exception 'forged avatar exposed private media'; end if;
begin insert into chat_reports(reporter_id,target_kind,target_id,reason)
 values(auth.uid(),'message','1','spam'); raise exception 'outsider report accepted';
exception when insufficient_privilege then null; end;
end$$;
select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-000000000002',false);
do $$begin
if not exists(select 1 from storage.objects where bucket_id='chat-media') then raise exception 'member cannot access authorized image'; end if;
if not exists(select 1 from chat_messages) then raise exception 'member cannot see messages'; end if;
insert into chat_reports(reporter_id,target_kind,target_id,reason) values(auth.uid(),'message','1','spam');
insert into chat_deletion_requests(user_id) values(auth.uid());
insert into chat_blocks(blocker_id,blocked_id) values(auth.uid(),'00000000-0000-0000-0000-000000000001');
if exists(select 1 from chat_messages) then raise exception 'blocked messages visible'; end if;
if exists(select 1 from storage.objects) then raise exception 'blocked message objects visible'; end if;
begin insert into chat_messages(conversation_id,sender_id,body) values('10000000-0000-0000-0000-000000000001', auth.uid(),'test blocked'); raise exception 'blocked send accepted';
exception when insufficient_privilege then null; end;
end$$;
select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-000000000001',false);
do $$begin
begin insert into chat_messages(conversation_id,sender_id,body) values('10000000-0000-0000-0000-000000000001', auth.uid(),'test blocked'); raise exception 'incoming blocked send accepted';
exception when insufficient_privilege then null; end;
if exists(select 1 from chat_reports) then raise exception 'unrelated report disclosed'; end if;
if exists(select 1 from chat_deletion_requests) then raise exception 'unrelated deletion request disclosed'; end if;
end$$;
reset role;
select 'synthetic SQL checks passed';
