-- Brainstorm · video calls (LiveKit) (2026-12-15)
create table if not exists public.calls(
  id uuid primary key default gen_random_uuid(),
  conversation_id uuid not null references public.conversations(id) on delete cascade,
  started_by uuid not null references auth.users(id) on delete cascade,
  room text not null unique,
  minutes int not null,
  created_at timestamptz not null default now(),
  ends_at timestamptz not null,
  status text not null default 'live' check (status in ('live','ended')));
create index if not exists calls_conv_idx on public.calls(conversation_id, ends_at desc);
create index if not exists calls_starter_idx on public.calls(started_by, created_at desc);
create index if not exists calls_created_idx on public.calls(created_at desc);
alter table public.calls enable row level security;
revoke all on public.calls from anon, authenticated;
grant select on public.calls to authenticated;
drop policy if exists "calls members read" on public.calls;
create policy "calls members read" on public.calls for select to authenticated using (public.is_member(conversation_id));
alter table public.messages drop constraint if exists messages_kind_check;
alter table public.messages add constraint messages_kind_check check (kind in ('text','offer','sys','deal','share','call'));
