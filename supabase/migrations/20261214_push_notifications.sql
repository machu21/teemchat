-- ==========================================================
-- Push notifications (2026-12-14)
-- * push_subscriptions: one row per device / browser (web push endpoint,
--   Android FCM token or iOS APNs token). Owners manage their own rows.
-- * push_preferences: per-user toggles (missing row = everything on).
-- * push_log: dedupe, so the same event never notifies twice.
-- * push_targets_for(kind, ref, actor): service_role only. Validates that the
--   actor really caused the event, applies blocks and preferences, logs it,
--   and returns the devices to notify plus the text to show.
-- * push_due_reminders(): service_role only. Event reminders ~15 min ahead.
-- No message content is ever included (direct messages are end-to-end
-- encrypted), only "New message from <name>".
-- Additive and idempotent.
-- ==========================================================

create table if not exists public.push_subscriptions (
  id uuid default gen_random_uuid() primary key,
  user_id uuid references public.profiles(id) on delete cascade not null,
  platform text not null check (platform in ('web', 'android', 'ios')),
  token text not null check (char_length(token) between 8 and 2048),
  keys jsonb,
  user_agent text check (user_agent is null or char_length(user_agent) <= 300),
  created_at timestamptz default timezone('utc'::text, now()) not null,
  last_seen_at timestamptz default timezone('utc'::text, now()) not null,
  unique (token)
);
alter table public.push_subscriptions enable row level security;
create index if not exists idx_push_subscriptions_user on public.push_subscriptions(user_id);

drop policy if exists "Users can read their push devices" on public.push_subscriptions;
create policy "Users can read their push devices" on public.push_subscriptions
  for select using (user_id = (select auth.uid()));

drop policy if exists "Users can add their push devices" on public.push_subscriptions;
create policy "Users can add their push devices" on public.push_subscriptions
  for insert with check (user_id = (select auth.uid()));

drop policy if exists "Users can update their push devices" on public.push_subscriptions;
create policy "Users can update their push devices" on public.push_subscriptions
  for update using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));

drop policy if exists "Users can remove their push devices" on public.push_subscriptions;
create policy "Users can remove their push devices" on public.push_subscriptions
  for delete using (user_id = (select auth.uid()));

grant select, insert, update, delete on public.push_subscriptions to authenticated;

-- A device token that moves to another account (shared phone, re-login)
-- must leave the old account, or the old owner keeps receiving pushes.
-- The unique(token) blocks a plain insert, so the client calls this.
create or replace function public.register_push_device(p_platform text, p_token text, p_keys jsonb, p_user_agent text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
begin
  if v_uid is null then raise exception 'not signed in'; end if;
  if p_platform not in ('web', 'android', 'ios') then raise exception 'bad platform'; end if;
  if p_token is null or char_length(p_token) not between 8 and 2048 then raise exception 'bad token'; end if;

  insert into public.push_subscriptions (user_id, platform, token, keys, user_agent)
  values (v_uid, p_platform, p_token, p_keys, left(p_user_agent, 300))
  on conflict (token) do update
    set user_id = v_uid,
        platform = excluded.platform,
        keys = excluded.keys,
        user_agent = excluded.user_agent,
        last_seen_at = timezone('utc'::text, now());
end;
$$;
revoke all on function public.register_push_device(text, text, jsonb, text) from public, anon;
grant execute on function public.register_push_device(text, text, jsonb, text) to authenticated;

create table if not exists public.push_preferences (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  dms boolean not null default true,
  friends boolean not null default true,
  games boolean not null default true,
  events boolean not null default true,
  updated_at timestamptz default timezone('utc'::text, now()) not null
);
alter table public.push_preferences enable row level security;

drop policy if exists "Users can read their push preferences" on public.push_preferences;
create policy "Users can read their push preferences" on public.push_preferences
  for select using (user_id = (select auth.uid()));

drop policy if exists "Users can create their push preferences" on public.push_preferences;
create policy "Users can create their push preferences" on public.push_preferences
  for insert with check (user_id = (select auth.uid()));

drop policy if exists "Users can change their push preferences" on public.push_preferences;
create policy "Users can change their push preferences" on public.push_preferences
  for update using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));

