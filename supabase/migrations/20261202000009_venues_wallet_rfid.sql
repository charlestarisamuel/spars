-- SPARS 0009: venues, lot pricing, simulated wallet, RFID cards, gate payment
--
-- Decisions (team discussion, 1-2 Dec 2026):
-- * Places -> lots -> slots. A venue (e.g. a university) has one or more lots.
-- * Paid lots need a SPARS RFID card linked to the driver's wallet. Free lots don't.
-- * Money is simulated: the app tops up the wallet.
-- * One reader per lot that toggles: first scan = entry, next scan = exit.
-- * Fee = time inside the lot. Within free_minutes (default 15) it costs nothing.
-- * Entry needs at least min_entry_balance (default = one hour's fee).
-- * Exit with too little balance: gate stays closed, app says "top up X to exit".
-- * Tapping the slot only records where the car is; it does not affect the fee.

-- ---------------------------------------------------------------------------
-- Venues
-- ---------------------------------------------------------------------------
create table public.venues (
    venue_id   text primary key,                       -- e.g. CIU
    name       text not null,                          -- e.g. Cyprus International University
    venue_type text not null default 'other'
               check (venue_type in ('university','stadium','company','hospital','mall','other')),
    address    text,
    lat        double precision,
    lng        double precision,
    is_active  boolean not null default true
);

alter table public.lots
    add column venue_id          text references public.venues(venue_id) on update cascade,
    add column is_paid           boolean not null default false,
    add column free_minutes      int not null default 15 check (free_minutes >= 0),
    add column price_per_hour    numeric(10,2) not null default 0 check (price_per_hour >= 0),
    add column daily_max         numeric(10,2) check (daily_max >= 0),        -- null = no cap
    add column min_entry_balance numeric(10,2) check (min_entry_balance >= 0); -- null = one hour's fee
create index lots_venue_idx on public.lots (venue_id);

alter table public.parking_sessions
    add column fee_amount numeric(10,2),   -- set at exit for paid lots
    add column card_id    text;            -- card used at the gate, if any

-- ---------------------------------------------------------------------------
-- Wallets (simulated money)
-- ---------------------------------------------------------------------------
create table public.wallets (
    user_ref   text primary key references public.profiles(user_ref) on update cascade on delete cascade,
    balance    numeric(10,2) not null default 0 check (balance >= 0),
    updated_at timestamptz not null default now()
);

create table public.wallet_transactions (
    tx_id         uuid primary key default gen_random_uuid(),
    user_ref      text not null references public.wallets(user_ref) on update cascade on delete cascade,
    kind          text not null check (kind in ('topup','parking_fee','adjustment')),
    amount        numeric(10,2) not null,          -- + money in, - money out
    balance_after numeric(10,2) not null,
    session_id    uuid references public.parking_sessions(session_id),
    note          text,
    created_at    timestamptz not null default now()
);
create index wallet_transactions_user_idx on public.wallet_transactions (user_ref, created_at desc);

-- Every new profile gets an empty wallet
create or replace function public.create_wallet_for_profile()
returns trigger language plpgsql security definer set search_path = public as $$
begin
    insert into public.wallets (user_ref) values (new.user_ref) on conflict do nothing;
    return new;
end;
$$;
create trigger profiles_create_wallet
    after insert on public.profiles
    for each row execute function public.create_wallet_for_profile();

-- Wallets for any profiles that already exist
insert into public.wallets (user_ref) select user_ref from public.profiles on conflict do nothing;

-- ---------------------------------------------------------------------------
-- RFID cards
-- ---------------------------------------------------------------------------
create table public.rfid_cards (
    card_id   text primary key,               -- number printed on / read from the card, upper case
    user_ref  text references public.profiles(user_ref) on update cascade on delete set null,
    status    text not null default 'active' check (status in ('active','lost','replaced')),
    linked_at timestamptz
);
-- one active card per driver
create unique index rfid_cards_one_active_per_user
    on public.rfid_cards (user_ref) where status = 'active' and user_ref is not null;

-- ---------------------------------------------------------------------------
-- Fee calculation
-- Over the grace period, every started hour is charged, capped per 24 h by daily_max.
-- ---------------------------------------------------------------------------
create or replace function public.lot_fee(p_lot_id text, p_from timestamptz, p_to timestamptz)
returns numeric
language plpgsql stable set search_path = public as $$
declare
    v_lot  public.lots;
    v_min  int;
    v_days int;
    v_rest int;
    v_rest_fee numeric;
begin
    select * into v_lot from public.lots where lot_id = p_lot_id;
    if not found or not v_lot.is_paid then return 0; end if;

    v_min := ceil(greatest(extract(epoch from (p_to - p_from)), 0) / 60)::int;
    if v_min <= v_lot.free_minutes then return 0; end if;

    v_days := v_min / 1440;
    v_rest := v_min % 1440;
    v_rest_fee := ceil(v_rest / 60.0) * v_lot.price_per_hour;

    if v_lot.daily_max is null then
        return round(ceil(v_min / 60.0) * v_lot.price_per_hour, 2);
    end if;
    return round(v_days * v_lot.daily_max + least(v_rest_fee, v_lot.daily_max), 2);
end;
$$;

-- ---------------------------------------------------------------------------
-- App functions (signed-in driver)
-- ---------------------------------------------------------------------------

-- Simulated top-up
create or replace function public.top_up(p_amount numeric)
returns numeric
language plpgsql security definer set search_path = public as $$
declare
    v_ref text := public.current_user_ref();
    v_bal numeric;
begin
    if v_ref is null then raise exception 'Not logged in'; end if;
    if p_amount is null or p_amount <= 0 then raise exception 'Amount must be positive'; end if;
    if p_amount > public.config('max_top_up', '1000')::numeric then
        raise exception 'Top-up limit is %', public.config('max_top_up', '1000');
    end if;

    insert into public.wallets (user_ref) values (v_ref) on conflict do nothing;
    update public.wallets set balance = balance + round(p_amount, 2), updated_at = now()
    where user_ref = v_ref
    returning balance into v_bal;

    insert into public.wallet_transactions (user_ref, kind, amount, balance_after, note)
    values (v_ref, 'topup', round(p_amount, 2), v_bal, 'Simulated top-up');
    return v_bal;
end;
$$;

-- Driver types the number on their SPARS card
create or replace function public.link_my_card(p_card_id text)
returns public.rfid_cards
language plpgsql security definer set search_path = public as $$
declare
    v_ref  text := public.current_user_ref();
    v_id   text := upper(regexp_replace(coalesce(p_card_id, ''), '\s', '', 'g'));
    v_card public.rfid_cards;
begin
    if v_ref is null then raise exception 'Not logged in'; end if;
    if v_id = '' then raise exception 'Enter the card number'; end if;

    select * into v_card from public.rfid_cards where card_id = v_id;
    if found and v_card.user_ref is not null and v_card.user_ref <> v_ref then
        raise exception 'This card is linked to another account';
    end if;
    if found and v_card.status = 'lost' then
        raise exception 'This card was reported lost';
    end if;

    -- retire the driver's previous card
    update public.rfid_cards set status = 'replaced'
    where user_ref = v_ref and status = 'active' and card_id <> v_id;

    insert into public.rfid_cards (card_id, user_ref, status, linked_at)
    values (v_id, v_ref, 'active', now())
    on conflict (card_id) do update
        set user_ref = excluded.user_ref, status = 'active', linked_at = now()
    returning * into v_card;
    return v_card;
end;
$$;

create or replace function public.report_my_card_lost()
returns void language sql security definer set search_path = public as $$
    update public.rfid_cards set status = 'lost'
    where user_ref = public.current_user_ref() and status = 'active';
$$;

-- Wallet screen header
create or replace function public.my_wallet()
returns table (balance numeric, currency text, card_id text, card_status text)
language sql stable security definer set search_path = public as $$
    select w.balance, public.config('currency', 'TRY'), c.card_id, c.status
    from public.wallets w
    left join public.rfid_cards c on c.user_ref = w.user_ref and c.status = 'active'
    where w.user_ref = public.current_user_ref();
$$;

create or replace function public.my_wallet_transactions(p_limit int default 30)
returns table (kind text, amount numeric, balance_after numeric, lot_name text, note text, created_at timestamptz)
language sql stable security definer set search_path = public as $$
    select t.kind, t.amount, t.balance_after, lo.name, t.note, t.created_at
    from public.wallet_transactions t
    left join public.parking_sessions ps on ps.session_id = t.session_id
    left join public.lots lo on lo.lot_id = ps.lot_id
    where t.user_ref = public.current_user_ref()
    order by t.created_at desc
    limit p_limit;
$$;

-- Find Parking fallback when there are no AI recommendations:
-- free public slots (or slots reserved for the driver's type), closest to the entrance first
create or replace function public.nearest_free_slots(p_lot_id text, p_limit int default 5)
returns table (slot_id text, slot_code text, dist_to_entrance_m int)
language sql stable security definer set search_path = public as $$
    select s.slot_id, s.slot_code, s.dist_to_entrance_m
    from public.slot_live_status ls
    join public.slots s on s.slot_id = ls.slot_id
    left join public.profiles p on p.id = auth.uid()
    where ls.lot_id = p_lot_id
      and ls.state = 'free'
      and (not s.is_reserved or s.reserved_for_user_type = p.user_type)
    order by s.dist_to_entrance_m nulls last, s.slot_code
    limit p_limit;
$$;

-- Find My Car: now with fee so far, balance and a low-balance warning (80% rule)
drop function public.my_current_parking();
create function public.my_current_parking()
returns table (
    session_id     uuid,
    venue_name     text,
    lot_id         text,
    lot_name       text,
    slot_id        text,
    slot_code      text,
    entry_time     timestamptz,
    minutes_parked int,
    is_paid_lot    boolean,
    free_minutes   int,
    fee_so_far     numeric,
    balance        numeric,
    low_balance    boolean
)
language sql stable security definer set search_path = public as $$
    select ps.session_id, v.name, ps.lot_id, lo.name, ps.slot_id, s.slot_code, ps.entry_time,
           floor(extract(epoch from (now() - ps.entry_time)) / 60)::int,
           lo.is_paid, lo.free_minutes,
           public.lot_fee(ps.lot_id, ps.entry_time, now()),
           w.balance,
           lo.is_paid and public.lot_fee(ps.lot_id, ps.entry_time, now()) >= 0.8 * coalesce(w.balance, 0)
    from public.parking_sessions ps
    join public.lots lo on lo.lot_id = ps.lot_id
    left join public.venues v on v.venue_id = lo.venue_id
    left join public.slots s on s.slot_id = ps.slot_id
    left join public.wallets w on w.user_ref = ps.user_ref
    where ps.user_ref = public.current_user_ref() and ps.exit_time is null;
$$;

-- History: now with the amount paid
drop function public.my_parking_history(int);
create function public.my_parking_history(p_limit int default 20)
returns table (
    session_id uuid, venue_name text, lot_name text, slot_code text,
    entry_time timestamptz, exit_time timestamptz, duration_min int,
    fee_amount numeric, paid boolean
)
language sql stable security definer set search_path = public as $$
    select ps.session_id, v.name, lo.name, s.slot_code, ps.entry_time, ps.exit_time,
           ps.duration_min, ps.fee_amount, ps.paid
    from public.parking_sessions ps
    join public.lots lo on lo.lot_id = ps.lot_id
    left join public.venues v on v.venue_id = lo.venue_id
    left join public.slots s on s.slot_id = ps.slot_id
    where ps.user_ref = public.current_user_ref() and ps.exit_time is not null
    order by ps.entry_time desc
    limit p_limit;
$$;

-- ---------------------------------------------------------------------------
-- Gate: called by the software bridge (service_role) when a card is scanned.
-- One reader per lot that toggles: no open session here = entry, open session = exit.
-- Returns JSON for the bridge to publish back to the ESP32 over MQTT:
--   {"decision":"open"|"deny", "reason":..., "message":..., "fee":..., "balance":..., "shortfall":...}
-- ---------------------------------------------------------------------------
create or replace function public.gate_scan(p_card_id text, p_lot_id text)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
    v_id      text := upper(regexp_replace(coalesce(p_card_id, ''), '\s', '', 'g'));
    v_card    public.rfid_cards;
    v_profile public.profiles;
    v_lot     public.lots;
    v_session public.parking_sessions;
    v_bal     numeric;
    v_need    numeric;
    v_fee     numeric;
    v_free    int;
    v_now     timestamptz := now();
begin
    select * into v_card from public.rfid_cards where card_id = v_id;
    if not found or v_card.user_ref is null then
        return jsonb_build_object('decision','deny','reason','card_not_linked',
            'message','Card not linked. Link it in the SPARS app.');
    end if;
    if v_card.status <> 'active' then
        return jsonb_build_object('decision','deny','reason','card_inactive',
            'message','This card is no longer active.');
    end if;

    select * into v_lot from public.lots where lot_id = p_lot_id;
    if not found then
        return jsonb_build_object('decision','deny','reason','unknown_lot','message','Unknown lot.');
    end if;

    select * into v_profile from public.profiles where user_ref = v_card.user_ref;
    insert into public.wallets (user_ref) values (v_card.user_ref) on conflict do nothing;
    select balance into v_bal from public.wallets where user_ref = v_card.user_ref for update;

    select * into v_session from public.parking_sessions
    where user_ref = v_card.user_ref and exit_time is null;

    -- Open session in another lot: close it if that lot is free, else refuse
    if found and v_session.lot_id <> p_lot_id then
        if exists (select 1 from public.lots where lot_id = v_session.lot_id and is_paid) then
            return jsonb_build_object('decision','deny','reason','open_session_elsewhere',
                'message','You have not exited another paid lot yet.');
        end if;
        update public.parking_sessions set exit_time = v_now where session_id = v_session.session_id;
        v_session := null;
    end if;

    if v_session.session_id is null then
        -- ENTRY
        if v_lot.is_paid then
            v_need := coalesce(v_lot.min_entry_balance, v_lot.price_per_hour);
            if v_bal < v_need then
                return jsonb_build_object('decision','deny','reason','insufficient_to_enter',
                    'message', format('Top up to at least %s to enter.', v_need),
                    'balance', v_bal, 'shortfall', v_need - v_bal);
            end if;
        end if;
        select free_spots into v_free from public.lot_live_status where lot_id = p_lot_id;
        if coalesce(v_free, 0) <= 0 then
            return jsonb_build_object('decision','deny','reason','lot_full','message','Lot is full.');
        end if;

        insert into public.gate_events (lot_id, gate, user_ref, user_type, vehicle_type, event_time)
        values (p_lot_id, 'entry', v_card.user_ref, v_profile.user_type, v_profile.vehicle_type, v_now);
        update public.parking_sessions set card_id = v_id
        where user_ref = v_card.user_ref and exit_time is null
        returning * into v_session;

        return jsonb_build_object('decision','open','reason','entry','message','Welcome.',
            'session_id', v_session.session_id, 'balance', v_bal);
    end if;

    -- EXIT
    v_fee := public.lot_fee(p_lot_id, v_session.entry_time, v_now);
    if v_fee > v_bal then
        return jsonb_build_object('decision','deny','reason','top_up_to_exit',
            'message', format('Top up %s in the app, then scan again.', v_fee - v_bal),
            'fee', v_fee, 'balance', v_bal, 'shortfall', v_fee - v_bal);
    end if;

    insert into public.gate_events (lot_id, gate, user_ref, user_type, vehicle_type, event_time)
    values (p_lot_id, 'exit', v_card.user_ref, v_profile.user_type, v_profile.vehicle_type, v_now);

    update public.parking_sessions
    set fee_amount = v_fee, paid = true, card_id = coalesce(card_id, v_id)
    where session_id = v_session.session_id;

    if v_fee > 0 then
        update public.wallets set balance = balance - v_fee, updated_at = v_now
        where user_ref = v_card.user_ref
        returning balance into v_bal;
        insert into public.wallet_transactions (user_ref, kind, amount, balance_after, session_id, note)
        values (v_card.user_ref, 'parking_fee', -v_fee, v_bal, v_session.session_id, v_lot.name);
    end if;

    return jsonb_build_object('decision','open','reason','exit',
        'message', case when v_fee > 0 then format('Charged %s. Goodbye.', v_fee) else 'Free. Goodbye.' end,
        'session_id', v_session.session_id, 'fee', v_fee, 'balance', v_bal);
end;
$$;

-- ---------------------------------------------------------------------------
-- Security
-- ---------------------------------------------------------------------------
alter table public.venues              enable row level security;
alter table public.wallets             enable row level security;
alter table public.wallet_transactions enable row level security;
alter table public.rfid_cards          enable row level security;

create policy "app reads venues"  on public.venues  for select to anon, authenticated using (true);
create policy "own wallet read"   on public.wallets for select to authenticated
    using (user_ref = public.current_user_ref());
create policy "own transactions read" on public.wallet_transactions for select to authenticated
    using (user_ref = public.current_user_ref());
create policy "own cards read"    on public.rfid_cards for select to authenticated
    using (user_ref = public.current_user_ref());
-- All writes to these tables go through the functions above.

-- Supabase grants EXECUTE on new functions to everyone by default: lock them down
revoke execute on function
    public.create_wallet_for_profile(),
    public.lot_fee(text, timestamptz, timestamptz),
    public.top_up(numeric),
    public.link_my_card(text),
    public.report_my_card_lost(),
    public.my_wallet(),
    public.my_wallet_transactions(int),
    public.nearest_free_slots(text, int),
    public.my_current_parking(),
    public.my_parking_history(int),
    public.gate_scan(text, text)
from public, anon, authenticated;

grant execute on function
    public.top_up(numeric),
    public.link_my_card(text),
    public.report_my_card_lost(),
    public.my_wallet(),
    public.my_wallet_transactions(int),
    public.nearest_free_slots(text, int),
    public.my_current_parking(),
    public.my_parking_history(int)
to authenticated;
-- gate_scan: service_role only (the bridge)
grant execute on function public.gate_scan(text, text) to service_role;

-- Realtime: the app sees the balance change the moment the gate charges it
do $$
begin
    if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
        alter publication supabase_realtime add table public.wallets;
    end if;
end;
$$;
