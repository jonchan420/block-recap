// Pulls 2026 NYC 311 aggregates for a batch of zips from NYC Open Data and caches them in Postgres.
// mode "full" (default): complaint types, hours, weekdays, months, borough.
// mode "streets": zip centroid + most complained-about street overall, for noise, and for rats.
// Auth: requires the x-ingest-key header to match public.app_secrets('ingest_key') (service-role only table).
import { createClient } from "npm:@supabase/supabase-js@2";

const SODA = "https://data.cityofnewyork.us/resource/erm2-nwe9.json";
const SINCE = "2026-01-01T00:00:00";
const supabase = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);

async function soda(params: Record<string, string>) {
  const u = new URL(SODA);
  for (const [k, v] of Object.entries(params)) u.searchParams.set(k, v);
  for (let attempt = 0; attempt < 3; attempt++) {
    const r = await fetch(u);
    if (r.ok) return await r.json();
    await new Promise((res) => setTimeout(res, 800 * (attempt + 1)));
  }
  throw new Error(`SODA failed: ${u}`);
}

type Item = { zip: string; pop?: number; lat?: number; lon?: number };

async function ingestZip(it: Item) {
  const { zip } = it;
  const where = `incident_zip='${zip}' AND created_date >= '${SINCE}'`;
  const [types, hours, dows, months, boro] = await Promise.all([
    soda({ $select: "complaint_type, count(*) as n", $where: where, $group: "complaint_type", $limit: "1000" }),
    soda({ $select: "date_extract_hh(created_date) as k, count(*) as n", $where: where, $group: "date_extract_hh(created_date)", $limit: "50" }),
    soda({ $select: "date_extract_dow(created_date) as k, count(*) as n", $where: where, $group: "date_extract_dow(created_date)", $limit: "50" }),
    soda({ $select: "date_extract_m(created_date) as k, count(*) as n", $where: where, $group: "date_extract_m(created_date)", $limit: "50" }),
    soda({ $select: "borough, count(*) as n", $where: where, $group: "borough", $order: "n desc", $limit: "1" }),
  ]);
  const total = types.reduce((s: number, t: any) => s + Number(t.n), 0);
  const borough = boro[0]?.borough ?? null;
  const z = await supabase.from("zips").upsert({ zip, borough, population: it.pop ?? null, total, fetched_at: new Date().toISOString() });
  if (z.error) throw z.error;
  const rows = (arr: any[], key: string) => arr.filter((r) => r.k != null).map((r) => ({ zip, [key]: Number(r.k), n: Number(r.n) }));
  const ops = await Promise.all([
    supabase.from("zip_complaints").upsert(types.filter((t: any) => t.complaint_type).map((t: any) => ({ zip, complaint_type: t.complaint_type, n: Number(t.n) }))),
    supabase.from("zip_hours").upsert(rows(hours, "hour")),
    supabase.from("zip_dows").upsert(rows(dows, "dow")),
    supabase.from("zip_months").upsert(rows(months, "month")),
  ]);
  for (const o of ops) if (o.error) throw o.error;
  return { zip, total, borough };
}

async function ingestStreets(it: Item) {
  const { zip } = it;
  const base = `incident_zip='${zip}' AND created_date >= '${SINCE}' AND street_name IS NOT NULL`;
  const top = (extra: string) => soda({ $select: "street_name, count(*) as n", $where: base + extra, $group: "street_name", $order: "n desc", $limit: "1" });
  const [all, noise, rats] = await Promise.all([top(""), top(" AND complaint_type like 'Noise%'"), top(" AND complaint_type = 'Rodent'")]);
  if (it.lat != null && it.lon != null) {
    const u = await supabase.from("zips").update({ lat: it.lat, lon: it.lon }).eq("zip", zip);
    if (u.error) throw u.error;
  }
  const streets = ([["all", all], ["noise", noise], ["rats", rats]] as [string, any[]][])
    .filter(([, r]) => r[0]?.street_name)
    .map(([kind, r]) => ({ zip, kind, street: r[0].street_name, n: Number(r[0].n) }));
  if (streets.length) {
    const s = await supabase.from("zip_streets").upsert(streets);
    if (s.error) throw s.error;
  }
  return { zip, streets: streets.length };
}

Deno.serve(async (req) => {
  const { data: secret } = await supabase.from("app_secrets").select("value").eq("key", "ingest_key").single();
  if (!secret || req.headers.get("x-ingest-key") !== secret.value) {
    return new Response(JSON.stringify({ error: "unauthorized" }), { status: 401 });
  }
  const body = await req.json();
  const job = body.mode === "streets" ? ingestStreets : ingestZip;
  const queue: Item[] = (body.zips ?? []).slice(0, 40).filter((i: Item) => /^1\d{4}$/.test(i.zip));
  const results: any[] = [];
  const workers = Array.from({ length: 6 }, async () => {
    while (queue.length) {
      const it = queue.shift()!;
      try { results.push(await job(it)); }
      catch (e) { results.push({ zip: it.zip, error: String(e) }); }
    }
  });
  await Promise.all(workers);
  return new Response(JSON.stringify({ count: results.length, results }), { headers: { "Content-Type": "application/json" } });
});
