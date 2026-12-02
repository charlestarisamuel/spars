-- SPARS 0008: fixes from the Supabase security advisor
-- 1) bump_live_tick is a trigger helper; app users must not call it directly.
--    (Supabase grants EXECUTE on new functions to anon/authenticated by default.)
revoke execute on function public.bump_live_tick() from public, anon, authenticated;

-- 2) Pin search_path on the two functions that didn't set it
alter function public.set_session_duration() set search_path = public;
alter function public.config(text, text) set search_path = public;

-- Known advisor notices we keep on purpose:
-- - lot_live_status / slot_live_status run as their owner ("security definer view"):
--   this is how the app sees slot states and counts without reading raw sensor rows.
-- - Raw/AI tables have RLS on with no policy: no app access, by design (Data Contract).
-- - create_hold, mark_my_parked_slot, my_* etc. are meant to be called by signed-in users.
