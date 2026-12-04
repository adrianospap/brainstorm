-- Brainstorm · direct messages + share listing in chat (2026-12-04)
alter table public.member_profiles add column if not exists open_dm boolean not null default false;
grant select (open_dm) on public.member_profiles to anon, authenticated;
alter table public.conversations alter column listing_id drop not null;
alter table public.messages drop constraint if exists messages_kind_check;
alter table public.messages add constraint messages_kind_check check (kind in ('text','offer','sys','deal','share'));
alter policy "msg send" on public.messages with check (
  sender_id = (select auth.uid()) and public.is_member(conversation_id) and public.has_profile()
  and (kind = 'text'
       or (kind = 'share' and body ~ '^[0-9]{1,12}$' and exists (select 1 from public.listings l where l.id = body::bigint))));
create or replace function public.free_contacts_used() returns int language sql stable security definer set search_path=public as $$
  select count(*)::int from conversations c left join listings l on l.id = c.listing_id
  where c.created_by = auth.uid() and not c.is_group
    and (c.listing_id is null or l.owner_id is distinct from auth.uid())
    and c.created_at > now() - interval '30 days'
$$;
create or replace function public.create_dm(p_user uuid) returns uuid language plpgsql security definer set search_path=public as $$
declare cid uuid; me uuid := auth.uid();
begin
  if me is null then raise exception 'not authenticated' using errcode='42501'; end if;
  if p_user is null or p_user = me then raise exception 'bad user'; end if;
  if exists (select 1 from profiles where id = me and banned) then raise exception 'account suspended' using errcode='42501'; end if;
  if not public.has_profile() then raise exception 'profile_required' using errcode='P0001'; end if;
  select c.id into cid from conversations c
   where c.listing_id is null and not c.is_group
     and exists (select 1 from conversation_members x where x.conversation_id = c.id and x.user_id = me)
     and exists (select 1 from conversation_members x where x.conversation_id = c.id and x.user_id = p_user)
   limit 1;
  if cid is not null then return cid; end if;
  if not exists (select 1 from member_profiles where user_id = p_user and open_dm)
     or exists (select 1 from profiles where id = p_user and banned) then
    raise exception 'dm_closed' using errcode='P0001';
  end if;
  if not public.is_premium_now() and not public.is_admin() and public.free_contacts_used() >= 3 then
    raise exception 'free_limit' using errcode = 'P0001';
  end if;
  insert into conversations (listing_id, is_group, created_by) values (null, false, me) returning id into cid;
  insert into conversation_members values (cid, me), (cid, p_user);
  return cid;
end $$;
revoke all on function public.create_dm(uuid) from public, anon;
grant execute on function public.create_dm(uuid) to authenticated;
