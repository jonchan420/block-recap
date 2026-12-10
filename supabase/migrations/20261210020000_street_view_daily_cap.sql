-- Server-side spend guard: the street-view Edge Function must claim a slot before calling Google.
create table public.street_view_usage (day date primary key, n int not null default 0);
alter table public.street_view_usage enable row level security; -- no policies: service role only

create or replace function public.claim_street_view(p_limit int default 250)
returns boolean
language plpgsql
set search_path = ''
as $$
declare used int;
begin
  insert into public.street_view_usage as u (day, n) values ((now() at time zone 'America/Los_Angeles')::date, 1)
  on conflict (day) do update set n = u.n + 1 where u.n < p_limit
  returning n into used;
  return used is not null;
end $$;

revoke all on function public.claim_street_view(int) from public, anon, authenticated;
