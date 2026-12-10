import json, sys, urllib.request, concurrent.futures as cf
KEY = sys.argv[1]  # ingest key from public.app_secrets (never commit it)
d = json.load(open(sys.argv[0].rsplit('/',1)[0] + '/modzcta.json'))
items = [{"zip": r["modzcta"], "pop": int(float(r["pop_est"])) if r.get("pop_est") else None} for r in d if r["modzcta"].startswith("1")]
only = sys.argv[2:]  # optional subset
if only: items = [i for i in items if i["zip"] in only]
batches = [items[i:i+15] for i in range(0, len(items), 15)]
def run(b):
    req = urllib.request.Request("https://rwkailcftfkyawgdmbtg.supabase.co/functions/v1/ingest-311", data=json.dumps({"zips": b}).encode(), headers={"Content-Type": "application/json", "x-ingest-key": KEY}, method="POST")
    with urllib.request.urlopen(req, timeout=150) as r: return json.load(r)
with cf.ThreadPoolExecutor(4) as ex:
    for res in ex.map(run, batches):
        errs = [x for x in res["results"] if "error" in x]
        print(res["count"], "ok", res["count"]-len(errs), "errors", [ (e["zip"], e["error"][:120]) for e in errs][:3], flush=True)
print("zips total", len(items))
