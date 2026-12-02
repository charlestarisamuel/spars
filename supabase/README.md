# SPARS database (software team)

PostgreSQL on Supabase, built from the AI team's *SPARS Data Contract* (5 Nov 2026).
Supabase gives us the database, login, realtime updates and an auto-generated API,
so the app talks to the database directly — no separate backend server needed yet.

## What's here

| File | What it does |
|---|---|
| `supabase/migrations/…01_reference_tables.sql` | `lots`, `slots`, `lot_facility_distance` |
| `…02_users_and_config.sql` | `profiles` (our users, linked to login, holds the pseudonymous `user_ref`), `app_config` |
| `…03_raw_tables.sql` | `occupancy_events`, `gate_events`, `parking_sessions`, `slot_holds` |
| `…04_live_status_views.sql` | `lot_live_status`, `slot_live_status` (always current, no AI) |
| `…05_output_tables.sql` | Empty tables the AI worker writes to: `forecasts`, `slot_recommendations`, `peak_windows`, `model_runs`, … |
| `…06_functions.sql` | The logic: holds, tap-to-park, parking time, history |
| `…07_security_and_realtime.sql` | Who can read what, and realtime |
| `…08_harden_functions.sql` | Security advisor fixes |
| `…09_venues_wallet_rfid.sql` | Places, lot pricing, wallet, RFID cards, gate payment |
| `supabase/seed.sql` | 2 lots, 105 slots, facilities, config (sample values from the Contract) |
| `tools/mock_data.sql` | Fake sensor readings + gate scans so the app has data before the sensors exist. Re-runnable. |

## Set it up (once)

**Option A — Supabase CLI (recommended, keeps everyone in sync)**
```bash
npm i -g supabase          # or: brew install supabase/tap/supabase
supabase login
supabase link --project-ref <your-project-ref>
supabase db push           # runs every migration not yet applied
psql "<connection string>" -f supabase/seed.sql
psql "<connection string>" -f tools/mock_data.sql
```

**Option B — no install:** open the Supabase dashboard → SQL Editor, paste each
migration file in number order and run it, then `seed.sql`, then `tools/mock_data.sql`.

## Changing things as we go

- **Never edit a migration that has already been pushed.** Add a new file instead:
  `supabase migration new add_payments` creates `supabase/migrations/<timestamp>_add_payments.sql`.
  Put only the change in it (e.g. `alter table … add column …`), then `supabase db push`.
- Allowed values (user types, hold statuses, …) are `CHECK` constraints, not enums,
  so adding a value is a two-line migration (drop the constraint, add it back).
- Rules that might change (hold length, cooldowns) live in `app_config` — change the row, no migration.
- Keep this folder in Git so both of us always have the same database.

## How the app uses it

| Screen | Call |
|---|---|
| Campus map | `select * from lots` + `select * from lot_live_status` |
| Lot page slot grid | `select * from slot_live_status where lot_id = …` |
| Pick a slot (5-min hold) | `rpc('create_hold', { p_slot_id: 'LOT_A-A12' })` · `rpc('cancel_my_hold')` |
| "I parked here" (tap) | `rpc('mark_my_parked_slot', { p_slot_id })` — starts a session if the gate didn't |
| Where did I park + time | `rpc('my_current_parking')` → lot, slot, `entry_time`, `minutes_parked` |
| "I've left" (testing) | `rpc('end_my_session')` — duration is calculated automatically |
| History | `rpc('my_parking_history')` (includes `fee_amount`) |
| Places | `select * from venues` → `select * from lots where venue_id = …` |
| Find Parking fallback | `rpc('nearest_free_slots', { p_lot_id })` when `slot_recommendations` is empty or stale |
| Wallet | `rpc('my_wallet')` · `rpc('top_up', { p_amount })` · `rpc('my_wallet_transactions')` |
| SPARS card | `rpc('link_my_card', { p_card_id })` · `rpc('report_my_card_lost')` |
| Gate (bridge only, service_role) | `rpc('gate_scan', { p_card_id, p_lot_id })` → `{decision: 'open' \| 'deny', reason, message, fee, balance, shortfall}` |
| Live updates | subscribe to `live_ticks` (re-read the live views when it changes) and `model_runs` (re-read AI tables when a row turns `ok`) |
| Forecasts / recommendations / peaks | read `forecasts`, `slot_recommendations`, `peak_windows` (empty until the AI worker runs) |

Sign-up: pass `{ user_type: 'student' | 'staff' | 'visitor', display_name }` as user metadata;
a `profiles` row is created automatically.

Sensors, gate scanner and the AI worker connect with the **service_role** key (bypasses
the app's read rules). Never put that key in the app.

## Still open (waiting on other teams)

- Final app-facing columns: the Contract and CSV Guide disagree on `occupancy_rate`,
  `p_free_space`, `avg_occupancy`. They're kept as nullable columns for now.
- The three cooldown values for `app_config`.
- Real lot / slot / sensor IDs from the IoT team (replace `seed.sql`).
- Payments table and a manager role for the dashboard (`forecast_history`, `forecast_accuracy`).
