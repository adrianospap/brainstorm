-- Brainstorm · phase 2 hardening + Premium perks (2026-12-04)

-- ===== performance: indexes on foreign keys =====
create index if not exists cm_user_idx on public.conversation_members(user_id);
create index if not exists conv_created_by_idx on public.conversations(created_by);
create index if not exists conv_listing_idx on public.conversations(listing_id);
create index if not exists dd_uploader_idx on public.deal_docs(uploader);
create index if not exists fav_listing_idx on public.favorites(listing_id);
create index if not exists listings_owner_idx on public.listings(owner_id);
create index if not exists listings_created_idx on public.listings(created_at desc);
create index if not exists msg_sender_idx on public.messages(sender_id, created_at desc);
create index if not exists msg_conv_idx on public.messages(conversation_id, created_at);
create index if not exists nda_listing_idx on public.nda_signatures(listing_id);
create index if not exists pmr_listing_idx on public.pm_requests(listing_id);
create index if not exists pmr_user_idx on public.pm_requests(user_id);
create index if not exists reports_reporter_idx on public.reports(reporter);
create index if not exists outs_user_idx on public.round_outs(user_id);

-- ===== performance: evaluate auth.uid() once per query, not per row =====
alter policy "profiles update" on public.profiles using (id = (select auth.uid())) with check (id = (select auth.uid()));
alter policy "listings update" on public.listings using (owner_id = (select auth.uid())) with check (owner_id = (select auth.uid()));
alter policy "listings delete" on public.listings using (owner_id = (select auth.uid()));
alter policy "listings insert" on public.listings with check (owner_id = (select auth.uid()) and demo_owner is null and demo_age is null and prem = false and early = false and public.has_profile());
alter policy "secrets read" on public.listing_secrets using (
  exists (select 1 from listings l where l.id = listing_secrets.listing_id and l.owner_id = (select auth.uid()))
  or exists (select 1 from nda_signatures n where n.listing_id = listing_secrets.listing_id and n.user_id = (select auth.uid())));
alter policy "secrets write" on public.listing_secrets with check (exists (select 1 from listings l where l.id = listing_secrets.listing_id and l.owner_id = (select auth.uid())));
alter policy "secrets edit" on public.listing_secrets using (exists (select 1 from listings l where l.id = listing_secrets.listing_id and l.owner_id = (select auth.uid())));
alter policy "fav own" on public.favorites using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
alter policy "reports own" on public.reports using (reporter = (select auth.uid()));
alter policy "reports insert" on public.reports with check (reporter = (select auth.uid()));
alter policy "mp write" on public.member_profiles using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
alter policy "outs insert" on public.round_outs with check (user_id = (select auth.uid()) and exists (select 1 from member_profiles p where p.user_id = (select auth.uid()) and p.inv is not null));
alter policy "outs read" on public.round_outs using (user_id = (select auth.uid()) or exists (select 1 from listings l where l.id = round_outs.listing_id and l.owner_id = (select auth.uid())));
alter policy "docs add" on public.deal_docs with check (uploader = (select auth.uid()) and public.is_member(conversation_id) and split_part(path, '/', 1) = conversation_id::text);
alter policy "docs delete" on public.deal_docs using (uploader = (select auth.uid()));
alter policy "pmr insert" on public.pm_requests with check (user_id = (select auth.uid()) and status = 'pending' and decided_at is null and (kind = 'sub' or exists (select 1 from listings l where l.id = pm_requests.listing_id and l.owner_id = (select auth.uid()))));
alter policy "pmr read" on public.pm_requests using (user_id = (select auth.uid()) or public.is_admin());

-- ===== banned users: listings hidden, no further changes =====
create or replace function public.listing_visible(l public.listings) returns boolean language sql stable security definer set search_path=public as $$
  select
    (auth.uid() is not null and l.owner_id = auth.uid())
    or (auth.uid() is not null and public.is_admin())
    or (
      not exists (select 1 from profiles p where p.id = l.owner_id and p.banned)
      and (
        l.created_at <= now() - interval '24 hours'
        or (l.prem and (l.prem_until is null or l.prem_until > now()))
        or (auth.uid() is not null and public.is_premium_now() and (
              l.sec = any(coalesce((select sectors from member_profiles where user_id = auth.uid()), '{}'))
              or l.id = any(public.early_hot_ids())))))
$$;
drop trigger if exists listings_block_banned_upd on public.listings;
create trigger listings_block_banned_upd before update on public.listings for each row execute function public.block_banned();
drop trigger if exists mp_block_banned on public.member_profiles;
create trigger mp_block_banned before insert or update on public.member_profiles for each row execute function public.block_banned();
drop trigger if exists reports_block_banned on public.reports;
create trigger reports_block_banned before insert on public.reports for each row execute function public.block_banned();
drop trigger if exists docs_block_banned on public.deal_docs;
create trigger docs_block_banned before insert on public.deal_docs for each row execute function public.block_banned();

