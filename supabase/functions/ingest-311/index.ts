// Pulls 2026 NYC 311 aggregates for a batch of zips from NYC Open Data and caches them in Postgres.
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

async function ingestZip(zip: string, population: number | null) {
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
  const z = await supabase.from("zips").upsert({ zip, borough, population, total, fetched_at: new Date().toISOString() });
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

Deno.serve(async (req) => {
  const { data: secret } = await supabase.from("app_secrets").select("value").eq("key", "ingest_key").single();
  if (!secret || req.headers.get("x-ingest-key") !== secret.value) {
    return new Response(JSON.stringify({ error: "unauthorized" }), { status: 401 });
  }
  const body = await req.json();
  const items: { zip: string; pop?: number }[] = (body.zips ?? []).slice(0, 40);
  const results: any[] = [];
  const queue = items.filter((i) => /^1\d{4}$/.test(i.zip));
  const workers = Array.from({ length: 6 }, async () => {
    while (queue.length) {
      const it = queue.shift()!;
      try { results.push(await ingestZip(it.zip, it.pop ?? null)); }
      catch (e) { results.push({ zip: it.zip, error: String(e) }); }
    }
  });
  await Promise.all(workers);
  return new Response(JSON.stringify({ count: results.length, results }), { headers: { "Content-Type": "application/json" } });
});
