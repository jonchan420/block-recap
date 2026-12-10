-- Twins (pgvector), street stats, and zip centroids.
create extension if not exists vector with schema extensions;

alter table public.zips add column if not exists lat double precision, add column if not exists lon double precision;

create table public.zip_vectors (zip text primary key references public.zips(zip) on delete cascade, mix extensions.vector(40) not null);
create table public.zip_streets (zip text not null references public.zips(zip) on delete cascade, kind text not null, street text not null, n int not null, primary key (zip, kind));
alter table public.zip_vectors enable row level security;
alter table public.zip_streets enable row level security;
create policy "open data is public" on public.zip_vectors for select to anon, authenticated using (true);
create policy "open data is public" on public.zip_streets for select to anon, authenticated using (true);

-- Each zip's "complaint fingerprint": standardized (z-scored) share of the 40 most common complaint types.
create or replace function public.build_vectors()
returns void
language sql
set search_path = ''
as $$
  with types as (select complaint_type from public.zip_complaints group by 1 order by sum(n) desc limit 40),
  base as (
    select z.zip, t.complaint_type, coalesce(c.n,0)::float8 / nullif(z.total,0) as share
    from public.zips z cross join types t
    left join public.zip_complaints c on c.zip = z.zip and c.complaint_type = t.complaint_type
    where z.total >= 300
  ),
  stats as (select complaint_type, avg(share) as mu, stddev_pop(share) as sd from base group by 1),
  zs as (select b.zip, b.complaint_type, coalesce((b.share - s.mu) / nullif(s.sd,0), 0) as z from base b join stats s using (complaint_type))
  insert into public.zip_vectors (zip, mix)
  select zip, (array_agg(z::real order by complaint_type))::extensions.vector(40) from zs group by zip
  on conflict (zip) do update set mix = excluded.mix;
$$;
select public.build_vectors();

-- Twin = nearest fingerprint in a different borough (cosine distance via pgvector). Opposite = farthest anywhere.
create or replace function public.get_extras(p_zip text)
returns jsonb
language sql stable
set search_path = ''
as $$
  with me as (select v.zip, v.mix, z.borough from public.zip_vectors v join public.zips z using (zip) where v.zip = p_zip),
  cand as (
    select o.zip, z.borough, z.lat, z.lon, (me.mix operator(extensions.<=>) o.mix) as d, z.borough is distinct from me.borough as other_boro
    from me join public.zip_vectors o on o.zip <> me.zip join public.zips z on z.zip = o.zip
  ),
  twin as (select * from cand where other_boro order by d limit 1),
  opp as (select * from cand order by d desc limit 1)
  select jsonb_build_object(
    'lat', (select lat from public.zips where zip = p_zip),
    'lon', (select lon from public.zips where zip = p_zip),
    'twin', (select jsonb_build_object('zip', t.zip, 'borough', t.borough, 'lat', t.lat, 'lon', t.lon, 'sim', round(((1 - t.d) * 100)::numeric),
                 'top', (select c.complaint_type from public.zip_complaints c where c.zip = t.zip order by c.n desc limit 1)) from twin t),
    'opposite', (select jsonb_build_object('zip', o.zip, 'borough', o.borough, 'sim', round(((1 - o.d) * 100)::numeric)) from opp o),
    'streets', (select jsonb_object_agg(s.kind, jsonb_build_object('street', s.street, 'n', s.n)) from public.zip_streets s where s.zip = p_zip)
  );
$$;
grant execute on function public.get_extras(text) to anon, authenticated;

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
  return r || coalesce(public.get_extras(p_zip), '{}'::jsonb);
end $$;
