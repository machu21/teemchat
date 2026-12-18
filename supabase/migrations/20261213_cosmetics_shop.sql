-- ==========================================================
-- Cosmetics shop + coins (2026-12-13)
-- * cosmetic_items: catalog (prices are authoritative here; names and art live
--   in next-app/src/lib/cosmetics/catalog.ts and must use the same ids).
-- * user_wallets / coin_ledger: balance + append-only history. Users can only
--   read their own; every change goes through the security definer functions.
-- * user_cosmetics: owned items.
-- * claim_daily_coins / claim_game_coins / buy_cosmetic: user RPCs.
-- * grant_stripe_coins: service_role only (called by the stripe-webhook).
-- * profiles trigger: strips equipped cosmetics the user doesn't own, so
--   avatar_config.cosmetics is always backed by a purchase.
-- Additive and idempotent. Guests (is_guest) cannot earn or buy: their
-- profiles are not saved server-side.
-- ==========================================================

-- ----------------------------------------------------------
-- Helper: is this auth user a guest?
-- ----------------------------------------------------------
create or replace function private.is_guest_user(p_user uuid)
returns boolean
language sql
stable security definer
set search_path = public
as $$
  select coalesce(
    (select coalesce((u.raw_app_meta_data->>'is_guest')::boolean, u.is_anonymous, false)
       from auth.users u where u.id = p_user),
    true
  );
$$;
revoke all on function private.is_guest_user(uuid) from public, anon;
grant execute on function private.is_guest_user(uuid) to authenticated, service_role;

-- ----------------------------------------------------------
-- 1. Catalog
-- ----------------------------------------------------------
create table if not exists public.cosmetic_items (
  id text primary key check (id ~ '^[a-z0-9_]{2,40}$'),
  kind text not null check (kind in ('hat', 'nametag')),
  price int not null check (price between 1 and 100000),
  active boolean not null default true,
  sort int not null default 0
);
alter table public.cosmetic_items enable row level security;

drop policy if exists "Signed-in users can read the catalog" on public.cosmetic_items;
create policy "Signed-in users can read the catalog" on public.cosmetic_items
  for select to authenticated using (true);
grant select on public.cosmetic_items to authenticated;

insert into public.cosmetic_items (id, kind, price, sort) values
  ('hat_party', 'hat', 300, 10),
  ('hat_top', 'hat', 450, 20),
  ('hat_wizard', 'hat', 600, 30),
  ('hat_crown', 'hat', 900, 40),
  ('hat_halo', 'hat', 1200, 50),
  ('tag_ocean', 'nametag', 200, 110),
  ('tag_sunset', 'nametag', 250, 120),
  ('tag_mint', 'nametag', 250, 130),
  ('tag_royal', 'nametag', 400, 140),
  ('tag_gold', 'nametag', 700, 150)
on conflict (id) do update
  set kind = excluded.kind, price = excluded.price, sort = excluded.sort;

-- ----------------------------------------------------------
-- 2. Wallets and ledger
-- ----------------------------------------------------------
create table if not exists public.user_wallets (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  coins int not null default 0 check (coins >= 0),
  daily_streak int not null default 0 check (daily_streak >= 0),
  last_daily_on date,
  updated_at timestamptz default timezone('utc'::text, now()) not null
);
alter table public.user_wallets enable row level security;

drop policy if exists "Users can read their wallet" on public.user_wallets;
create policy "Users can read their wallet" on public.user_wallets
  for select using (user_id = (select auth.uid()));
grant select on public.user_wallets to authenticated;

create table if not exists public.coin_ledger (
  id bigint generated always as identity primary key,
  user_id uuid references public.profiles(id) on delete cascade not null,
  delta int not null check (delta <> 0),
  reason text not null check (reason in ('welcome', 'daily', 'game_win', 'purchase', 'stripe', 'admin')),
  ref text check (ref is null or char_length(ref) <= 200),
  created_at timestamptz default timezone('utc'::text, now()) not null
);
alter table public.coin_ledger enable row level security;
create unique index if not exists ux_coin_ledger_user_reason_ref
  on public.coin_ledger(user_id, reason, ref) where ref is not null;
create index if not exists idx_coin_ledger_user_created on public.coin_ledger(user_id, created_at desc);

drop policy if exists "Users can read their coin history" on public.coin_ledger;
create policy "Users can read their coin history" on public.coin_ledger
  for select using (user_id = (select auth.uid()));
grant select on public.coin_ledger to authenticated;

