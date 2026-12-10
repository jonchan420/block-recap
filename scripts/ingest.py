# Usage: python3 scripts/ingest.py <ingest_key> [full|streets] [zip ...]
# The ingest key lives in public.app_secrets (service-role only). Never commit it.
import json, os, re, sys, urllib.request, concurrent.futures as cf
HERE = os.path.dirname(os.path.abspath(__file__))
KEY = sys.argv[1]
MODE = sys.argv[2] if len(sys.argv) > 2 else "full"
only = sys.argv[3:]
d = json.load(open(os.path.join(HERE, "modzcta.json")))
cents = json.load(open(os.path.join(HERE, "centroids.json")))
items = [{"zip": r["modzcta"], "pop": int(float(r["pop_est"])) if r.get("pop_est") else None,
          "lat": cents.get(r["modzcta"], [None, None])[0], "lon": cents.get(r["modzcta"], [None, None])[1]}
         for r in d if r["modzcta"].startswith("1")]
if only: items = [i for i in items if i["zip"] in only]
batches = [items[i:i+15] for i in range(0, len(items), 15)]
def run(b):
    req = urllib.request.Request("https://rwkailcftfkyawgdmbtg.supabase.co/functions/v1/ingest-311",
        data=json.dumps({"mode": MODE, "zips": b}).encode(),
        headers={"Content-Type": "application/json", "x-ingest-key": KEY}, method="POST")
    with urllib.request.urlopen(req, timeout=150) as r: return json.load(r)
with cf.ThreadPoolExecutor(4) as ex:
    for res in ex.map(run, batches):
        errs = [x for x in res["results"] if "error" in x]
        print(res["count"], "errors", [(e["zip"], e["error"][:120]) for e in errs][:3], flush=True)
print("zips", len(items))
