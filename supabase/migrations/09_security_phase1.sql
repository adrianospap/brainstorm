-- Brainstorm · security phase 1 (audit 2026-12-04)

-- ===== C1: only own-storage (or bundled demo) URLs for listing media =====
alter table public.listings drop constraint if exists listings_img_chk;
alter table public.listings add constraint listings_img_chk check (
  img is null
  or img ~ '^img/l[0-9]{1,3}\.jpg$'
  or (img ~ '^https://jrcjeuuiywptiuoqyrjq\.supabase\.co/storage/v1/object/public/listing-images/[A-Za-z0-9/_.-]+$' and length(img) <= 400));
alter table public.listings drop constraint if exists listings_video_chk;
alter table public.listings add constraint listings_video_chk check (
  video is null
  or (video ~ '^https://jrcjeuuiywptiuoqyrjq\.supabase\.co/storage/v1/object/public/listing-videos/[A-Za-z0-9/_.-]+$' and length(video) <= 400));

-- ===== H1: profile link must be a plain http(s) URL =====
alter table public.member_profiles drop constraint if exists mp_linkedin_chk;
alter table public.member_profiles add constraint mp_linkedin_chk check (
  linkedin is null or (linkedin ~* '^https?://[^[:space:]"''<>()\\`]+$' and length(linkedin) <= 300));

-- ===== M3: length limits on free text =====
alter table public.messages drop constraint if exists messages_body_len;
alter table public.messages add constraint messages_body_len check (body is null or char_length(body) <= 4000) not valid;
alter table public.profiles drop constraint if exists profiles_name_len;
alter table public.profiles add constraint profiles_name_len check (full_name is null or char_length(full_name) <= 80) not valid;

-- ===== M1: owner cannot change id / promotion expiry =====
create or replace function public.listings_guard() returns trigger language plpgsql set search_path=public as $$
begin
  if current_user in ('authenticated','anon') and not public.is_admin() then
    new.id         := old.id;
    new.owner_id   := old.owner_id;
    new.prem       := old.prem;
    new.prem_until := old.prem_until;
    new.early      := old.early;
    new.featured   := old.featured;
    new.demo_owner := old.demo_owner;
    new.demo_age   := old.demo_age;
    new.created_at := old.created_at;
  end if;
  return new;
end $$;

-- ===== C2/C3/C4: messages are append-only; offers, answers and system messages go through functions =====
drop policy if exists "msg status" on public.messages;
drop policy if exists "msg send" on public.messages;
revoke insert, update, delete on public.messages from anon, authenticated;
grant insert (conversation_id, sender_id, kind, body) on public.messages to authenticated;
create policy "msg send" on public.messages for insert to authenticated
  with check (kind = 'text' and sender_id = (select auth.uid()) and public.is_member(conversation_id) and public.has_profile());

create or replace function public.send_offer(p_conv uuid, p_amount numeric, p_eq numeric)
returns uuid language plpgsql security definer set search_path=public as $$
declare mid uuid;
begin
  if auth.uid() is null then raise exception 'not authenticated' using errcode='42501'; end if;
  if not public.is_member(p_conv) then raise exception 'not a member' using errcode='42501'; end if;
  if not public.has_profile() then raise exception 'profile required' using errcode='42501'; end if;
  if not public.can_offer(p_conv) then raise exception 'cannot make an offer here' using errcode='42501'; end if;
  if p_amount is null or p_amount < 1 or p_amount > 1e10 then raise exception 'bad amount'; end if;
  if p_eq is not null and (p_eq <= 0 or p_eq > 100) then raise exception 'bad equity'; end if;
  update messages set status='countered' where conversation_id=p_conv and kind='offer' and status='pending';
  insert into messages(conversation_id, sender_id, kind, amount, eq, status)
    values (p_conv, auth.uid(), 'offer', p_amount, p_eq, 'pending') returning id into mid;
  return mid;
end $$;

create or replace function public.respond_offer(p_msg uuid, p_status text)
returns void language plpgsql security definer set search_path=public as $$
declare m messages;
begin
  if auth.uid() is null then raise exception 'not authenticated' using errcode='42501'; end if;
  if p_status not in ('accepted','declined') then raise exception 'bad status'; end if;
  select * into m from messages where id=p_msg for update;
  if m.id is null or m.kind <> 'offer' then raise exception 'offer not found'; end if;
  if not public.is_member(m.conversation_id) then raise exception 'not a member' using errcode='42501'; end if;
  if m.sender_id = auth.uid() then raise exception 'you cannot answer your own offer' using errcode='42501'; end if;
  if m.status <> 'pending' then raise exception 'offer already answered'; end if;
  update messages set status=p_status where id=p_msg;
  if p_status='accepted' then
    insert into messages(conversation_id, sender_id, kind) values (m.conversation_id, auth.uid(), 'deal');
  end if;