-- ----------------------------------------------------------
-- 3. Owned cosmetics
-- ----------------------------------------------------------
create table if not exists public.user_cosmetics (
  user_id uuid references public.profiles(id) on delete cascade not null,
  item_id text references public.cosmetic_items(id) on delete cascade not null,
  acquired_at timestamptz default timezone('utc'::text, now()) not null,
  primary key (user_id, item_id)
);
alter table public.user_cosmetics enable row level security;
create index if not exists idx_user_cosmetics_item on public.user_cosmetics(item_id);

drop policy if exists "Users can read their cosmetics" on public.user_cosmetics;
create policy "Users can read their cosmetics" on public.user_cosmetics
  for select using (user_id = (select auth.uid()));
grant select on public.user_cosmetics to authenticated;

-- ----------------------------------------------------------
-- 4. Coin movement (private): ledger row first, so a repeated ref is a no-op.
--    Returns the new balance, or null when the ref was already used.
-- ----------------------------------------------------------
create or replace function private.add_coins(p_user uuid, p_delta int, p_reason text, p_ref text)
returns int
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id bigint;
  v_balance int;
begin
  insert into public.user_wallets (user_id) values (p_user) on conflict (user_id) do nothing;
  perform 1 from public.user_wallets where user_id = p_user for update;

  insert into public.coin_ledger (user_id, delta, reason, ref)
  values (p_user, p_delta, p_reason, p_ref)
  on conflict do nothing
  returning id into v_id;
  if v_id is null then
    return null;
  end if;

  update public.user_wallets
     set coins = coins + p_delta, updated_at = timezone('utc'::text, now())
   where user_id = p_user
  returning coins into v_balance;
  if v_balance < 0 then
    raise exception 'not enough coins';
  end if;
  return v_balance;
end;
$$;
revoke all on function private.add_coins(uuid, int, text, text) from public, anon, authenticated;
grant execute on function private.add_coins(uuid, int, text, text) to service_role;

-- ----------------------------------------------------------
-- 5. Daily reward: 20 coins + 5 per streak day (max +30), once per UTC day.
--    The first claim ever also grants a 100 coin welcome bonus.
-- ----------------------------------------------------------
create or replace function public.claim_daily_coins()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_today date := (timezone('utc'::text, now()))::date;
  v_wallet public.user_wallets%rowtype;
  v_streak int;
  v_amount int;
  v_welcome int := 0;
  v_balance int;
begin
  if v_uid is null then raise exception 'not signed in'; end if;
  if private.is_guest_user(v_uid) then raise exception 'create an account to collect coins'; end if;

  insert into public.user_wallets (user_id) values (v_uid) on conflict (user_id) do nothing;
  select * into v_wallet from public.user_wallets where user_id = v_uid for update;

  if private.add_coins(v_uid, 100, 'welcome', 'welcome') is not null then
    v_welcome := 100;
  end if;

  if v_wallet.last_daily_on = v_today then
    select coins into v_balance from public.user_wallets where user_id = v_uid;
    return jsonb_build_object('granted', v_welcome, 'coins', v_balance, 'streak', v_wallet.daily_streak, 'claimed_today', true);
  end if;

  v_streak := case when v_wallet.last_daily_on = v_today - 1 then v_wallet.daily_streak + 1 else 1 end;
  v_amount := 20 + 5 * least(v_streak - 1, 6);

  v_balance := private.add_coins(v_uid, v_amount, 'daily', v_today::text);
  if v_balance is null then
    v_amount := 0;
    select coins into v_balance from public.user_wallets where user_id = v_uid;
  end if;

  update public.user_wallets
     set daily_streak = v_streak, last_daily_on = v_today, updated_at = timezone('utc'::text, now())
   where user_id = v_uid;

  return jsonb_build_object('granted', v_amount + v_welcome, 'coins', v_balance, 'streak', v_streak, 'claimed_today', false);
end;
$$;
revoke all on function public.claim_daily_coins() from public, anon;
grant execute on function public.claim_daily_coins() to authenticated;