-- ===== anti-spam rate limits (admins exempt) =====
create or replace function public.rate_limit() returns trigger language plpgsql security definer set search_path=public as $$
declare u uuid := auth.uid(); n int;
begin
  if u is null or public.is_admin() then return new; end if;
  if tg_table_name = 'messages' then
    select count(*) into n from messages where sender_id = u and created_at > now() - interval '1 minute';
    if n >= 30 then raise exception 'rate_limit' using errcode = 'P0001', hint = 'Πολλά μηνύματα σε λίγο χρόνο. Δοκίμασε σε ένα λεπτό.'; end if;
  elsif tg_table_name = 'listings' then
    select count(*) into n from listings where owner_id = u and created_at > now() - interval '24 hours';
    if n >= 5 then raise exception 'rate_limit' using errcode = 'P0001', hint = 'Έως 5 νέες αγγελίες την ημέρα.'; end if;
  elsif tg_table_name = 'reports' then
    select count(*) into n from reports where reporter = u and created_at > now() - interval '24 hours';
    if n >= 20 then raise exception 'rate_limit' using errcode = 'P0001'; end if;
  elsif tg_table_name = 'conversations' then
    select count(*) into n from conversations where created_by = u and created_at > now() - interval '1 hour';
    if n >= 30 then raise exception 'rate_limit' using errcode = 'P0001'; end if;
  elsif tg_table_name = 'nda_signatures' then
    select count(*) into n from nda_signatures where user_id = u and signed_at > now() - interval '24 hours';
    if n >= 50 then raise exception 'rate_limit' using errcode = 'P0001'; end if;
  end if;
  return new;
end $$;
revoke all on function public.rate_limit() from public, anon, authenticated;
drop trigger if exists messages_rate on public.messages;      create trigger messages_rate before insert on public.messages for each row execute function public.rate_limit();
drop trigger if exists listings_rate on public.listings;      create trigger listings_rate before insert on public.listings for each row execute function public.rate_limit();
drop trigger if exists reports_rate on public.reports;        create trigger reports_rate before insert on public.reports for each row execute function public.rate_limit();
drop trigger if exists conv_rate on public.conversations;     create trigger conv_rate before insert on public.conversations for each row execute function public.rate_limit();
drop trigger if exists nda_rate on public.nda_signatures;     create trigger nda_rate before insert on public.nda_signatures for each row execute function public.rate_limit();

-- ===== admin audit log =====
create table if not exists public.admin_log(
  id bigserial primary key,
  at timestamptz not null default now(),
  actor uuid,
  action text not null,
  target text,
  detail jsonb);
create index if not exists admin_log_at_idx on public.admin_log(at desc);
alter table public.admin_log enable row level security;
revoke all on public.admin_log from anon, authenticated;
grant select on public.admin_log to authenticated;
drop policy if exists "log admin read" on public.admin_log;
create policy "log admin read" on public.admin_log for select to authenticated using (public.is_admin());

create or replace function public.admin_audit() returns trigger language plpgsql security definer set search_path=public as $$
declare u uuid := auth.uid(); d jsonb;
begin
  if u is null or not public.is_admin() then return coalesce(new, old); end if;
  if tg_table_name = 'profiles' then
    if new.premium is distinct from old.premium or new.banned is distinct from old.banned or new.is_admin is distinct from old.is_admin or new.premium_until is distinct from old.premium_until then
      insert into admin_log(actor, action, target, detail) values (u, 'user', new.id::text,
        jsonb_build_object('premium', new.premium, 'banned', new.banned, 'admin', new.is_admin, 'premium_until', new.premium_until));
    end if;
  elsif tg_table_name = 'listings' then
    if tg_op = 'DELETE' then
      if old.owner_id is distinct from u then insert into admin_log(actor, action, target, detail) values (u, 'listing_delete', old.id::text, jsonb_build_object('title', old.title)); end if;
      return old;
    end if;
    if new.owner_id is distinct from u then
      d := jsonb_strip_nulls(jsonb_build_object(
        'status', case when new.status is distinct from old.status then new.status end,
        'prem', case when new.prem is distinct from old.prem or new.prem_until is distinct from old.prem_until then new.prem end,
        'featured', case when new.featured is distinct from old.featured then new.featured end));
      insert into admin_log(actor, action, target, detail) values (u, 'listing_edit', new.id::text, d);
    end if;
  elsif tg_table_name = 'reports' then
    insert into admin_log(actor, action, target, detail) values (u, 'report', new.id::text, jsonb_build_object('status', new.status));
  elsif tg_table_name = 'pm_requests' then
    insert into admin_log(actor, action, target, detail) values (u, 'premium_request', new.id::text, jsonb_build_object('status', new.status, 'kind', new.kind));
  end if;
  return coalesce(new, old);