end $$;

create or replace function public.post_group_intro(p_conv uuid, p_body text)
returns void language plpgsql security definer set search_path=public as $$
declare c conversations;
begin
  select * into c from conversations where id=p_conv;
  if c.id is null or not c.is_group or c.created_by is distinct from auth.uid() then raise exception 'not allowed' using errcode='42501'; end if;
  if exists (select 1 from messages where conversation_id=p_conv and kind='sys') then return; end if;
  if char_length(coalesce(p_body,'')) > 4000 then raise exception 'too long'; end if;
  insert into messages(conversation_id, sender_id, kind, body) values (p_conv, auth.uid(), 'sys', p_body);
end $$;

revoke all on function public.send_offer(uuid,numeric,numeric) from public, anon;
revoke all on function public.respond_offer(uuid,text) from public, anon;
revoke all on function public.post_group_intro(uuid,text) from public, anon;
grant execute on function public.send_offer(uuid,numeric,numeric) to authenticated;
grant execute on function public.respond_offer(uuid,text) to authenticated;
grant execute on function public.post_group_intro(uuid,text) to authenticated;

-- ===== H4: NDA is a server-side, append-only record =====
alter table public.nda_signatures add column if not exists signer_name text;
alter table public.nda_signatures add column if not exists nda_version text not null default 'v1';
alter table public.nda_signatures add column if not exists ip text;
alter table public.nda_signatures add column if not exists user_agent text;
alter table public.nda_signatures alter column signed_at set default now();
drop policy if exists "nda own" on public.nda_signatures;
revoke insert, update, delete on public.nda_signatures from anon, authenticated;
create policy "nda read" on public.nda_signatures for select to authenticated
  using (user_id = (select auth.uid())
         or exists (select 1 from listings l where l.id = nda_signatures.listing_id and l.owner_id = (select auth.uid())));

create or replace function public.sign_nda(p_listing bigint, p_version text default 'v1')
returns void language plpgsql security definer set search_path=public as $$
declare h json; nm text;
begin
  if auth.uid() is null then raise exception 'not authenticated' using errcode='42501'; end if;
  if not exists (select 1 from listings where id=p_listing) then raise exception 'listing not found'; end if;
  if exists (select 1 from profiles where id=auth.uid() and banned) then raise exception 'account suspended' using errcode='42501'; end if;
  begin h := current_setting('request.headers', true)::json; exception when others then h := null; end;
  select full_name into nm from profiles where id=auth.uid();
  insert into nda_signatures(user_id, listing_id, signed_at, signer_name, nda_version, ip, user_agent)
  values (auth.uid(), p_listing, now(), nm, left(coalesce(p_version,'v1'),20),
          left(split_part(coalesce(h->>'x-forwarded-for', h->>'x-real-ip',''), ',', 1), 64),
          left(h->>'user-agent', 300))
  on conflict do nothing;
end $$;
revoke all on function public.sign_nda(bigint,text) from public, anon;
grant execute on function public.sign_nda(bigint,text) to authenticated;

-- ===== H2/L3: no anonymous access to offer stats or role probing =====
revoke execute on function public.round_stats(bigint) from anon, public;
revoke execute on function public.is_admin() from anon, public;
grant execute on function public.round_stats(bigint) to authenticated;
grant execute on function public.is_admin() to authenticated;

-- ===== H3: visitors do not see investors' ticket sizes =====
revoke select on public.member_profiles from anon;
grant select (user_id, role, headline, region, sectors, bio, linkedin, partner, seek, updated_at) on public.member_profiles to anon;

-- ===== H6 / M5: storage limits =====
update storage.buckets set file_size_limit = 5242880,
  allowed_mime_types = array['image/jpeg','image/png','image/webp','image/gif','image/heic']
  where id = 'listing-images';
update storage.buckets set allowed_mime_types = array[
  'application/pdf','image/jpeg','image/png','image/webp','image/heic','text/plain','text/csv',
  'application/msword','application/vnd.openxmlformats-officedocument.wordprocessingml.document',
  'application/vnd.ms-excel','application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
  'application/vnd.ms-powerpoint','application/vnd.openxmlformats-officedocument.presentationml.presentation']
  where id = 'deal-docs';

-- ===== M4: deleting a deal document also deletes its file =====
drop policy if exists "deal docs delete" on storage.objects;
create policy "deal docs delete" on storage.objects for delete to authenticated
  using (bucket_id = 'deal-docs' and public.doc_member((storage.foldername(objects.name))[1])
         and exists (select 1 from public.deal_docs d where d.path = objects.name and d.uploader = (select auth.uid())));
