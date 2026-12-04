-- Brainstorm · hardening (2026-12-04)
alter function public.sec_mult set search_path = public;
alter function public.rev_mult set search_path = public;
alter function public.compute_an set search_path = public;
alter function public.compute_hot set search_path = public;
revoke select on public.profiles from anon, authenticated;
grant select (id, full_name, verified, premium, created_at, avatar_url) on public.profiles to anon, authenticated;
create or replace function public.my_profile() returns setof public.profiles language sql stable security definer set search_path=public as $$
  select * from profiles where id = auth.uid()
$$;
revoke all on function public.my_profile() from public, anon;
grant execute on function public.my_profile() to authenticated;
