-- SPARS 0006: logic — holds, tap-to-park, sessions, duration
-- The app calls the "my_*" / create_hold functions via supabase.rpc('name', {...}).

-- ---------------------------------------------------------------------------
-- Duration: filled automatically whenever exit_time is set
-- ---------------------------------------------------------------------------
create or replace function public.set_session_duration()
returns trigger language plpgsql as $$
begin
    if new.exit_time is not null then
        new.duration_min := floor(extract(epoch from (new.exit_time - new.entry_time)) / 60)::int;
    else
        new.duration_min := null;
    end if;
    return new;
end;
$$;

create trigger parking_sessions_duration
    before insert or update of entry_time, exit_time on public.parking_sessions
    for each row execute function public.set_session_duration();

-- ---------------------------------------------------------------------------
-- Holds (section 5.7)
-- ---------------------------------------------------------------------------

-- Mark holds past their expiry as expired. Runs every minute (pg_cron, below).
-- The live views already ignore expired holds, so this is bookkeeping only.
create or replace function public.expire_holds()
returns int language plpgsql security definer set search_path = public as $$
declare n int;
begin
    update public.slot_holds set status = 'expired'
    where status = 'held' and expires_at <= now();
    get diagnostics n = row_count;
    return n;
end;
$$;

-- App: user selects a slot -> hold it for hold_minutes
create or replace function public.create_hold(p_slot_id text)
returns public.slot_holds
language plpgsql security definer set search_path = public as $$
declare
    v_profile public.profiles;
    v_slot    public.slots;
    v_lot     public.lots;
    v_state   text;
    v_hold    public.slot_holds;
begin
    select * into v_profile from public.profiles where id = auth.uid();
    if not found then raise exception 'Not logged in'; end if;

    select * into v_slot from public.slots where slot_id = p_slot_id;
    if not found then raise exception 'Unknown slot %', p_slot_id; end if;

    select * into v_lot from public.lots where lot_id = v_slot.lot_id;
    if not (v_profile.user_type = any (v_lot.allowed_user_types)) then
        raise exception 'Lot % is not open to %', v_lot.lot_id, v_profile.user_type;
    end if;
    if v_slot.is_reserved and v_slot.reserved_for_user_type is distinct from v_profile.user_type then
        raise exception 'Slot % is reserved', v_slot.slot_code;
    end if;

    perform public.expire_holds();

    select state into v_state from public.slot_live_status where slot_id = p_slot_id;
    if v_state <> 'free' then
        raise exception 'Slot % is not free (%)', v_slot.slot_code, v_state;
    end if;

    -- one active hold per user: picking a new slot cancels the old hold
    update public.slot_holds set status = 'cancelled'
    where user_ref = v_profile.user_ref and status = 'held';

    -- TODO: cooldown rules from app_config once the team confirms them

    insert into public.slot_holds (lot_id, slot_id, user_ref, expires_at)
    values (v_slot.lot_id, v_slot.slot_id, v_profile.user_ref,
            now() + make_interval(mins => public.config('hold_minutes', '5')::int))
    returning * into v_hold;
    return v_hold;
end;
$$;

create or replace function public.cancel_my_hold()
returns void language sql security definer set search_path = public as $$
    update public.slot_holds set status = 'cancelled'
    where user_ref = public.current_user_ref() and status = 'held';
$$;

