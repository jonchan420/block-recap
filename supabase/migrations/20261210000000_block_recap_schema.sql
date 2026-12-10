-- Block Recap '26 schema: cached 311 aggregates per zip, the recap model, and the live room feed.

create table public.zips (
  zip text primary key check (zip ~ '^1\d{4}$'),
  borough text,
  neighborhood text,
  population int,
  total int not null default 0,
  fetched_at timestamptz not null default now()
);
create table public.zip_complaints (zip text not null references public.zips(zip) on delete cascade, complaint_type text not null, n int not null, primary key (zip, complaint_type));
create table public.zip_hours (zip text not null references public.zips(zip) on delete cascade, hour smallint not null, n int not null, primary key (zip, hour));
create table public.zip_dows (zip text not null references public.zips(zip) on delete cascade, dow smallint not null, n int not null, primary key (zip, dow));
create table public.zip_months (zip text not null references public.zips(zip) on delete cascade, month smallint not null, n int not null, primary key (zip, month));
create table public.lookups (
  id bigint generated always as identity primary key,
  zip text not null references public.zips(zip) on delete cascade,
  chaos int,
  archetype text,
  created_at timestamptz not null default now()
);
create index on public.lookups (created_at desc);
create table public.app_secrets (key text primary key, value text not null);

alter table public.zips enable row level security;
alter table public.zip_complaints enable row level security;
alter table public.zip_hours enable row level security;
alter table public.zip_dows enable row level security;
alter table public.zip_months enable row level security;
alter table public.lookups enable row level security;
alter table public.app_secrets enable row level security; -- no policies: service role only

create policy "open data is public" on public.zips for select to anon, authenticated using (true);
create policy "open data is public" on public.zip_complaints for select to anon, authenticated using (true);
create policy "open data is public" on public.zip_hours for select to anon, authenticated using (true);
create policy "open data is public" on public.zip_dows for select to anon, authenticated using (true);
create policy "open data is public" on public.zip_months for select to anon, authenticated using (true);
create policy "live feed is public" on public.lookups for select to anon, authenticated using (true);
-- no insert/update/delete policies: writes only through record_lookup() or the service role

