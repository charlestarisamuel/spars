-- SPARS 0001: reference tables (seeded once by the SE team)
-- Source: SPARS Data Contract, section 5.1 to 5.3
--
-- Allowed values are CHECK constraints on text columns rather than Postgres enums,
-- so a value can be added later with a small migration (drop + re-add the constraint).

create table public.lots (
    lot_id             text primary key,                 -- e.g. LOT_A
    name               text not null,                    -- shown in the app
    section            text,                             -- location on campus
    total_spots        int  not null check (total_spots >= 0),
    reserved_spots     int  not null default 0 check (reserved_spots >= 0),
    has_ev_charging    boolean not null default false,
    entrance_lat       double precision,
    entrance_lng       double precision,
    is_open            boolean not null default true,
    open_time          time,                              -- local HH:MM
    close_time         time,                              -- local HH:MM
    allowed_user_types text[] not null default array['student','staff','visitor'],
    constraint lots_reserved_le_total check (reserved_spots <= total_spots),
    constraint lots_user_types_valid check (allowed_user_types <@ array['student','staff','visitor'])
);

create table public.slots (
    slot_id                text primary key,             -- lot_id || '-' || slot_code, e.g. LOT_A-A12
    lot_id                 text not null references public.lots(lot_id) on update cascade,
    slot_code              text not null,                -- painted on the ground, e.g. A12
    is_reserved            boolean not null default false,
    reserved_for_user_type text check (reserved_for_user_type in ('student','staff','visitor')),
    dist_to_entrance_m     int,
    dist_to_exit_m         int,
    sensor_id              text unique,                  -- sensor mounted at the slot
    constraint slots_id_format check (slot_id = lot_id || '-' || slot_code),
    constraint slots_code_unique_per_lot unique (lot_id, slot_code),
    constraint slots_reserved_type check (is_reserved or reserved_for_user_type is null)
);
create index slots_lot_idx on public.slots (lot_id);

create table public.lot_facility_distance (
    lot_id        text not null references public.lots(lot_id) on update cascade,
    facility_id   text not null,
    facility_name text not null,
    distance_m    int,
    walk_time_min int,
    primary key (lot_id, facility_id)
);