grant select, insert, update on public.push_preferences to authenticated;

create table if not exists public.push_log (
  user_id uuid references public.profiles(id) on delete cascade not null,
  kind text not null,
  ref text not null,
  created_at timestamptz default timezone('utc'::text, now()) not null,
  primary key (user_id, kind, ref)
);
alter table public.push_log enable row level security;
create index if not exists idx_push_log_created on public.push_log(created_at);
-- No policies: only the service_role functions below touch it.

-- ----------------------------------------------------------
-- Does this user want this category? (missing row = yes)
-- ----------------------------------------------------------
create or replace function private.push_wanted(p_user uuid, p_category text)
returns boolean
language sql
stable security definer
set search_path = public
as $$
  select coalesce(
    (select case p_category
              when 'dms' then p.dms
              when 'friends' then p.friends
              when 'games' then p.games
              when 'events' then p.events
              else false
            end
       from public.push_preferences p where p.user_id = p_user),
    true
  );
$$;
revoke all on function private.push_wanted(uuid, text) from public, anon, authenticated;
grant execute on function private.push_wanted(uuid, text) to service_role;

-- ----------------------------------------------------------
-- Targets for one event. kind: 'dm' | 'friend_request' | 'game_invite' | 'game_turn'
-- Returns nothing when the actor didn't cause it, the recipient opted out,
-- they block each other, or it was already sent.
-- ----------------------------------------------------------
create or replace function public.push_targets_for(p_kind text, p_ref uuid, p_actor uuid)
returns table (
  subscription_id uuid,
  platform text,
  token text,
  keys jsonb,
  title text,
  body text,
  url text,
  tag text
)
language plpgsql
security definer
set search_path = public
as $$
#variable_conflict use_column
declare
  v_recipient uuid;
  v_category text;
  v_title text;
  v_body text;
  v_url text;
  v_tag text;
  v_logref text := p_ref::text;
  v_actor_name text;
  v_inserted int;
begin
  select coalesce(nullif(display_name, ''), username, 'Someone') into v_actor_name
    from public.profiles where id = p_actor;
  v_actor_name := left(coalesce(v_actor_name, 'Someone'), 40);

  if p_kind = 'dm' then
    select case when c.user_one = p_actor then c.user_two else c.user_one end
      into v_recipient
      from public.direct_messages m
      join public.buddy_conversations c on c.id = m.conversation_id
     where m.id = p_ref and m.sender_id = p_actor and p_actor in (c.user_one, c.user_two);
    v_category := 'dms';
    v_title := 'New message';
    v_body := v_actor_name || ' sent you a message';
    v_url := '/dashboard?dm=' || p_actor::text;
    v_tag := 'dm-' || p_actor::text;
  elsif p_kind = 'friend_request' then
    select r.receiver_id into v_recipient
      from public.friend_requests r
     where r.id = p_ref and r.sender_id = p_actor and r.status = 'pending';
    v_category := 'friends';
    v_title := 'Friend request';
    v_body := v_actor_name || ' wants to be friends';
    v_url := '/dashboard?friends=requests';
    v_tag := 'friend-' || p_actor::text;
  elsif p_kind in ('game_invite', 'game_turn') then
    select
      case
        when p_kind = 'game_invite' and g.status = 'invited' and g.player_one = p_actor then g.player_two
        when p_kind = 'game_turn' and g.status = 'active' and p_actor in (g.player_one, g.player_two)
             and g.current_turn is not null and g.current_turn <> p_actor then g.current_turn
        else null
      end,
      g.game,
      g.version
      into v_recipient, v_body, v_logref
      from public.chat_games g
     where g.id = p_ref;
    v_category := 'games';
    v_body := case v_body
                when 'chess' then 'Chess'
                when 'dama' then 'Dama'
                when 'tictactoe' then 'Tic-Tac-Toe'
                when 'blockdrop' then 'Block Drop'
                else 'a game'
              end;
    if p_kind = 'game_invite' then
      v_title := 'Game invite';
      v_body := v_actor_name || ' challenged you to ' || v_body;
      v_logref := p_ref::text;
    else
      v_title := 'Your move';
      v_body := 'Your move in ' || v_body || ' against ' || v_actor_name;
      v_logref := p_ref::text || ':' || coalesce(v_logref, '0');
    end if;
    v_url := '/dashboard?game=' || p_ref::text;
    v_tag := 'game-' || p_ref::text;
  else
    return;
  end if;

  if v_recipient is null or v_recipient = p_actor then return; end if;
  if private.is_blocked_between(p_actor, v_recipient) then return; end if;
  if not private.push_wanted(v_recipient, v_category) then return; end if;
  if not exists (select 1 from public.push_subscriptions s where s.user_id = v_recipient) then return; end if;

  insert into public.push_log (user_id, kind, ref) values (v_recipient, p_kind, v_logref)
  on conflict do nothing;
  get diagnostics v_inserted = row_count;
  if v_inserted = 0 then return; end if;

  return query
    select s.id, s.platform, s.token, s.keys, v_title, v_body, v_url, v_tag
      from public.push_subscriptions s
     where s.user_id = v_recipient
     order by s.last_seen_at desc
     limit 10;
