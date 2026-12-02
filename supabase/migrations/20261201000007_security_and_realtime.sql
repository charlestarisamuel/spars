-- SPARS 0007: who can read what (Row Level Security) + realtime
--
-- Rule from the Data Contract: the app reads output + reference tables only;
-- raw and working tables are not visible to it. Sensors, the gate scanner, our
-- backend and the AI worker connect with the service_role key, which bypasses RLS.

-- Turn RLS on for every table (no policy = no access for app users)
alter table public.lots                  enable row level security;
alter table public.slots                 enable row level security;
alter table public.lot_facility_distance enable row level security;
alter table public.profiles              enable row level security;
alter table public.app_config            enable row level security;
alter table public.occupancy_events      enable row level security;
alter table public.gate_events           enable row level security;
alter table public.parking_sessions      enable row level security;
alter table public.slot_holds            enable row level security;
alter table public.model_runs            enable row level security;
alter table public.forecasts             enable row level security;
alter table public.slot_recommendations  enable row level security;
alter table public.peak_windows          enable row level security;
alter table public.occupancy_profile     enable row level security;
alter table public.forecast_history      enable row level security;
alter table public.forecast_accuracy     enable row level security;
alter table public.lot_snapshots         enable row level security;
alter table public.weather_snapshots     enable row level security;

-- App can read reference + output tables
create policy "app reads lots"           on public.lots                  for select to anon, authenticated using (true);
create policy "app reads slots"          on public.slots                 for select to anon, authenticated using (true);
create policy "app reads distances"      on public.lot_facility_distance for select to anon, authenticated using (true);
create policy "app reads config"         on public.app_config            for select to authenticated using (true);
create policy "app reads model_runs"     on public.model_runs            for select to authenticated using (true);
create policy "app reads forecasts"      on public.forecasts             for select to authenticated using (true);
create policy "app reads recommendations" on public.slot_recommendations for select to authenticated using (true);
create policy "app reads peak_windows"   on public.peak_windows          for select to authenticated using (true);
create policy "app reads occupancy_profile" on public.occupancy_profile  for select to authenticated using (true);
-- forecast_history / forecast_accuracy: manager dashboard only -> add a manager
-- role policy later. lot_snapshots / weather_snapshots: AI only.

-- Users see and edit only their own profile (but cannot change their user_type)
create policy "own profile read"   on public.profiles for select to authenticated using (id = auth.uid());
create policy "own profile update" on public.profiles for update to authenticated
    using (id = auth.uid()) with check (id = auth.uid());
revoke update on public.profiles from authenticated;
grant  update (display_name, vehicle_type) on public.profiles to authenticated;

-- Users may read their own holds (for the "held until" countdown)
create policy "own holds read" on public.slot_holds for select to authenticated
    using (user_ref = public.current_user_ref());
-- Sessions are read through my_current_parking() / my_parking_history()

-- Live views read raw tables as their owner, so the app sees counts, not raw events
grant select on public.lot_live_status, public.slot_live_status to anon, authenticated;

-- Functions: only the app-facing ones are callable by users
revoke execute on all functions in schema public from public, anon, authenticated;
grant execute on function
    public.create_hold(text),
    public.cancel_my_hold(),
    public.mark_my_parked_slot(text),
    public.end_my_session(),
    public.my_current_parking(),
    public.my_parking_history(int),
    public.current_user_ref(),
    public.config(text, text)
to authenticated;

-- ---------------------------------------------------------------------------
-- Realtime. Views can't be subscribed to, and the app can't read raw events,
-- so a tiny "tick" table changes whenever a lot's live status changes.
-- The app subscribes to live_ticks and re-reads lot_live_status / slot_live_status.
-- ---------------------------------------------------------------------------
create table public.live_ticks (
    lot_id     text primary key references public.lots(lot_id) on update cascade on delete cascade,
    changed_at timestamptz not null default now()
);
alter table public.live_ticks enable row level security;
create policy "app reads ticks" on public.live_ticks for select to anon, authenticated using (true);

create or replace function public.bump_live_tick()
returns trigger language plpgsql security definer set search_path = public as $$
begin
    insert into public.live_ticks (lot_id, changed_at)
    values (coalesce(new.lot_id, old.lot_id), now())
    on conflict (lot_id) do update set changed_at = excluded.changed_at;
    return null;
end;
$$;

create trigger occupancy_events_tick after insert on public.occupancy_events
    for each row execute function public.bump_live_tick();
create trigger slot_holds_tick after insert or update on public.slot_holds
    for each row execute function public.bump_live_tick();

do $$
begin
    if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
        alter publication supabase_realtime add table
            public.live_ticks, public.model_runs, public.forecasts,
            public.slot_recommendations, public.slot_holds;
    end if;
end;
$$;