end $$;
revoke all on function public.admin_audit() from public, anon, authenticated;
drop trigger if exists profiles_audit on public.profiles;   create trigger profiles_audit after update on public.profiles for each row execute function public.admin_audit();
drop trigger if exists listings_audit on public.listings;   create trigger listings_audit after update or delete on public.listings for each row execute function public.admin_audit();
drop trigger if exists reports_audit on public.reports;     create trigger reports_audit after update on public.reports for each row execute function public.admin_audit();
drop trigger if exists pmr_audit on public.pm_requests;     create trigger pmr_audit after update on public.pm_requests for each row execute function public.admin_audit();

-- ===== Premium perks =====
create table if not exists public.perks(
  id bigserial primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  kind text not null check (kind in ('boost')),
  listing_id bigint references public.listings(id) on delete set null,
  used_at timestamptz not null default now());
create index if not exists perks_user_idx on public.perks(user_id, kind, used_at desc);
create index if not exists perks_listing_idx on public.perks(listing_id);
alter table public.perks enable row level security;
revoke all on public.perks from anon, authenticated;

-- free members: up to 3 new conversations a month with listing owners; Premium: unlimited
create or replace function public.free_contacts_used() returns int language sql stable security definer set search_path=public as $$
  select count(*)::int from conversations c join listings l on l.id = c.listing_id
  where c.created_by = auth.uid() and not c.is_group and l.owner_id is distinct from auth.uid()
    and c.created_at > now() - interval '30 days'
$$;

create or replace function public.create_conversation(p_listing bigint, p_members uuid[], p_group boolean)
returns uuid language plpgsql security definer set search_path=public as $$
declare cid uuid; m uuid; v_owner uuid;
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  select owner_id into v_owner from listings where id = p_listing;
  if v_owner is null then raise exception 'listing has no real owner'; end if;
  if not p_group then
    if not (v_owner = auth.uid() or v_owner = p_members[1]) then
      raise exception 'a 1:1 conversation must include the listing owner';
    end if;
    select c.id into cid from conversations c
     where c.listing_id = p_listing and not c.is_group
       and exists (select 1 from conversation_members x where x.conversation_id = c.id and x.user_id = auth.uid())
       and exists (select 1 from conversation_members x where x.conversation_id = c.id and x.user_id = p_members[1])
     limit 1;
    if cid is not null then return cid; end if;
    if v_owner <> auth.uid() and not public.is_premium_now() and not public.is_admin() and public.free_contacts_used() >= 3 then
      raise exception 'free_limit' using errcode = 'P0001', hint = 'Free members can start 3 new conversations a month.';
    end if;
  else
    if v_owner <> auth.uid() then raise exception 'only the owner can create a group'; end if;
  end if;
  insert into conversations (listing_id, is_group, created_by) values (p_listing, p_group, auth.uid()) returning id into cid;
  insert into conversation_members values (cid, auth.uid());
  foreach m in array p_members loop
    if m is not null and m <> auth.uid() then
      insert into conversation_members values (cid, m) on conflict do nothing;
    end if;
  end loop;
  return cid;
end $$;

-- what the signed-in member has left this month
create or replace function public.my_quota() returns jsonb language sql stable security definer set search_path=public as $$
  select jsonb_build_object(
    'premium', public.is_premium_now(),
    'contacts_used', public.free_contacts_used(),
    'contacts_limit', 3,
    'free_boost', public.is_premium_now() and not exists (select 1 from perks where user_id = auth.uid() and kind = 'boost' and used_at > now() - interval '30 days'),
    'next_boost', (select max(used_at) + interval '30 days' from perks where user_id = auth.uid() and kind = 'boost'))
$$;

-- Premium: one free 7-day promotion every 30 days
create or replace function public.use_free_boost(p_listing bigint) returns timestamptz language plpgsql security definer set search_path=public as $$
declare l listings; until timestamptz;
begin
  if auth.uid() is null then raise exception 'not authenticated' using errcode='42501'; end if;
  if not public.is_premium_now() then raise exception 'premium only' using errcode='42501'; end if;
  select * into l from listings where id = p_listing for update;
  if l.id is null or l.owner_id is distinct from auth.uid() then raise exception 'not your listing' using errcode='42501'; end if;
  if l.status <> 'active' then raise exception 'listing not active'; end if;
  if exists (select 1 from perks where user_id = auth.uid() and kind = 'boost' and used_at > now() - interval '30 days') then
    raise exception 'free boost already used' using errcode='P0001';
  end if;
  until := greatest(coalesce(l.prem_until, now()), now()) + interval '7 days';
  update listings set prem = true, prem_until = until where id = p_listing;
  insert into perks(user_id, kind, listing_id) values (auth.uid(), 'boost', p_listing);
  return until;
end $$;

revoke all on function public.free_contacts_used() from public, anon;
revoke all on function public.my_quota() from public, anon;
revoke all on function public.use_free_boost(bigint) from public, anon;
grant execute on function public.free_contacts_used() to authenticated;
grant execute on function public.my_quota() to authenticated;
grant execute on function public.use_free_boost(bigint) to authenticated;
