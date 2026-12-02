-- SPARS 0004: live status views (sections 3.1 and 3.2)
-- Plain SQL, no model. They are always current because they read the raw tables directly.
--
-- NOTE: the Data Contract includes occupied_spots and occupancy_rate in lot_live_status;
-- the CSV Guide drops them from what the app sees. We keep them here (extra columns
-- don't hurt) until the teams confirm which version is final.

create or replace view public.slot_live_status as
with latest as (
    select distinct on (slot_id) slot_id, occupied, event_time
    from public.occupancy_events
    order by slot_id, event_time desc
),
active_hold as (
    select slot_id, expires_at, held_at
    from public.slot_holds
    where status = 'held' and expires_at > now()
)
select
    s.slot_id,
    s.lot_id,
    s.slot_code,
    case
        when coalesce(l.occupied, false) then 'occupied'
        when h.slot_id is not null       then 'held'
        else 'free'
    end                                       as state,
    case when not coalesce(l.occupied, false) then h.expires_at end as held_until,
    s.is_reserved,
    greatest(l.event_time, h.held_at)         as updated_at
from public.slots s
left join latest l      on l.slot_id = s.slot_id
left join active_hold h on h.slot_id = s.slot_id;

create or replace view public.lot_live_status as
with counts as (
    select
        lot_id,
        count(*) filter (where not is_reserved)                        as public_spots,
        count(*) filter (where not is_reserved and state = 'occupied') as occupied_spots,
        count(*) filter (where not is_reserved and state = 'held')     as held_spots,
        max(updated_at)                                                as updated_at
    from public.slot_live_status
    group by lot_id
)
select
    lo.lot_id,
    coalesce(c.public_spots, 0)::int                                   as public_spots,
    coalesce(c.occupied_spots, 0)::int                                 as occupied_spots,
    coalesce(c.held_spots, 0)::int                                     as held_spots,
    (coalesce(c.public_spots, 0) - coalesce(c.occupied_spots, 0)
        - coalesce(c.held_spots, 0))::int                              as free_spots,
    round(coalesce(c.occupied_spots, 0)::numeric
          / nullif(c.public_spots, 0), 2)::real                        as occupancy_rate,
    case
        when not lo.is_open then 'closed'
        when lo.open_time is not null and lo.close_time is not null
             and (now() at time zone public.config('campus_timezone', 'Asia/Nicosia'))::time
                 not between lo.open_time and lo.close_time then 'closed'
        when coalesce(c.public_spots, 0) - coalesce(c.occupied_spots, 0)
             - coalesce(c.held_spots, 0) <= 0 then 'full'
        else 'open'
    end                                                                as lot_state,
    coalesce(c.updated_at, now())                                      as updated_at
from public.lots lo
left join counts c on c.lot_id = lo.lot_id;
