# Market events (Salt City Market bar)

Booking request -> quote -> online accept -> Square invoice (Market location) -> event checklist, mirroring the Mobile Bar system in separate `mk_*` tables.

Already applied to the Inventory Tracker Supabase project (Dec 2026):
- `market-events-tables.sql`, `market-events-seed.sql`, `market-events-functions.sql` (plus a later fix: `mk_parse_tf()` so "7pm–midnight" / "noon" are understood, and buyout quotes flag other requests on the same night).
- Edge function `mk-accept` (source in `supabase-functions/mk-accept`), cron job `market-events-square-sync` (hourly, :47).

Still to do by hand:
1. Run `market-events-cleanup-test-data.sql` once.
2. Jacob installs `market-gmail-bridge.gs` in his Google account (setup steps at the top of the file).

Pages: market-events-booking (public form), market-events-desk (Market managers + COO/CEO/CBO), market-events-quote (client proposal + Accept), market-events-event (event lead sheet), market-events-feedback (survey).
