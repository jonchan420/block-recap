// Returns a Google Street View photo of a zip's most complained-about street.
// The Google key stays server-side (Edge Function secret GOOGLE_MAPS_KEY). Callers can only pass a zip;
// the street comes from our own table, so the function can't be used to fetch arbitrary locations.
// Spend guard: every billable image must first claim a slot from claim_street_view() (250/day, Pacific time),
// which sits below Google's own 300/day quota cap and the 10,000/month free tier.
// Public (no JWT) because it's loaded straight into an <img>.
import { createClient } from "npm:@supabase/supabase-js@2";

const supabase = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
const cors = { "Access-Control-Allow-Origin": "*" };
const miss = () => new Response("not available", { status: 404, headers: cors });

Deno.serve(async (req) => {
  const key = Deno.env.get("GOOGLE_MAPS_KEY");
  const zip = new URL(req.url).searchParams.get("zip") ?? "";
  if (!key || !/^1\d{4}$/.test(zip)) return miss();
  const [{ data: z }, { data: s }] = await Promise.all([
    supabase.from("zips").select("borough").eq("zip", zip).maybeSingle(),
    supabase.from("zip_streets").select("street").eq("zip", zip).eq("kind", "all").maybeSingle(),
  ]);
  if (!z || !s) return miss();
  const location = encodeURIComponent(`${s.street}, ${z.borough ?? "New York"}, NY ${zip}`);
  // Metadata lookups are free: only request the (billable) image when imagery exists.
  const meta = await fetch(`https://maps.googleapis.com/maps/api/streetview/metadata?location=${location}&source=outdoor&key=${key}`).then((r) => r.json()).catch(() => null);
  if (meta?.status !== "OK") return miss();
  const { data: allowed, error } = await supabase.rpc("claim_street_view", { p_limit: 250 });
  if (error || allowed !== true) return miss();
  const img = await fetch(`https://maps.googleapis.com/maps/api/streetview?size=640x640&fov=90&pitch=8&source=outdoor&location=${location}&key=${key}`);
  if (!img.ok) return miss();
  return new Response(img.body, {
    headers: { ...cors, "Content-Type": img.headers.get("content-type") ?? "image/jpeg", "Cache-Control": "public, max-age=86400" },
  });
});