create or replace function public.get_recap(p_zip text)
returns jsonb
language sql stable
set search_path = ''
as $$
with cat as (
  select c.zip, max(z.population) as population,
    sum(c.n) as total,
    coalesce(sum(c.n) filter (where c.complaint_type ilike 'noise%'),0) as noise,
    coalesce(sum(c.n) filter (where c.complaint_type = 'Rodent'),0) as rats,
    coalesce(sum(c.n) filter (where c.complaint_type = 'HEAT/HOT WATER'),0) as heat,
    coalesce(sum(c.n) filter (where c.complaint_type in ('Illegal Parking','Blocked Driveway')),0) as parking
  from public.zip_complaints c join public.zips z using (zip)
  group by c.zip having sum(c.n) >= 300
),
night as (
  select zip, (sum(n) filter (where hour >= 22 or hour < 4))::numeric / nullif(sum(n),0) as night_share
  from public.zip_hours group by zip
),
ranked as (
  select c.*, coalesce(nt.night_share,0) as night_share,
    case when c.population >= 2000 then round(c.total * 1000.0 / c.population) end as per_1k,
    percent_rank() over (order by c.total) as p_total,
    percent_rank() over (order by c.noise) as p_noise,
    percent_rank() over (order by c.rats) as p_rats,
    percent_rank() over (order by c.heat) as p_heat,
    percent_rank() over (order by c.parking) as p_parking,
    percent_rank() over (order by coalesce(nt.night_share,0)) as p_night,
    rank() over (order by c.total desc) as r_total,
    rank() over (order by c.noise desc) as r_noise,
    rank() over (order by c.rats desc) as r_rats,
    rank() over (order by c.heat desc) as r_heat,
    rank() over (order by c.parking desc) as r_parking,
    count(*) over () as n_zips
  from cat c left join night nt using (zip)
),
me as (select * from ranked where zip = p_zip),
city as (select complaint_type, sum(n)::numeric as n from public.zip_complaints group by complaint_type),
city_total as (select sum(n) as t from city),
city_night as (select (sum(n) filter (where hour >= 22 or hour < 4))::numeric / nullif(sum(n),0) as s from public.zip_hours),
zc as (select complaint_type, n from public.zip_complaints where zip = p_zip),
sig as (
  select zc.complaint_type, zc.n, round((zc.n / me.total::numeric) / (city.n / city_total.t), 1) as lq
  from zc join city using (complaint_type) cross join me cross join city_total
  where zc.n >= 25
  order by 3 desc limit 3
),
arch as (
  select case
    when (me.p_total + me.p_noise + me.p_rats + me.p_night) / 4 < 0.25 then 'Suspiciously Peaceful'
    else (select v.label from (values ('The Party Block', me.p_noise), ('Rat Kingdom', me.p_rats), ('The Icebox', me.p_heat), ('Parking Wars', me.p_parking), ('The Night Shift', me.p_night)) v(label, p) order by v.p desc limit 1)
  end as archetype
  from me
)
select jsonb_build_object(
  'zip', z.zip, 'borough', z.borough, 'neighborhood', z.neighborhood, 'population', z.population,
  'total', me.total, 'per_1k', me.per_1k, 'n_zips', me.n_zips,
  'rank', jsonb_build_object('total', me.r_total, 'noise', me.r_noise, 'rats', me.r_rats, 'heat', me.r_heat, 'parking', me.r_parking),
  'pct', jsonb_build_object('total', round(me.p_total*100), 'noise', round(me.p_noise*100), 'rats', round(me.p_rats*100), 'heat', round(me.p_heat*100), 'parking', round(me.p_parking*100), 'night', round(me.p_night*100)),
  'counts', jsonb_build_object('noise', me.noise, 'rats', me.rats, 'heat', me.heat, 'parking', me.parking),
  'night_share', round(me.night_share*100, 1), 'city_night_share', round((select s from city_night)*100, 1),
  'top', (select coalesce(jsonb_agg(jsonb_build_object('type', t.complaint_type, 'n', t.n) order by t.n desc), '[]') from (select * from zc order by n desc limit 5) t),
  'signature', (select coalesce(jsonb_agg(jsonb_build_object('type', s.complaint_type, 'n', s.n, 'lq', s.lq) order by s.lq desc), '[]') from sig s),
  'hours', (select jsonb_agg(coalesce(h.n,0) order by g.i) from generate_series(0,23) g(i) left join public.zip_hours h on h.zip = p_zip and h.hour = g.i),
  'dows', (select jsonb_agg(coalesce(d.n,0) order by g.i) from generate_series(0,6) g(i) left join public.zip_dows d on d.zip = p_zip and d.dow = g.i),
  'months', (select jsonb_agg(coalesce(m.n,0) order by g.i) from generate_series(1,12) g(i) left join public.zip_months m on m.zip = p_zip and m.month = g.i),
  'chaos', round(100 * (me.p_total + me.p_noise + me.p_rats + me.p_night) / 4),
  'archetype', (select archetype from arch)
)
from me join public.zips z using (zip);
$$;

create or replace function public.record_lookup(p_zip text)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare r jsonb;
begin
  r := public.get_recap(p_zip);
  if r is null then return null; end if;
  if not exists (select 1 from public.lookups where zip = p_zip and created_at > now() - interval '20 seconds') then
    insert into public.lookups (zip, chaos, archetype) values (p_zip, (r->>'chaos')::int, r->>'archetype');
  end if;
  return r;
end $$;

revoke all on function public.record_lookup(text) from public;
grant execute on function public.record_lookup(text) to anon, authenticated;
grant execute on function public.get_recap(text) to anon, authenticated;

create view public.room_board with (security_invoker = true) as
  select l.zip, z.neighborhood, z.borough, max(l.chaos) as chaos, max(l.archetype) as archetype, count(*) as checks, max(l.created_at) as last_checked
  from public.lookups l join public.zips z using (zip)
  where l.created_at > now() - interval '12 hours'
  group by l.zip, z.neighborhood, z.borough;

alter publication supabase_realtime add table public.lookups;

-- ingest key for the ingest-311 Edge Function (readable only by the service role)
insert into public.app_secrets (key, value) values ('ingest_key', encode(gen_random_bytes(18), 'hex'));
