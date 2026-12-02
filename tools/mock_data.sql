-- SPARS mock data: fake sensor readings and gate scans so the app can be built
-- before the sensors exist. Safe to run again: it clears the old mock data first.
-- Run in the Supabase SQL editor, or: psql "$DATABASE_URL" -f tools/mock_data.sql

begin;

-- Only mock drivers (user_ref starting u_mock) are cleared; real app users keep their sessions and payments
delete from public.slot_holds where user_ref like 'u_mock%';
delete from public.parking_sessions where user_ref like 'u_mock%';
delete from public.gate_events where user_ref like 'u_mock%';
delete from public.occupancy_events;

-- 1) Every slot starts free 3 hours ago
insert into public.occupancy_events (lot_id, slot_id, occupied, sensor_reading, sensor_type, event_time)
select lot_id, slot_id, false, 210 + random() * 20, 'ultrasonic', now() - interval '3 hours'
from public.slots;

-- 2) About 65% of public slots fill up at a random time in the last 3 hours
with parked as (
    select s.slot_id, s.lot_id,
           now() - (random() * interval '170 minutes') as t
    from public.slots s
    where not s.is_reserved and random() < 0.65
)
insert into public.occupancy_events (lot_id, slot_id, occupied, sensor_reading, sensor_type, event_time)
select lot_id, slot_id, true, 20 + random() * 15, 'ultrasonic', t from parked;

-- 3) Matching gate entries a minute before each car parked, with fake users.
--    Each entry creates an open parking_session (trigger) with the slot filled in,
--    as if the driver had tapped their slot.
create temp table parked_mock on commit drop as
select oe.lot_id, oe.slot_id, oe.event_time,
       'u_mock' || lpad(row_number() over ()::text, 3, '0') as user_ref,
       (array['student','student','student','staff','visitor'])[1 + floor(random() * 5)::int] as user_type
from public.occupancy_events oe
where oe.occupied;

insert into public.gate_events (lot_id, gate, user_ref, user_type, vehicle_type, event_time)
select lot_id, 'entry', user_ref, user_type, 'car', event_time - interval '1 minute'
from parked_mock;

update public.parking_sessions ps
set slot_id = p.slot_id
from parked_mock p
where ps.user_ref = p.user_ref and ps.exit_time is null;

-- 4) A few cars left already: exit scan + sensor goes free
with leaving as (
    select ps.session_id, ps.user_ref, ps.lot_id, ps.slot_id,
           least(now(), ps.entry_time + (20 + random() * 60) * interval '1 minute') as t
    from public.parking_sessions ps
    where ps.exit_time is null and random() < 0.15
), ev as (
    insert into public.occupancy_events (lot_id, slot_id, occupied, sensor_reading, sensor_type, event_time)
    select lot_id, slot_id, false, 215, 'ultrasonic', t from leaving
)
insert into public.gate_events (lot_id, gate, user_ref, user_type, vehicle_type, event_time)
select lot_id, 'exit', user_ref, null, 'car', t from leaving;

commit;

-- Quick check
select lot_id, public_spots, occupied_spots, held_spots, free_spots, lot_state
from public.lot_live_status order by lot_id;
