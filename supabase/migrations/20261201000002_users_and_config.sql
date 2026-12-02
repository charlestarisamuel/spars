-- SPARS 0002: our own users table + app_config
--
-- The Data Contract only ever uses a pseudonymous user_ref (e.g. u_8f3a21).
-- profiles links a Supabase login (auth.users) to that user_ref. Names and
-- student numbers stay here and are never copied into the shared tables.

create table public.profiles (
    id           uuid primary key references auth.users(id) on delete cascade,
    user_ref     text not null unique
                 default ('u_' || substr(md5(gen_random_uuid()::text), 1, 6)),
    user_type    text not null default 'student'
                 check (user_type in ('student','staff','visitor')),
    display_name text,
    vehicle_type text not null default 'car'
                 check (vehicle_type in ('car','motorcycle','ev')),
    created_at   timestamptz not null default now()
);

-- Create a profile automatically when someone signs up.
-- The app can pass user_type / display_name in the sign-up metadata.
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer set search_path = public
as $$
begin
    insert into public.profiles (id, user_type, display_name)
    values (
        new.id,
        coalesce(new.raw_user_meta_data ->> 'user_type', 'student'),
        new.raw_user_meta_data ->> 'display_name'
    );
    return new;
end;
$$;

create trigger on_auth_user_created
    after insert on auth.users
    for each row execute function public.handle_new_user();

-- Helper: user_ref of whoever is calling (null if not logged in)
create or replace function public.current_user_ref()
returns text
language sql stable
security definer set search_path = public
as $$
    select user_ref from public.profiles where id = auth.uid();
$$;

-- Section 3.10: rules kept in the database so they can change without an app release
create table public.app_config (
    key         text primary key,
    value       text not null,
    description text
);

-- Read a config value with a fallback
create or replace function public.config(p_key text, p_default text default null)
returns text
language sql stable
as $$
    select coalesce((select value from public.app_config where key = p_key), p_default);
$$;