-- Sensor says a slot is occupied -> complete any active hold on it.
-- (The sensor can't tell which car parked; Contract section 6.)
create or replace function public.complete_holds_on_occupied()
returns trigger language plpgsql security definer set search_path = public as $$
begin
    if new.occupied then
        update public.slot_holds
        set status = 'completed', completed_at = new.event_time
        where slot_id = new.slot_id and status = 'held' and expires_at > new.event_time;
    end if;
    return new;
end;
$$;

create trigger occupancy_events_complete_holds
    after insert on public.occupancy_events
    for each row execute function public.complete_holds_on_occupied();

-- ---------------------------------------------------------------------------
-- Parking sessions from gate scans (section 5.6)
-- ---------------------------------------------------------------------------
create or replace function public.sessions_from_gate_events()
returns trigger language plpgsql security definer set search_path = public as $$
begin
    if new.gate = 'entry' then
        insert into public.parking_sessions (lot_id, user_ref, user_type, vehicle_type, entry_time)
        values (new.lot_id, new.user_ref, new.user_type, new.vehicle_type, new.event_time)
        on conflict (user_ref) where exit_time is null do nothing;  -- already inside
    else
        update public.parking_sessions set exit_time = new.event_time
        where user_ref = new.user_ref and exit_time is null;
    end if;
    return new;
end;
$$;

create trigger gate_events_build_sessions
    after insert on public.gate_events
    for each row execute function public.sessions_from_gate_events();

-- ---------------------------------------------------------------------------
-- Tap-to-park: the user taps the slot they parked in.
-- Uses the open session from the gate scan if there is one; otherwise starts
-- a session now (so this works before the gate scanners exist).
-- ---------------------------------------------------------------------------
create or replace function public.mark_my_parked_slot(p_slot_id text)
returns public.parking_sessions
language plpgsql security definer set search_path = public as $$
declare
    v_profile public.profiles;
    v_slot    public.slots;
    v_session public.parking_sessions;
begin
    select * into v_profile from public.profiles where id = auth.uid();
    if not found then raise exception 'Not logged in'; end if;

    select * into v_slot from public.slots where slot_id = p_slot_id;
    if not found then raise exception 'Unknown slot %', p_slot_id; end if;

    select * into v_session from public.parking_sessions
    where user_ref = v_profile.user_ref and exit_time is null;

    if found then
        if v_session.lot_id <> v_slot.lot_id then
            raise exception 'You entered % but slot % is in %',
                v_session.lot_id, v_slot.slot_code, v_slot.lot_id;
        end if;
        update public.parking_sessions set slot_id = v_slot.slot_id
        where session_id = v_session.session_id
        returning * into v_session;
    else
        insert into public.parking_sessions (lot_id, user_ref, user_type, vehicle_type, slot_id)
        values (v_slot.lot_id, v_profile.user_ref, v_profile.user_type,
                v_profile.vehicle_type, v_slot.slot_id)
        returning * into v_session;
    end if;

    -- the user's own hold on this slot is now fulfilled
    update public.slot_holds set status = 'completed', completed_at = now()
    where user_ref = v_profile.user_ref and slot_id = v_slot.slot_id and status = 'held';

    return v_session;
end;
$$;

-- "I've left" button, for testing before gate scanners exist
create or replace function public.end_my_session()
returns public.parking_sessions
language plpgsql security definer set search_path = public as $$
declare v_session public.parking_sessions;
begin
    update public.parking_sessions set exit_time = now()
    where user_ref = public.current_user_ref() and exit_time is null
    returning * into v_session;
    if not found then raise exception 'No open parking session'; end if;
    return v_session;
end;
$$;

-- "Where did I park?" screen: current session with slot, lot and elapsed time
create or replace function public.my_current_parking()
returns table (
    session_id  uuid,
    lot_id      text,
    lot_name    text,
    slot_id     text,
    slot_code   text,
    entry_time  timestamptz,
    minutes_parked int,
    paid        boolean
)
language sql stable security definer set search_path = public as $$
    select ps.session_id, ps.lot_id, lo.name, ps.slot_id, s.slot_code, ps.entry_time,
           floor(extract(epoch from (now() - ps.entry_time)) / 60)::int,
           ps.paid
    from public.parking_sessions ps
    join public.lots lo on lo.lot_id = ps.lot_id
    left join public.slots s on s.slot_id = ps.slot_id
    where ps.user_ref = public.current_user_ref() and ps.exit_time is null;
$$;

-- History screen: past sessions, newest first
create or replace function public.my_parking_history(p_limit int default 20)
returns table (
    session_id uuid, lot_name text, slot_code text,
    entry_time timestamptz, exit_time timestamptz, duration_min int, paid boolean
)
language sql stable security definer set search_path = public as $$
    select ps.session_id, lo.name, s.slot_code, ps.entry_time, ps.exit_time,
           ps.duration_min, ps.paid
    from public.parking_sessions ps
    join public.lots lo on lo.lot_id = ps.lot_id
    left join public.slots s on s.slot_id = ps.slot_id
    where ps.user_ref = public.current_user_ref() and ps.exit_time is not null
    order by ps.entry_time desc
    limit p_limit;
$$;

-- ---------------------------------------------------------------------------
-- Run expire_holds every minute on Supabase (pg_cron). Skipped where pg_cron
-- isn't installed (e.g. a plain local Postgres).
-- ---------------------------------------------------------------------------
do $$
begin
    if exists (select 1 from pg_available_extensions where name = 'pg_cron') then
        create extension if not exists pg_cron;
        perform cron.schedule('spars-expire-holds', '* * * * *', 'select public.expire_holds()');
    end if;
end;
$$;
