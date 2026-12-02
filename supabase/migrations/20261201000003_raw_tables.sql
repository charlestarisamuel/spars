-- SPARS 0003: raw tables written by sensors, gates and the app
-- Source: SPARS Data Contract, sections 5.4 to 5.7

-- 5.4 One row each time a slot sensor reports a change
create table public.occupancy_events (
    event_id       uuid primary key default gen_random_uuid(),
    lot_id         text not null references public.lots(lot_id) on update cascade,
    slot_id        text not null references public.slots(slot_id) on update cascade,
    occupied       boolean not null,
    sensor_reading real,
    sensor_type    text check (sensor_type in ('ultrasonic','ir','pressure')),
    event_time     timestamptz not null default now()
);
-- Fast "latest reading per slot" for the live views
create index occupancy_events_slot_time_idx on public.occupancy_events (slot_id, event_time desc);
create index occupancy_events_lot_time_idx  on public.occupancy_events (lot_id, event_time desc);

-- 5.5 One row per entry or exit scan
create table public.gate_events (
    event_id     uuid primary key default gen_random_uuid(),
    lot_id       text not null references public.lots(lot_id) on update cascade,
    gate         text not null check (gate in ('entry','exit')),
    user_ref     text not null,
    user_type    text check (user_type in ('student','staff','visitor')),
    vehicle_type text check (vehicle_type in ('car','motorcycle','ev')),
    event_time   timestamptz not null default now()
);
create index gate_events_lot_time_idx on public.gate_events (lot_id, event_time desc);

-- 5.6 One row per visit. Built from gate events, or started by the app when
-- the user taps the slot they parked in (see 0005 functions).
create table public.parking_sessions (
    session_id   uuid primary key default gen_random_uuid(),
    lot_id       text not null references public.lots(lot_id) on update cascade,
    user_ref     text not null,
    user_type    text check (user_type in ('student','staff','visitor')),
    vehicle_type text check (vehicle_type in ('car','motorcycle','ev')),
    entry_time   timestamptz not null default now(),
    exit_time    timestamptz,                         -- null while the car is inside
    duration_min int,                                 -- null while inside
    slot_id      text references public.slots(slot_id) on update cascade, -- tapped by the user
    paid         boolean not null default false,
    constraint sessions_exit_after_entry check (exit_time is null or exit_time >= entry_time)
);
-- A user can only have one open session at a time
create unique index parking_sessions_one_open_per_user
    on public.parking_sessions (user_ref) where exit_time is null;
create index parking_sessions_lot_entry_idx on public.parking_sessions (lot_id, entry_time desc);

-- 5.7 One row per slot selection (5-minute hold)
create table public.slot_holds (
    hold_id      uuid primary key default gen_random_uuid(),
    lot_id       text not null references public.lots(lot_id) on update cascade,
    slot_id      text not null references public.slots(slot_id) on update cascade,
    user_ref     text not null,
    held_at      timestamptz not null default now(),
    expires_at   timestamptz not null,
    status       text not null default 'held'
                 check (status in ('held','completed','expired','cancelled')),
    completed_at timestamptz
);
-- At most one active hold per slot, and per user
create unique index slot_holds_one_active_per_slot on public.slot_holds (slot_id)  where status = 'held';
create unique index slot_holds_one_active_per_user on public.slot_holds (user_ref) where status = 'held';
