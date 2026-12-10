# Block Recap '26

Your NYC block's 2026, recapped from 3.7 million calls to 311. Type a zip, get a story: top complaints, your block's *signature* complaint, peak hour, busiest month, how you rank against all of NYC, and a Chaos Score.

Built at **Supabase Builder Day NYC** (Dec 10, 2026).

## How it works

It's a data pipeline in a party costume.

1. **Ingest:** `supabase/functions/ingest-311` is a Supabase Edge Function. For each of NYC's 177 zip codes, it pulls 2026 service requests from the [NYC Open Data 311 API](https://data.cityofnewyork.us/Social-Services/311-Service-Requests-from-2010-to-Present/erm2-nwe9) grouped by complaint type, hour, weekday and month, and caches the results in Postgres. It's protected by a key kept in a table only the service role can read.
2. **Model:** `get_recap(zip)` is a single SQL function (`supabase/migrations`) that computes:
   - `percent_rank()` and `rank()` across all zips for total volume, noise, rats, heat and parking
   - **location quotient** (zip share of a complaint type ÷ citywide share) to find each block's *signature* complaint
   - night share (10pm–4am) vs the city
   - calls per 1,000 residents, using DOHMH Modified ZCTA population estimates
   - **Chaos Score** = 100 × the average of the percentiles for total, noise, rats and night share
3. **Twin:** each zip gets a 40-dimension complaint fingerprint (z-scored shares of the 40 most common complaint types) stored with **pgvector**. `get_extras(zip)` finds the nearest fingerprint in a different borough by cosine distance (your twin) and the farthest (your opposite), plus the most complained-about, loudest and rattiest street.
4. **Map and photos:** the twin map is drawn from NYC DOHMH zip boundaries with Leaflet (no tile service). Cover and landmark photos come from Wikipedia articles near the zip's centroid.
5. **Live:** every recap goes through `record_lookup()`, a locked-down `security definer` RPC, which writes to `lookups`. **Supabase Realtime** streams the room leaderboard and a live presence count to every phone.
6. **Security:** row-level security is on for every table. The public can only read open data. All writes go through the RPC or the service role.

Frontend: one static `index.html` with `supabase-js` from a CDN, hosted on GitHub Pages.

Data: NYC Open Data, 311 Service Requests, Jan 1 – Dec 10, 2026. Zip = where the problem happened, not who called. Not affiliated with the City of New York.
