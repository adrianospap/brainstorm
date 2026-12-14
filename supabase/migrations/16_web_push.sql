-- Brainstorm · web push notifications (2026-12-15)
-- Keys live in Supabase Vault (vapid_private, vapid_public, push_hook) and are NOT in this file.
create extension if not exists pg_net;
create table if not exists public.push_subs(
  id bigserial primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  endpoint text not null unique check (endpoint ~ '^https://' and length(endpoint) < 1000),
  p256dh text not null check (length(p256dh) < 200),
  auth text not null check (length(auth) < 100),
  prefs jsonb not null default '{"msg":true,"call":true,"offer":true}'::jsonb,
  created_at timestamptz not null default now());
create index if not exists push_subs_user_idx on public.push_subs(user_id);
alter table public.push_subs enable row level security;
revoke all on public.push_subs from anon, authenticated;
grant select, insert, update, delete on public.push_subs to authenticated;
grant usage on sequence public.push_subs_id_seq to authenticated;
drop policy if exists "push own" on public.push_subs;
create policy "push own" on public.push_subs for all to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
create or replace function public.push_config() returns jsonb language sql stable security definer set search_path=public, vault as $$
  select jsonb_object_agg(name, decrypted_secret) from vault.decrypted_secrets where name in ('vapid_private','vapid_public','push_hook')
$$;
revoke all on function public.push_config() from public, anon, authenticated;
grant execute on function public.push_config() to service_role;
create or replace function public.push_on_message() returns trigger language plpgsql security definer set search_path=public, vault, net as $$
declare hook text;
begin
  select decrypted_secret into hook from vault.decrypted_secrets where name = 'push_hook';
  if hook is null then return new; end if;
  perform net.http_post(
    url := 'https://jrcjeuuiywptiuoqyrjq.supabase.co/functions/v1/push',
    headers := jsonb_build_object('Content-Type','application/json','x-push-secret',hook),
    body := jsonb_build_object('id', new.id),
    timeout_milliseconds := 5000);
  return new;
exception when others then return new;
end $$;
revoke all on function public.push_on_message() from public, anon, authenticated;
drop trigger if exists messages_push on public.messages;
create trigger messages_push after insert on public.messages for each row execute function public.push_on_message();
