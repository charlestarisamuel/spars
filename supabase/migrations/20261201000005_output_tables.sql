-- SPARS 0005: output tables written by the AI worker (sections 3.3 to 3.9)
-- We only create them; the AI team fills them. Columns that the two documents
-- disagree on are nullable so either version can write here.

create table public.model_runs (
    run_id         uuid primary key default gen_random_uuid(),
    job            text not null check (job in ('forecast','peaks','train')),
    trigger        text check (trigger in ('event','schedule','nightly')),
    lot_id         text references public.lots(lot_id) on update cascade, -- null = all lots
    model_version  text,
    started_at     timestamptz not null default now(),
    finished_at    timestamptz,
    status         text not null default 'running' check (status in ('running','ok','failed')),
    data_latest_at timestamptz,
    rows_written   int,
    error          text
);
create index model_runs_lot_started_idx on public.model_runs (lot_id, started_at desc);

create table public.forecasts (
    lot_id          text not null references public.lots(lot_id) on update cascade,
    horizon_min     int  not null check (horizon_min > 0),
    target_time     timestamptz not null,
    free_spots      int,
    occupancy_rate  real,          -- disputed: Contract has it, CSV Guide drops it
    p_free_space    real,          -- disputed: Contract has it, CSV Guide drops it
    free_spots_low  int,
    free_spots_high int,
    model_version   text,
    run_id          uuid references public.model_runs(run_id),
    generated_at    timestamptz not null default now(),
    expires_at      timestamptz,
    primary key (lot_id, horizon_min)
);

create table public.slot_recommendations (
    lot_id       text not null references public.lots(lot_id) on update cascade,
    user_type    text not null check (user_type in ('student','staff','visitor')),
    rank         int  not null check (rank between 1 and 5),
    slot_id      text not null references public.slots(slot_id) on update cascade,
    slot_code    text not null,
    score        real,
    generated_at timestamptz not null default now(),
    expires_at   timestamptz,
    primary key (lot_id, user_type, rank)
);

create table public.peak_windows (
    lot_id           text not null references public.lots(lot_id) on update cascade,
    day_of_week      int  not null check (day_of_week between 0 and 6),   -- 0 = Monday
    weather_scenario text not null check (weather_scenario in ('clear','rain','hot','cold')),
    rank             int  not null check (rank between 1 and 3),
    window_start     time not null,
    window_end       time not null,
    avg_occupancy    real,          -- disputed: Contract has it, CSV Guide drops it
    method           text check (method in ('forecast','historical')),
    generated_at     timestamptz not null default now(),
    primary key (lot_id, day_of_week, weather_scenario, rank)
);

create table public.occupancy_profile (
    lot_id             text not null references public.lots(lot_id) on update cascade,
    day_of_week        int  not null check (day_of_week between 0 and 6),
    weather_scenario   text not null check (weather_scenario in ('clear','rain','hot','cold')),
    hour               int  not null check (hour between 0 and 23),
    expected_occupancy real,
    p10                real,
    p90                real,
    is_peak            boolean,
    method             text check (method in ('forecast','historical')),
    generated_at       timestamptz not null default now(),
    primary key (lot_id, day_of_week, weather_scenario, hour)
);

create table public.forecast_history (
    run_id                   uuid not null references public.model_runs(run_id),
    lot_id                   text not null references public.lots(lot_id) on update cascade,
    horizon_min              int  not null,
    target_time              timestamptz not null,
    model_version            text,
    predicted_free_spots     int,
    predicted_occupancy_rate real,
    predicted_p_free_space   real,
    actual_free_spots        int,
    actual_occupancy_rate    real,
    abs_error_free_spots     int,
    created_at               timestamptz not null default now(),
    primary key (run_id, lot_id, horizon_min)
);

create table public.forecast_accuracy (
    lot_id          text not null references public.lots(lot_id) on update cascade,
    horizon_min     int  not null,
    accuracy_date   date not null,
    model_version   text not null,
    n_predictions   int,
    mae_free_spots  real,
    rmse_free_spots real,
    mape_pct        real,
    updated_at      timestamptz not null default now(),
    primary key (lot_id, horizon_min, accuracy_date, model_version)
);

-- AI working tables (5.8, 5.9). The AI team may prefer to own these; created here
-- so their worker has somewhere to write from day one.
create table public.lot_snapshots (
    lot_id          text not null references public.lots(lot_id) on update cascade,
    snapshot_time   timestamptz not null,
    public_spots    int,
    occupied_spots  int,
    held_spots      int,
    free_spots      int,
    occupancy_rate  real,
    arrivals_5min   int,
    departures_5min int,
    primary key (lot_id, snapshot_time)
);

create table public.weather_snapshots (
    kind             text not null check (kind in ('observed','forecast')),
    valid_for        timestamptz not null,
    temperature_c    real,
    precipitation_mm real,
    humidity_pct     real,
    weather_scenario text check (weather_scenario in ('clear','rain','hot','cold')),
    fetched_at       timestamptz not null default now(),
    primary key (kind, valid_for)
);
-- training_dataset is left to the AI team (it's a file for training, not app data).