end;
$$;
revoke all on function public.push_targets_for(text, uuid, uuid) from public, anon, authenticated;
grant execute on function public.push_targets_for(text, uuid, uuid) to service_role;

-- ----------------------------------------------------------
-- Event reminders: meetings starting in the next 15 minutes, for people who
-- RSVP'd. Each person is reminded once per meeting.
-- ----------------------------------------------------------
create or replace function public.push_due_reminders()
returns table (
  subscription_id uuid,
  platform text,
  token text,
  keys jsonb,
  title text,
  body text,
  url text,
  tag text
)
language plpgsql
security definer
set search_path = public
as $$
#variable_conflict use_column
begin
  -- Housekeeping: the log only needs to outlive the dedupe window.
  delete from public.push_log where created_at < timezone('utc'::text, now()) - interval '30 days';

  return query
  with due as (
    select m.id as meeting_id, m.title as meeting_title, m.starts_at, r.user_id,
           coalesce(nullif(sp.slug, ''), sp.id::text) as space_key
      from public.space_meetings m
      join public.meeting_rsvps r on r.meeting_id = m.id
      join public.spaces sp on sp.id = m.space_id
     where m.starts_at > timezone('utc'::text, now())
       and m.starts_at <= timezone('utc'::text, now()) + interval '15 minutes'
       and private.push_wanted(r.user_id, 'events')
  ),
  logged as (
    insert into public.push_log (user_id, kind, ref)
    select d.user_id, 'event_reminder', d.meeting_id::text from due d
    on conflict do nothing
    returning push_log.user_id, push_log.ref
  )
  select s.id, s.platform, s.token, s.keys,
         'Starting soon'::text,
         left(d.meeting_title, 80) || ' starts in '
           || greatest(1, ceil(extract(epoch from (d.starts_at - timezone('utc'::text, now()))) / 60))::int
           || ' min',
         '/space/' || d.space_key || '?meeting=' || d.meeting_id::text,
         'event-' || d.meeting_id::text
    from logged l
    join due d on d.user_id = l.user_id and d.meeting_id::text = l.ref
    join public.push_subscriptions s on s.user_id = l.user_id;
end;
$$;
revoke all on function public.push_due_reminders() from public, anon, authenticated;
grant execute on function public.push_due_reminders() to service_role;

-- Dead tokens (404 / 410 from the push service) are removed by the server.
create or replace function public.remove_push_subscriptions(p_ids uuid[])
returns void
language sql
security definer
set search_path = public
as $$
  delete from public.push_subscriptions where id = any(p_ids);
$$;
revoke all on function public.remove_push_subscriptions(uuid[]) from public, anon, authenticated;
grant execute on function public.remove_push_subscriptions(uuid[]) to service_role;
