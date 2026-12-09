-- ==========================================================
-- NO UNDER-13 ACCOUNTS (2026-11-25)
-- TeemChat does not allow anyone under 13. set_my_birth_date() now refuses an
-- under-13 date (explicit or from sign-up metadata) instead of storing it and
-- switching on Family Mode. The app deletes the account when this happens; the
-- database never records the date.
-- Replaces the function from 20261110_safety_family_mode.sql (grants are kept by
-- CREATE OR REPLACE). Idempotent: safe to re-run. Deletes nothing.
-- ==========================================================

create or replace function public.set_my_birth_date(p_date date default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_date date := p_date;
  v_existing date;
begin
  if v_uid is null then
    raise exception 'Not authenticated';
  end if;

  if v_date is null then
    select nullif(u.raw_user_meta_data->>'birth_date', '')::date into v_date
    from auth.users u where u.id = v_uid;
    if v_date is null then
      return public.get_my_safety();
    end if;
  end if;

  if v_date > current_date or v_date < (current_date - interval '120 years')::date then
    raise exception 'Invalid birth date';
  end if;

  if v_date > (current_date - interval '13 years')::date then
    raise exception 'Not eligible';
  end if;

  select birth_date into v_existing from public.user_safety where user_id = v_uid;
  if v_existing is not null then
    raise exception 'Birth date already set';
  end if;

  insert into public.user_safety (user_id, birth_date)
  values (v_uid, v_date)
  on conflict (user_id) do update set birth_date = excluded.birth_date, updated_at = now();

  return public.get_my_safety();
end;
$$;
