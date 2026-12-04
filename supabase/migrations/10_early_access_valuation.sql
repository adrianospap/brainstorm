-- Brainstorm · server-side valuation + 24h Premium early access (2026-12-04)

-- ===== valuation computed on the server (owners can no longer write `an`) =====
alter table public.listings add column if not exists hot_score numeric;

create or replace function public.sec_mult(p_sec text) returns numeric[] language sql immutable as $$
  select case p_sec
    when 'food' then array[1.5,2.5] when 'retail' then array[2,4] when 'ecom' then array[2.3,3.3]
    when 'services' then array[2,3] when 'tourism' then array[2.5,4] when 'tech' then array[2.5,4]
    when 'health' then array[3,6] when 'agri' then array[2,4] when 'cafe' then array[1.5,2.5]
    when 'hosp' then array[3,5] when 'realty' then array[2,4] when 'energy' then array[3,5]
    when 'fnb' then array[2,3.5] when 'industry' then array[2.5,4] when 'logistics' then array[2,3.5]
    when 'shipping' then array[2.5,4.5] when 'edu' then array[2,3.5] when 'beauty' then array[1.5,3]
    when 'fintech' then array[3,6] when 'media' then array[2,3.5] when 'sports' then array[2,3.5]
    when 'pets' then array[2,3.5] when 'auto' then array[1.5,3] when 'fashion' then array[1.5,3]
    when 'platforms' then array[3,6] else array[2,3] end::numeric[]
$$;

-- revenue multiples, used only when there is revenue but no profit yet
create or replace function public.rev_mult(p_sec text) returns numeric[] language sql immutable as $$
  select case when p_sec in ('tech','platforms','fintech','health','media') then array[1,3]
              when p_sec in ('ecom','edu','energy','industry') then array[0.6,1.5]
              else array[0.4,1] end::numeric[]
$$;

create or replace function public.compute_an(l public.listings) returns jsonb language plpgsql immutable as $$
declare pr numeric := nullif(l.metrics->>'pr','')::numeric; rv numeric := nullif(l.metrics->>'rev','')::numeric;
        risk int := case l.type when 'business' then 3 when 'startup' then 4 when 'invention' then 4 else 5 end;
        p numeric; m numeric[];
begin
  if pr is not null and pr > 0 then
    p := pr*12; m := public.sec_mult(l.sec);
    return jsonb_build_object('b','profit','m',p,'mult',to_jsonb(m),'p',p,'risk',risk);
  end if;
  if rv is not null and rv > 0 then
    m := public.rev_mult(l.sec);
    return jsonb_build_object('b','rev_f','m',rv*12,'mult',to_jsonb(m),'exit',true,'risk',greatest(risk,4));
  end if;
  return jsonb_build_object('b','none','risk',risk);
end $$;

-- higher = better deal: valuation midpoint / asked price
create or replace function public.compute_hot(l public.listings) returns numeric language plpgsql immutable as $$
declare a jsonb := l.an; asked numeric; mid numeric;
begin
  if a is null or a->'mult' is null or (a->>'m') is null then return null; end if;
  asked := case when l.seek='sale' then l.amount when l.eq > 0 then l.amount/(l.eq/100) else null end;
  if asked is null or asked <= 0 then return null; end if;
  mid := (a->>'m')::numeric * ((a->'mult'->>0)::numeric + (a->'mult'->>1)::numeric)/2;
  return round(mid/asked, 4);
end $$;

create or replace function public.listings_valuate() returns trigger language plpgsql set search_path=public as $$
begin
  if new.owner_id is not null then new.an := public.compute_an(new); end if;   -- curated demo rows keep their own
  new.hot_score := public.compute_hot(new);
  return new;
end $$;
drop trigger if exists listings_valuate on public.listings;
create trigger listings_valuate before insert or update on public.listings
  for each row execute function public.listings_valuate();
update public.listings set an = an;   -- fill hot_score / recompute for existing rows

-- ===== 24h Premium early access =====
create or replace function public.is_premium_now() returns boolean language sql stable security definer set search_path=public as $$
  select coalesce((select premium and (premium_until is null or premium_until > now()) from profiles where id = auth.uid()), false)
$$;

create or replace function public.early_hot_ids() returns bigint[] language sql stable security definer set search_path=public as $$
  select coalesce(array_agg(id), '{}') from (
    select l.id from listings l
    where l.created_at > now() - interval '24 hours'
      and not (l.prem and (l.prem_until is null or l.prem_until > now()))
      and l.status = 'active'
      and not (l.sec = any(coalesce((select sectors from member_profiles where user_id = auth.uid()), '{}')))
    order by l.hot_score desc nulls last, l.created_at desc
    limit 2) s
$$;

create or replace function public.listing_visible(l public.listings) returns boolean language sql stable security definer set search_path=public as $$
  select l.created_at <= now() - interval '24 hours'
      or (l.prem and (l.prem_until is null or l.prem_until > now()))
      or (auth.uid() is not null and l.owner_id = auth.uid())
      or (auth.uid() is not null and public.is_admin())
      or (auth.uid() is not null and public.is_premium_now() and (
            l.sec = any(coalesce((select sectors from member_profiles where user_id = auth.uid()), '{}'))
            or l.id = any(public.early_hot_ids())))
$$;

drop policy if exists "listings read" on public.listings;
create policy "listings read" on public.listings for select to public using (public.listing_visible(listings));

-- teaser for non-Premium visitors: how many new listings wait for them, plus up to 3 images (shown blurred)
create or replace function public.early_teaser() returns jsonb language sql stable security definer set search_path=public as $$
  select jsonb_build_object('n', count(*), 'imgs', coalesce((array_agg(img order by created_at desc) filter (where img is not null))[1:3], '{}'),
                            'next', min(created_at) + interval '24 hours')
  from listings l
  where l.created_at > now() - interval '24 hours' and l.status = 'active'
    and not (l.prem and (l.prem_until is null or l.prem_until > now()))
    and (auth.uid() is null or l.owner_id is distinct from auth.uid())
    and not public.listing_visible(l)
$$;

revoke all on function public.listing_visible(public.listings) from public;
revoke all on function public.early_hot_ids() from public;
revoke all on function public.is_premium_now() from public;
revoke all on function public.early_teaser() from public;
grant execute on function public.listing_visible(public.listings) to anon, authenticated;
grant execute on function public.early_hot_ids() to anon, authenticated;
grant execute on function public.is_premium_now() to anon, authenticated;
grant execute on function public.early_teaser() to anon, authenticated;
