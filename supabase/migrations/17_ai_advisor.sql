-- 17 · AI advisor (Edge Function "ai", Google Gemini). Usage limits per user and day, and one free trial per user.
create table if not exists public.ai_usage (
  user_id uuid not null references auth.users(id) on delete cascade,
  day date not null default (now() at time zone 'Europe/Athens')::date,
  n int not null default 0,
  primary key (user_id, day)
);
create table if not exists public.ai_trials (
  user_id uuid primary key references auth.users(id) on delete cascade,
  listing_id bigint,
  n int not null default 0,
  used_at timestamptz not null default now()
);
alter table public.ai_usage enable row level security;
alter table public.ai_trials enable row level security;
revoke all on public.ai_usage, public.ai_trials from anon, authenticated;
create policy ai_usage_own on public.ai_usage for select to authenticated using (user_id = auth.uid());
create policy ai_trials_own on public.ai_trials for select to authenticated using (user_id = auth.uid());
grant select on public.ai_usage, public.ai_trials to authenticated;