-- ----------------------------------------------------------
-- 6. Chat game win: 10 coins per finished two-player game you won,
--    at most 5 rewarded wins per UTC day.
-- ----------------------------------------------------------
create or replace function public.claim_game_coins(p_game uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_game public.chat_games%rowtype;
  v_today_wins int;
  v_balance int;
begin
  if v_uid is null then raise exception 'not signed in'; end if;
  if private.is_guest_user(v_uid) then
    return jsonb_build_object('granted', 0, 'reason', 'guest');
  end if;

  select * into v_game from public.chat_games where id = p_game;
  if not found or v_game.status <> 'finished' or v_game.winner is distinct from v_uid
     or v_game.player_two is null or v_game.result not in ('win', 'resign', 'timeout') then
    return jsonb_build_object('granted', 0, 'reason', 'not_a_win');
  end if;

  insert into public.user_wallets (user_id) values (v_uid) on conflict (user_id) do nothing;
  perform 1 from public.user_wallets where user_id = v_uid for update;

  select count(*) into v_today_wins from public.coin_ledger
   where user_id = v_uid and reason = 'game_win'
     and created_at >= date_trunc('day', timezone('utc'::text, now())) at time zone 'utc';
  if v_today_wins >= 5 then
    return jsonb_build_object('granted', 0, 'reason', 'daily_cap');
  end if;

  v_balance := private.add_coins(v_uid, 10, 'game_win', p_game::text);
  if v_balance is null then
    return jsonb_build_object('granted', 0, 'reason', 'already_claimed');
  end if;
  return jsonb_build_object('granted', 10, 'coins', v_balance);
end;
$$;
revoke all on function public.claim_game_coins(uuid) from public, anon;
grant execute on function public.claim_game_coins(uuid) to authenticated;

-- ----------------------------------------------------------
-- 7. Buy a cosmetic with coins (atomic: balance check, debit, ownership).
-- ----------------------------------------------------------
create or replace function public.buy_cosmetic(p_item text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_item public.cosmetic_items%rowtype;
  v_coins int;
  v_balance int;
begin
  if v_uid is null then raise exception 'not signed in'; end if;
  if private.is_guest_user(v_uid) then raise exception 'create an account to buy cosmetics'; end if;

  select * into v_item from public.cosmetic_items where id = p_item and active;
  if not found then raise exception 'item not available'; end if;
  if exists (select 1 from public.user_cosmetics where user_id = v_uid and item_id = p_item) then
    raise exception 'already owned';
  end if;

  insert into public.user_wallets (user_id) values (v_uid) on conflict (user_id) do nothing;
  select coins into v_coins from public.user_wallets where user_id = v_uid for update;
  if v_coins < v_item.price then raise exception 'not enough coins'; end if;

  v_balance := private.add_coins(v_uid, -v_item.price, 'purchase', p_item);
  if v_balance is null then raise exception 'already owned'; end if;

  insert into public.user_cosmetics (user_id, item_id) values (v_uid, p_item)
  on conflict do nothing;
  return jsonb_build_object('coins', v_balance, 'item', p_item);
end;
$$;
revoke all on function public.buy_cosmetic(text) from public, anon;
grant execute on function public.buy_cosmetic(text) to authenticated;

-- ----------------------------------------------------------
-- 8. Coin packs bought with Stripe (service_role only, idempotent per session).
-- ----------------------------------------------------------
create or replace function public.grant_stripe_coins(p_user uuid, p_amount int, p_session text)
returns int
language plpgsql
security definer
set search_path = public
as $$
begin
  if p_amount is null or p_amount <= 0 or p_amount > 100000 then raise exception 'bad amount'; end if;
  if p_session is null or char_length(p_session) = 0 then raise exception 'missing session'; end if;
  return private.add_coins(p_user, p_amount, 'stripe', p_session);
end;
$$;
revoke all on function public.grant_stripe_coins(uuid, int, text) from public, anon, authenticated;
grant execute on function public.grant_stripe_coins(uuid, int, text) to service_role;

-- ----------------------------------------------------------
-- 9. Equipped cosmetics must be owned: strip anything else.
-- ----------------------------------------------------------
create or replace function private.guard_profile_cosmetics()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_clean jsonb;
begin
  if new.avatar_config is null or jsonb_typeof(new.avatar_config) <> 'object'
     or not (new.avatar_config ? 'cosmetics') then
    return new;
  end if;

  if jsonb_typeof(new.avatar_config->'cosmetics') <> 'object' then
    new.avatar_config := new.avatar_config - 'cosmetics';
    return new;
  end if;

  select coalesce(jsonb_object_agg(e.key, e.value), '{}'::jsonb) into v_clean
    from jsonb_each(new.avatar_config->'cosmetics') e
   where e.key in ('hat', 'nametag')
     and jsonb_typeof(e.value) = 'string'
     and exists (
       select 1 from public.user_cosmetics uc
       join public.cosmetic_items ci on ci.id = uc.item_id
       where uc.user_id = new.id and uc.item_id = (e.value #>> '{}') and ci.kind = e.key
     );

  new.avatar_config := jsonb_set(new.avatar_config, '{cosmetics}', v_clean);
  return new;
end;
$$;
revoke all on function private.guard_profile_cosmetics() from public, anon, authenticated;

drop trigger if exists guard_profile_cosmetics_trg on public.profiles;
create trigger guard_profile_cosmetics_trg
  before insert or update of avatar_config on public.profiles
  for each row execute function private.guard_profile_cosmetics();
