-- Brainstorm · auto-translation (2026-12-04)
alter table public.listings add column if not exists tr jsonb;
alter table public.member_profiles add column if not exists tr jsonb;
grant select (tr) on public.member_profiles to anon, authenticated;
create or replace function public.listings_guard() returns trigger language plpgsql set search_path=public as $$
begin
  if current_user in ('authenticated','anon') and not public.is_admin() then
    new.id := old.id; new.owner_id := old.owner_id; new.prem := old.prem; new.prem_until := old.prem_until;
    new.early := old.early; new.featured := old.featured; new.demo_owner := old.demo_owner; new.demo_age := old.demo_age;
    new.created_at := old.created_at;
  end if;
  if current_user in ('authenticated','anon') then
    new.tr := case when new.title is not distinct from old.title and new.descr is not distinct from old.descr and new.pitch is not distinct from old.pitch then old.tr else null end;
  end if;
  return new;
end $$;
create or replace function public.listings_tr_ins() returns trigger language plpgsql set search_path=public as $$
begin
  if current_user in ('authenticated','anon') then new.tr := null; end if;
  return new;
end $$;
drop trigger if exists listings_tr_ins on public.listings;
create trigger listings_tr_ins before insert on public.listings for each row execute function public.listings_tr_ins();
create or replace function public.mp_tr_guard() returns trigger language plpgsql set search_path=public as $$
begin
  if current_user in ('authenticated','anon') then
    if tg_op = 'INSERT' then new.tr := null;
    else new.tr := case when new.headline is not distinct from old.headline and new.bio is not distinct from old.bio then old.tr else null end;
    end if;
  end if;
  return new;
end $$;
drop trigger if exists mp_tr_guard on public.member_profiles;
create trigger mp_tr_guard before insert or update on public.member_profiles for each row execute function public.mp_tr_guard();
revoke all on function public.listings_tr_ins() from public, anon, authenticated;
revoke all on function public.mp_tr_guard() from public, anon, authenticated;
