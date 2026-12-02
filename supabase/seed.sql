-- SPARS seed data: lots, slots, facility distances, app_config
-- Values follow the samples in the SPARS Data Contract (LOT_A, LOT_B).
-- Replace with the real campus numbers when the IoT team has them.

insert into public.lots
    (lot_id, name, section, total_spots, reserved_spots, has_ev_charging,
     entrance_lat, entrance_lng, is_open, open_time, close_time, allowed_user_types)
values
    ('LOT_A', 'Engineering Lot', 'North Campus',   60, 6, true,  35.2201, 33.3912, true, '06:00', '22:00', array['student','staff','visitor']),
    ('LOT_B', 'Library Lot',     'Central Campus', 45, 5, false, 35.2189, 33.3925, true, '06:00', '22:00', array['student','staff'])
on conflict (lot_id) do nothing;

-- Venue (places -> lots -> slots). Replace with the real lot details from the IoT team.
insert into public.venues (venue_id, name, venue_type, address, lat, lng)
values ('CIU', 'Cyprus International University', 'university', 'Nicosia', 35.2195, 33.3918)
on conflict (venue_id) do nothing;

-- LOT_A is paid (demo of wallet + RFID), LOT_B is free
update public.lots set venue_id = 'CIU', is_paid = true,  free_minutes = 15, price_per_hour = 25, daily_max = 150
where lot_id = 'LOT_A';
update public.lots set venue_id = 'CIU', is_paid = false, free_minutes = 15, price_per_hour = 0
where lot_id = 'LOT_B';

-- Slots A01..A60 and B01..B45. The first N in each lot are reserved for staff.
insert into public.slots
    (slot_id, lot_id, slot_code, is_reserved, reserved_for_user_type,
     dist_to_entrance_m, dist_to_exit_m, sensor_id)
select
    l.lot_id || '-' || l.prefix || lpad(n::text, 2, '0'),
    l.lot_id,
    l.prefix || lpad(n::text, 2, '0'),
    n <= l.reserved,
    case when n <= l.reserved then 'staff' end,
    n,
    abs(43 - n),
    'SNS_' || l.prefix || lpad(n::text, 2, '0')
from (values ('LOT_A', 'A', 60, 6), ('LOT_B', 'B', 45, 5)) as l(lot_id, prefix, total, reserved)
cross join lateral generate_series(1, l.total) as n
on conflict (slot_id) do nothing;

insert into public.lot_facility_distance (lot_id, facility_id, facility_name, distance_m, walk_time_min)
values
    ('LOT_A', 'F_ENG', 'Engineering Faculty', 90,  1),
    ('LOT_A', 'F_LIB', 'Library',             420, 6),
    ('LOT_B', 'F_ENG', 'Engineering Faculty', 380, 5),
    ('LOT_B', 'F_LIB', 'Library',             60,  1)
on conflict do nothing;

insert into public.app_config (key, value, description)
values
    ('hold_minutes',        '5',            'Minutes a selected slot is held before it returns to free'),
    ('campus_timezone',     'Asia/Nicosia', 'Time zone used for lot opening hours'),
    ('stale_after_minutes', '15',           'Show data as stale if model_runs has not turned ok for this long'),
    ('currency',            'TRY',          'Currency shown in the app (money is simulated)'),
    ('max_top_up',          '1000',         'Largest single simulated top-up')
    -- TODO: the three cooldown values, once the AI team confirms them
on conflict (key) do nothing;
