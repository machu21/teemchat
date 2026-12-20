-- ==========================================================
-- TEEMCHAT: HIGH-SCALE DATABASE ARCHITECTURE (10,000+ USERS)
-- ==========================================================
-- Architecture Blueprint:
-- 1. Persistent Storage (PostgreSQL): Profiles, Spaces, Members, Rooms, Messages, Invites.
-- 2. Ephemeral Realtime (Supabase Broadcast & Presence): Player (x, y) coordinates,
--    proximity voice status, typing indicators. (NEVER written to disk on every frame).
-- 3. Cautious Realtime Publication: Only broadcast-critical tables (messages, direct_messages)
--    are added to `supabase_realtime` to prevent WAL exhaustion at 10k+ scale.
-- ==========================================================

-- Enable essential extensions
create extension if not exists "uuid-ossp";
create extension if not exists "pgcrypto";

-- ==========================================================
-- 1. PROFILES & DIGITAL IDENTITIES
-- ==========================================================
create table if not exists public.profiles (
  id uuid references auth.users(id) on delete cascade primary key,
  username text unique,
  display_name text not null default 'Explorer',
  status text not null default 'available', -- 'available', 'away', 'busy', 'offline'
  status_message text,
  avatar_config jsonb not null default '{
    "hairStyle": "short",
    "accessory": "none",
    "skinColor": "#fcd5b5",
    "shirtColor": "#3b82f6",
    "hairColor": "#37271e"
  }'::jsonb,
  created_at timestamptz default timezone('utc'::text, now()) not null,
  updated_at timestamptz default timezone('utc'::text, now()) not null
);

alter table public.profiles add column if not exists status_message text;
alter table public.profiles add column if not exists gender text check (gender in ('male', 'female')) default 'male';
alter table public.profiles add column if not exists system_role text not null default 'user' check (system_role in ('user', 'moderator', 'admin', 'superadmin'));
alter table public.profiles add column if not exists country_code text default 'XX';
alter table public.profiles enable row level security;

drop policy if exists "Public profiles are viewable by everyone" on public.profiles;
create policy "Public profiles are viewable by everyone" on public.profiles
  for select using (true);

drop policy if exists "Users can insert their own profile" on public.profiles;
create policy "Users can insert their own profile" on public.profiles
  for insert with check (auth.uid() = id);

drop policy if exists "Users can update their own profile" on public.profiles;
create policy "Users can update their own profile" on public.profiles
  for update using (auth.uid() = id);

-- ==========================================================
-- 2. AUTOMATIC PROFILE PROVISIONING & EMAIL CONFIRMATION TRIGGER
-- ==========================================================
create or replace function public.auto_confirm_new_user()
returns trigger as $$
begin
  if new.email_confirmed_at is null then
    new.email_confirmed_at := now();
  end if;
  return new;
end;
$$ language plpgsql security definer;

drop trigger if exists on_auth_user_created_auto_confirm on auth.users;
create trigger on_auth_user_created_auto_confirm
  before insert on auth.users
  for each row execute procedure public.auto_confirm_new_user();

create or replace function public.handle_new_user()
returns trigger as $$
declare
  v_gender text;
begin
  v_gender := lower(coalesce(nullif(new.raw_user_meta_data->>'gender', ''), 'male'));
  if v_gender not in ('male', 'female') then
    v_gender := 'male';
  end if;

  insert into public.profiles (id, username, display_name, gender)
  values (
    new.id,
    coalesce(new.raw_user_meta_data->>'username', split_part(new.email, '@', 1)),
    coalesce(new.raw_user_meta_data->>'display_name', split_part(new.email, '@', 1)),
    v_gender
  )
  on conflict (id) do update set
    gender = excluded.gender,
    display_name = coalesce(excluded.display_name, public.profiles.display_name);
  return new;
end;
$$ language plpgsql security definer;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute procedure public.handle_new_user();

-- ==========================================================
-- 3. SPACES & WORLDS (Virtual Headquarters & Hangout hubs)
-- ==========================================================
create table if not exists public.spaces (
  id uuid default gen_random_uuid() primary key,
  name text not null,
  slug text unique not null,
  description text,
  category text not null default 'Gaming', -- 'Gaming', 'Work', 'School', 'Friends', 'Other'
  visibility text not null default 'public', -- 'public', 'private', 'unlisted'
  tier text not null default 'free', -- 'free', 'pro', 'studio'
  join_code text,
  owner_id uuid references public.profiles(id) on delete set null,
  max_capacity int not null default 15, -- 15 for free, 75 for pro, 250+ for studio
  member_count int not null default 1, -- Denormalized counter for instant listing queries
  palette_index int not null default 0,
  is_active boolean not null default true,
  created_at timestamptz default timezone('utc'::text, now()) not null,
  updated_at timestamptz default timezone('utc'::text, now()) not null
);

alter table public.spaces enable row level security;

-- Keep worlds table view/table for backwards compatibility with initial seed
create table if not exists public.worlds (
  id uuid default gen_random_uuid() primary key,
  name text not null,
  slug text unique not null,
  description text,
  visibility text not null default 'public',
  created_by uuid references auth.users(id) on delete set null,
  created_at timestamptz default timezone('utc'::text, now()) not null
);
alter table public.worlds enable row level security;

drop policy if exists "Public spaces are viewable by everyone" on public.spaces;
create policy "Public spaces are viewable by everyone" on public.spaces
  for select using (
    visibility in ('public', 'unlisted')
    or owner_id = auth.uid()
    or public.is_member_of_space(id)
  );

drop policy if exists "Public worlds are viewable by everyone" on public.worlds;
create policy "Public worlds are viewable by everyone" on public.worlds
  for select using (visibility = 'public');

drop policy if exists "Authenticated users can create spaces" on public.spaces;
create policy "Authenticated users can create spaces" on public.spaces
  for insert with check (auth.role() = 'authenticated');

drop policy if exists "Space owners can update their spaces" on public.spaces;
create policy "Space owners can update their spaces" on public.spaces
  for update using (auth.uid() = owner_id);

drop policy if exists "Space owners can delete their spaces" on public.spaces;
create policy "Space owners can delete their spaces" on public.spaces
  for delete using (auth.uid() = owner_id);

alter table public.spaces add column if not exists map_theme text not null default 'village';

-- Space mode: 'social' hangout spaces or 'zombie' survival spaces (always on zombie_city)
alter table public.spaces add column if not exists mode text not null default 'social';
do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'spaces_mode_check'
      and conrelid = 'public.spaces'::regclass
  ) then
    alter table public.spaces
      add constraint spaces_mode_check check (mode in ('social', 'zombie'));
  end if;
end $$;

-- ==========================================================
-- 4. SPACE MEMBERS & ROLES
-- ==========================================================
create table if not exists public.space_members (
  id uuid default gen_random_uuid() primary key,
  space_id uuid references public.spaces(id) on delete cascade not null,
  user_id uuid references public.profiles(id) on delete cascade not null,
  role text not null default 'member', -- 'owner', 'admin', 'moderator', 'member', 'guest'
  is_pinned boolean not null default false,
  joined_at timestamptz default timezone('utc'::text, now()) not null,
  last_seen_at timestamptz default timezone('utc'::text, now()) not null,
  unique(space_id, user_id)
);

alter table public.space_members enable row level security;

-- High-speed composite indexes for zero-lag RLS checks
create index if not exists idx_space_members_lookup on public.space_members(user_id, space_id);
create index if not exists idx_space_members_space_role on public.space_members(space_id, role);

-- STABLE SECURITY DEFINER helper to prevent expensive RLS subquery overhead
create or replace function public.is_member_of_space(_space_id uuid)
returns boolean
language sql
stable security definer
set search_path = public
as $$
  select exists (
    select 1 from public.space_members
    where space_id = _space_id and user_id = auth.uid()
  )
  or exists (
    select 1 from public.spaces
    where id = _space_id and owner_id = auth.uid()
  );
$$;

create or replace function public.is_admin_of_space(_space_id uuid)
returns boolean
language sql
stable security definer
set search_path = public
as $$
  select exists (
    select 1 from public.space_members
    where space_id = _space_id
      and user_id = auth.uid()
      and role in ('owner', 'admin')
  );
$$;

drop policy if exists "Members can view space members" on public.space_members;
create policy "Members can view space members" on public.space_members
  for select using (
    user_id = auth.uid()
    or public.is_member_of_space(space_id)
    or exists (select 1 from public.spaces s where s.id = space_id and s.visibility = 'public')
  );

drop policy if exists "Users can join public spaces or with invites" on public.space_members;
create policy "Users can join public spaces or with invites" on public.space_members
  for insert with check (auth.uid() = user_id);

drop policy if exists "Members can leave or admins can manage members" on public.space_members;
create policy "Members can leave or admins can manage members" on public.space_members
  for delete using (
    user_id = auth.uid()
    or public.is_admin_of_space(space_id)
  );

-- Trigger: Automatically maintain denormalized member_count on spaces
create or replace function public.sync_space_member_count()
returns trigger as $$
begin
  if (TG_OP = 'INSERT') then
    update public.spaces set member_count = member_count + 1 where id = new.space_id;
  elsif (TG_OP = 'DELETE') then
    update public.spaces set member_count = greatest(1, member_count - 1) where id = old.space_id;
  end if;
  return null;
end;
$$ language plpgsql security definer;

drop trigger if exists on_space_member_count_change on public.space_members;
create trigger on_space_member_count_change
  after insert or delete on public.space_members
  for each row execute procedure public.sync_space_member_count();

-- ==========================================================
-- 5. SPACE INVITES (Shareable invite codes & vanity URLs)
-- ==========================================================
create table if not exists public.space_invites (
  id uuid default gen_random_uuid() primary key,
  code text unique not null,
  space_id uuid references public.spaces(id) on delete cascade not null,
  created_by uuid references public.profiles(id) on delete set null,
  expires_at timestamptz,
  max_uses int,
  uses_count int not null default 0,
  created_at timestamptz default timezone('utc'::text, now()) not null
);

alter table public.space_invites enable row level security;

create index if not exists idx_space_invites_code on public.space_invites(code);

drop policy if exists "Anyone can inspect valid invite code" on public.space_invites;
create policy "Anyone can inspect valid invite code" on public.space_invites
  for select using (
    expires_at is null or expires_at > now()
  );

drop policy if exists "Space members can create invites" on public.space_invites;
create policy "Space members can create invites" on public.space_invites
  for insert with check (
    public.is_member_of_space(space_id)
    or exists (select 1 from public.spaces s where s.id = space_id and s.owner_id = auth.uid())
  );

-- Function: Resolve invite or slug safely
create or replace function public.resolve_space_invite(p_code text)
returns setof public.spaces
language sql
stable
security definer
set search_path = public
as $$
  select s.*
  from public.spaces s
  where btrim(p_code) <> ''
    and (
      (lower(s.slug) = lower(btrim(p_code)) and s.visibility in ('public', 'unlisted'))
      or (s.id::text = btrim(p_code) and s.visibility in ('public', 'unlisted'))
      or (lower(s.join_code) = lower(btrim(p_code)))
      or exists (
        select 1 from public.space_invites si
        where si.space_id = s.id
          and lower(si.code) = lower(btrim(p_code))
          and (si.expires_at is null or si.expires_at > now())
          and (si.max_uses is null or si.uses_count < si.max_uses)
      )
    )
  limit 1;
$$;

-- Function: Join space via invite
create or replace function public.join_space_via_invite(p_code text)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_space public.spaces;
  v_uid uuid := auth.uid();
begin
  select * into v_space from public.resolve_space_invite(p_code);
  if v_space.id is null then
    return null;
  end if;

  if v_uid is not null and exists (select 1 from public.profiles where id = v_uid) then
    insert into public.space_members(space_id, user_id, role)
    values (v_space.id, v_uid, 'member')
    on conflict (space_id, user_id) do nothing;

    update public.space_invites
    set uses_count = uses_count + 1
    where space_id = v_space.id and lower(code) = lower(btrim(p_code));
  end if;

  return v_space.id;
end;
$$;

-- Function: Provision ephemeral guest account
create or replace function public.provision_guest_account(
  p_display_name text,
  p_password text,
  p_avatar_config jsonb default '{}'::jsonb,
  p_gender text default 'male',
  p_username text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, auth, extensions
as $$
declare
  v_user_id uuid := gen_random_uuid();
  v_rand int := floor(random() * 9000 + 1000)::int;
  v_username text;
  v_email text;
  v_encrypted_pw text;
  v_gender text;
begin
  v_gender := lower(coalesce(nullif(p_gender, ''), 'male'));
  if v_gender not in ('male', 'female') then
    v_gender := 'male';
  end if;

  if p_username is not null and length(trim(p_username)) > 0 then
    v_username := lower(regexp_replace(trim(p_username), '[^a-zA-Z0-9_]', '', 'g'));
    -- If this username is already taken, append a random discriminator
    if exists (select 1 from public.profiles where username = v_username) then
      v_username := v_username || '_' || v_rand;
    end if;
  else
    v_username := 'guest_' || v_rand || '_' || to_char(now(), 'HH24MISS');
  end if;

  v_email := v_username || '@guest.teemchat.local';
  v_encrypted_pw := crypt(p_password, gen_salt('bf'));

  insert into auth.users (
    id,
    instance_id,
    aud,
    role,
    email,
    encrypted_password,
    email_confirmed_at,
    confirmation_token,
    recovery_token,
    email_change_token_new,
    email_change,
    phone,
    phone_change,
    phone_change_token,
    email_change_token_current,
    reauthentication_token,
    raw_app_meta_data,
    raw_user_meta_data,
    is_anonymous,
    created_at,
    updated_at
  ) values (
    v_user_id,
    '00000000-0000-0000-0000-000000000000',
    'authenticated',
    'authenticated',
    v_email,
    v_encrypted_pw,
    now(),
    '',
    '',
    '',
    '',
    null,
    '',
    '',
    '',
    '',
    jsonb_build_object('provider', 'email', 'providers', array['email'], 'is_guest', true),
    jsonb_build_object('display_name', p_display_name, 'username', v_username, 'is_guest', true, 'gender', v_gender),
    false,
    now(),
    now()
  );

  insert into auth.identities (
    id,
    user_id,
    identity_data,
    provider,
    provider_id,
    last_sign_in_at,
    created_at,
    updated_at
  ) values (
    gen_random_uuid(),
    v_user_id,
    jsonb_build_object('sub', v_user_id::text, 'email', v_email, 'email_verified', true, 'phone_verified', false),
    'email',
    v_user_id::text,
    now(),
    now(),
    now()
  );

  insert into public.profiles (
    id,
    username,
    display_name,
    gender,
    avatar_config,
    is_paid,
    tier,
    has_ai_companion,
    created_at,
    updated_at
  ) values (
    v_user_id,
    v_username,
    p_display_name,
    v_gender,
    p_avatar_config,
    false,
    'free',
    false,
    now(),
    now()
  )
  on conflict (id) do update set
    display_name = excluded.display_name,
    avatar_config = excluded.avatar_config,
    gender = excluded.gender;

  return jsonb_build_object(
    'user_id', v_user_id,
    'email', v_email,
    'username', v_username,
    'display_name', p_display_name,
    'gender', v_gender
  );
end;
$$;

-- Function: Delete guest account
create or replace function public.delete_guest_account()
returns boolean
language plpgsql
security definer
set search_path = public, auth
as $$
declare
  v_uid uuid := auth.uid();
  v_is_guest boolean;
begin
  if v_uid is null then
    return false;
  end if;

  select coalesce((raw_app_meta_data->>'is_guest')::boolean, is_anonymous, false)
  into v_is_guest
  from auth.users
  where id = v_uid;

  if v_is_guest is true then
    delete from auth.users where id = v_uid;
    return true;
  end if;

  return false;
end;
$$;

create or replace function public.cleanup_guest_user(p_user_id uuid)
returns boolean
language plpgsql
security definer
set search_path = public, auth
as $$
declare
  v_is_guest boolean;
begin
  select coalesce((raw_app_meta_data->>'is_guest')::boolean, is_anonymous, false)
  into v_is_guest
  from auth.users
  where id = p_user_id;

  if v_is_guest is true then
    delete from auth.users where id = p_user_id;
    return true;
  end if;
  return false;
end;
$$;

grant execute on function public.resolve_space_invite(text) to anon, authenticated;
grant execute on function public.join_space_via_invite(text) to authenticated;
grant execute on function public.provision_guest_account(text, text, jsonb, text, text) to anon, authenticated;
grant execute on function public.delete_guest_account() to authenticated;
grant execute on function public.cleanup_guest_user(uuid) to anon, authenticated;


-- ==========================================================
-- 6. ROOMS & VOICE HUTS (Inside Spaces)
-- ==========================================================
create table if not exists public.rooms (
  id uuid default gen_random_uuid() primary key,
  space_id uuid references public.spaces(id) on delete cascade not null,
  name text not null,
  kind text not null default 'text', -- 'text', 'voice_hut', 'campfire', 'stage'
  topic text,
  capacity int not null default 0, -- 0 = unlimited
  position_x double precision not null default 0.0,
  position_y double precision not null default 0.0,
  radius double precision not null default 160.0, -- Spatial voice proximity threshold
  sort_order int not null default 0,
  created_at timestamptz default timezone('utc'::text, now()) not null
);

alter table public.rooms enable row level security;

create index if not exists idx_rooms_space_id on public.rooms(space_id, sort_order);

drop policy if exists "Rooms are viewable by space members or public spaces" on public.rooms;
create policy "Rooms are viewable by space members or public spaces" on public.rooms
  for select using (
    public.is_member_of_space(space_id)
    or exists (select 1 from public.spaces s where s.id = space_id and s.visibility = 'public')
  );

drop policy if exists "Space admins can create or edit rooms" on public.rooms;
create policy "Space admins can create or edit rooms" on public.rooms
  for all using (public.is_admin_of_space(space_id));

-- ==========================================================
-- 7. MESSAGES (Text chat with pagination indexes)
-- ==========================================================
create table if not exists public.messages (
  id uuid default gen_random_uuid() primary key,
  room_id text not null,
  space_id uuid references public.spaces(id) on delete cascade not null, -- Strategic denormalization for fast RLS
  sender_id uuid references public.profiles(id) on delete set null not null,
  content text not null,
  attachments jsonb not null default '[]'::jsonb,
  reply_to_id uuid references public.messages(id) on delete set null,
  is_edited boolean not null default false,
  is_pinned boolean not null default false,
  created_at timestamptz default timezone('utc'::text, now()) not null,
  updated_at timestamptz default timezone('utc'::text, now()) not null
);

alter table public.messages enable row level security;

-- High-performance composite indexes for instant chat history pagination
create index if not exists idx_messages_room_created on public.messages (room_id, created_at desc);
create index if not exists idx_messages_space_created on public.messages (space_id, created_at desc);

drop policy if exists "Members can read room messages" on public.messages;
create policy "Members can read room messages" on public.messages
  for select using (
    public.is_member_of_space(space_id)
    or exists (select 1 from public.spaces s where s.id = space_id and s.visibility = 'public')
  );

drop policy if exists "Members can insert room messages" on public.messages;
create policy "Members can insert room messages" on public.messages
  for insert with check (
    auth.uid() = sender_id
    and (
      public.is_member_of_space(space_id)
      or exists (select 1 from public.spaces s where s.id = space_id and s.visibility = 'public')
    )
  );

drop policy if exists "Senders can edit or delete their own messages" on public.messages;
create policy "Senders can edit or delete their own messages" on public.messages
  for update using (auth.uid() = sender_id);

drop policy if exists "Senders or admins can delete messages" on public.messages;
create policy "Senders or admins can delete messages" on public.messages
  for delete using (
    auth.uid() = sender_id
    or public.is_admin_of_space(space_id)
  );

-- Automatically purge messages older than 30 seconds
create or replace function public.purge_expired_messages()
returns trigger
language plpgsql
security definer
as $$
begin
  delete from public.messages
  where created_at < now() - interval '30 seconds';
  return new;
end;
$$;

drop trigger if exists trg_purge_expired_messages on public.messages;
create trigger trg_purge_expired_messages
after insert on public.messages
for each statement
execute function public.purge_expired_messages();

-- ==========================================================
-- 8. MESSAGE REACTIONS
-- ==========================================================
create table if not exists public.message_reactions (
  id uuid default gen_random_uuid() primary key,
  message_id uuid references public.messages(id) on delete cascade not null,
  user_id uuid references public.profiles(id) on delete cascade not null,
  emoji text not null,
  created_at timestamptz default timezone('utc'::text, now()) not null,
  unique(message_id, user_id, emoji)
);

alter table public.message_reactions enable row level security;

create index if not exists idx_reactions_message on public.message_reactions(message_id);

drop policy if exists "Reactions viewable by anyone who can view the message" on public.message_reactions;
create policy "Reactions viewable by anyone who can view the message" on public.message_reactions
  for select using (true);

drop policy if exists "Users can toggle their own reactions" on public.message_reactions;
create policy "Users can toggle their own reactions" on public.message_reactions
  for insert with check (auth.uid() = user_id);

drop policy if exists "Users can remove their own reactions" on public.message_reactions;
create policy "Users can remove their own reactions" on public.message_reactions
  for delete using (auth.uid() = user_id);

-- ==========================================================
-- 9. BUDDY CHAT & DIRECT MESSAGING (1-on-1 Mini Chat Window)
-- ==========================================================
create table if not exists public.buddy_conversations (
  id uuid default gen_random_uuid() primary key,
  user_one uuid references public.profiles(id) on delete cascade not null,
  user_two uuid references public.profiles(id) on delete cascade not null,
  last_message_at timestamptz default timezone('utc'::text, now()) not null,
  last_preview text,
  created_at timestamptz default timezone('utc'::text, now()) not null,
  unique(user_one, user_two),
  check (user_one < user_two) -- Enforces canonical ordering
);

alter table public.buddy_conversations enable row level security;

create index if not exists idx_buddy_conv_u1 on public.buddy_conversations(user_one, last_message_at desc);
create index if not exists idx_buddy_conv_u2 on public.buddy_conversations(user_two, last_message_at desc);

drop policy if exists "Participants can view their buddy conversations" on public.buddy_conversations;
create policy "Participants can view their buddy conversations" on public.buddy_conversations
  for select using (auth.uid() in (user_one, user_two));

drop policy if exists "Participants can create buddy conversations" on public.buddy_conversations;
create policy "Participants can create buddy conversations" on public.buddy_conversations
  for insert with check (auth.uid() in (user_one, user_two));

create table if not exists public.direct_messages (
  id uuid default gen_random_uuid() primary key,
  conversation_id uuid references public.buddy_conversations(id) on delete cascade not null,
  sender_id uuid references public.profiles(id) on delete cascade not null,
  content text not null,
  is_read boolean not null default false,
  created_at timestamptz default timezone('utc'::text, now()) not null
);

alter table public.direct_messages enable row level security;

create index if not exists idx_dm_conv_created on public.direct_messages(conversation_id, created_at desc);
create index if not exists idx_dm_unread on public.direct_messages(conversation_id, is_read) where is_read = false;

drop policy if exists "Participants can view direct messages" on public.direct_messages;
create policy "Participants can view direct messages" on public.direct_messages
  for select using (
    exists (
      select 1 from public.buddy_conversations c
      where c.id = conversation_id and auth.uid() in (c.user_one, c.user_two)
    )
  );

drop policy if exists "Participants can send direct messages" on public.direct_messages;
create policy "Participants can send direct messages" on public.direct_messages
  for insert with check (
    auth.uid() = sender_id
    and exists (
      select 1 from public.buddy_conversations c
      where c.id = conversation_id and auth.uid() in (c.user_one, c.user_two)
    )
  );

-- ==========================================================
-- 10. INTERACTIVE 2D WORLD OBJECTS (Furniture, Campfires, Boards)
-- ==========================================================
create table if not exists public.world_objects (
  id uuid default gen_random_uuid() primary key,
  space_id uuid references public.spaces(id) on delete cascade not null,
  object_type text not null, -- 'table', 'chair', 'campfire', 'whiteboard', 'arcade', 'plant'
  x double precision not null,
  y double precision not null,
  rotation int not null default 0,
  properties jsonb not null default '{}'::jsonb,
  placed_by uuid references public.profiles(id) on delete set null,
  created_at timestamptz default timezone('utc'::text, now()) not null
);

alter table public.world_objects enable row level security;

create index if not exists idx_world_objects_space on public.world_objects(space_id);

drop policy if exists "World objects are viewable by space viewers" on public.world_objects;
create policy "World objects are viewable by space viewers" on public.world_objects
  for select using (
    public.is_member_of_space(space_id)
    or exists (select 1 from public.spaces s where s.id = space_id and s.visibility = 'public')
  );

drop policy if exists "Space admins can place or edit world objects" on public.world_objects;
create policy "Space admins can place or edit world objects" on public.world_objects
  for all using (public.is_admin_of_space(space_id));

-- ==========================================================
-- 11. SUPABASE REALTIME PUBLICATION SETUP (STRICTLY CAUTIOUS)
-- ==========================================================
-- CRITICAL SCALING RULE FOR 10,000+ CONCURRENT USERS:
-- DO NOT add high-frequency tables (coordinates, avatars, presence ticks, audio stats)
-- to supabase_realtime. Doing so floods Postgres WAL and crashes replication.
--
-- Player movement & spatial voice presence MUST run through Supabase Realtime
-- Broadcast & Presence channels in client memory without writing to database tables.
--
-- Only durable chat tables that require immediate multi-client delivery are added:
-- - public.messages
-- - public.direct_messages
-- ==========================================================

do $$
begin
  -- Idempotently add messages to Realtime publication
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'messages'
  ) then
    alter publication supabase_realtime add table public.messages;
  end if;

  -- Idempotently add direct_messages to Realtime publication
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'direct_messages'
  ) then
    alter publication supabase_realtime add table public.direct_messages;
  end if;
end $$;

-- Keep DEFAULT replica identity for messages to minimize WAL bloat
alter table public.messages replica identity default;
alter table public.direct_messages replica identity default;

-- ==========================================================
-- 12. INITIAL SEED WORLD (Main Headquarters)
-- ==========================================================
insert into public.spaces (name, slug, description, category, visibility)
values (
  'Main Headquarters',
  'main-hq',
  'TeemChat''s free public hangout. Explore the village, woods, campfire and Crystal Bay beach, and talk to anyone nearby with proximity voice.',
  'Gaming',
  'public'
)
on conflict (slug) do nothing;

insert into public.worlds (name, slug, description, visibility)
values (
  'Main Headquarters',
  'main-hq',
  'TeemChat''s free public hangout. Explore the village, woods, campfire and Crystal Bay beach, and talk to anyone nearby with proximity voice.',
  'public'
)
on conflict (slug) do nothing;

-- ==========================================================
-- 13. AI COMPANIONS & USER TIERS (Learned Knowledge & Personality)
-- ==========================================================
alter table public.profiles add column if not exists tier text not null default 'free';
alter table public.profiles add column if not exists is_paid boolean not null default false;
alter table public.profiles add column if not exists has_ai_companion boolean not null default false;

create table if not exists public.ai_companions (
  id uuid default gen_random_uuid() primary key,
  user_id uuid references public.profiles(id) on delete cascade unique not null,
  name text not null default 'Pixel Companion',
  persona text not null default 'A friendly, insightful AI companion who travels the virtual world with you and learns your style.',
  companion_type text not null default 'robot', -- 'robot', 'cyber_cat', 'retro_dog', 'mystic_wisp'
  avatar_style text not null default 'bot_blue',
  learned_context jsonb not null default '{"interests": [], "personality_traits": [], "memories": []}'::jsonb,
  is_active boolean not null default true,
  created_at timestamptz default timezone('utc'::text, now()) not null,
  updated_at timestamptz default timezone('utc'::text, now()) not null
);

alter table public.ai_companions enable row level security;

drop policy if exists "Users can view their own companion" on public.ai_companions;
create policy "Users can view their own companion" on public.ai_companions
  for select using (auth.uid() = user_id);

drop policy if exists "Users can insert their own companion" on public.ai_companions;
create policy "Users can insert their own companion" on public.ai_companions
  for insert with check (auth.uid() = user_id);

drop policy if exists "Users can update their own companion" on public.ai_companions;
create policy "Users can update their own companion" on public.ai_companions
  for update using (auth.uid() = user_id);

drop policy if exists "Users can delete their own companion" on public.ai_companions;
create policy "Users can delete their own companion" on public.ai_companions
  for delete using (auth.uid() = user_id);

create table if not exists public.companion_memories (
  id uuid default gen_random_uuid() primary key,
  companion_id uuid references public.ai_companions(id) on delete cascade not null,
  user_id uuid references public.profiles(id) on delete cascade not null,
  memory_key text not null,
  memory_value text not null,
  category text not null default 'general',
  created_at timestamptz default timezone('utc'::text, now()) not null
);

alter table public.companion_memories enable row level security;

drop policy if exists "Users can view their companion memories" on public.companion_memories;
create policy "Users can view their companion memories" on public.companion_memories
  for select using (auth.uid() = user_id);

drop policy if exists "Users can insert their companion memories" on public.companion_memories;
create policy "Users can insert their companion memories" on public.companion_memories
  for insert with check (auth.uid() = user_id);

drop policy if exists "Users can update their companion memories" on public.companion_memories;
create policy "Users can update their companion memories" on public.companion_memories
  for update using (auth.uid() = user_id);

drop policy if exists "Users can delete their companion memories" on public.companion_memories;
create policy "Users can delete their companion memories" on public.companion_memories
  for delete using (auth.uid() = user_id);

create table if not exists public.companion_messages (
  id uuid default gen_random_uuid() primary key,
  companion_id uuid references public.ai_companions(id) on delete cascade not null,
  user_id uuid references public.profiles(id) on delete cascade not null,
  role text not null check (role in ('user', 'assistant', 'system')),
  content text not null,
  created_at timestamptz default timezone('utc'::text, now()) not null
);

alter table public.companion_messages enable row level security;

drop policy if exists "Users can view their companion chat history" on public.companion_messages;
create policy "Users can view their companion chat history" on public.companion_messages
  for select using (auth.uid() = user_id);

drop policy if exists "Users can insert companion chat history" on public.companion_messages;
create policy "Users can insert companion chat history" on public.companion_messages
  for insert with check (auth.uid() = user_id);

drop policy if exists "Users can delete companion chat history" on public.companion_messages;
create policy "Users can delete companion chat history" on public.companion_messages
  for delete using (auth.uid() = user_id);

create index if not exists idx_companion_user on public.ai_companions(user_id);
create index if not exists idx_companion_memories_user on public.companion_memories(user_id);
create index if not exists idx_companion_messages_comp on public.companion_messages(companion_id, created_at asc);

-- ==========================================================
-- 14. RAG (RETRIEVAL-AUGMENTED GENERATION) FOR AI COMPANION
-- ==========================================================
-- Upgrades companion_memories to use pgvector for semantic
-- similarity search — the core of the RAG pipeline.
-- Embeddings are generated by Gemini text-embedding-004 (768-dim).
-- ==========================================================

-- Enable pgvector extension
create extension if not exists vector;

-- Add vector embedding column (768-dim for Gemini text-embedding-004)
alter table public.companion_memories
  add column if not exists embedding vector(768);

-- Add importance score for weighted retrieval ranking
alter table public.companion_memories
  add column if not exists importance_score float not null default 0.5;

-- Add updated_at for staleness tracking
alter table public.companion_memories
  add column if not exists updated_at timestamptz default timezone('utc'::text, now()) not null;

-- HNSW index for fast approximate nearest-neighbor cosine search
-- HNSW preferred over IVFFlat for < 1M rows; no training required
create index if not exists idx_companion_memories_embedding
  on public.companion_memories
  using hnsw (embedding vector_cosine_ops)
  with (m = 16, ef_construction = 64);

-- Composite index for per-companion ordered lookup
create index if not exists idx_companion_memories_companion_created
  on public.companion_memories (companion_id, created_at desc);

-- RPC: Semantic similarity search (primary RAG retrieval path)
-- Called by Flutter client with query embedding to find relevant memories
create or replace function public.match_companion_memories(
  p_companion_id uuid,
  p_query_embedding vector(768),
  p_match_count int default 6,
  p_min_similarity float default 0.65
)
returns table (
  id uuid,
  memory_key text,
  memory_value text,
  category text,
  importance_score float,
  similarity float,
  created_at timestamptz
)
language sql
stable
security definer
set search_path = public
as $$
  select
    cm.id,
    cm.memory_key,
    cm.memory_value,
    cm.category,
    cm.importance_score,
    1 - (cm.embedding <=> p_query_embedding) as similarity,
    cm.created_at
  from public.companion_memories cm
  where
    cm.companion_id = p_companion_id
    and cm.embedding is not null
    and 1 - (cm.embedding <=> p_query_embedding) >= p_min_similarity
  order by cm.embedding <=> p_query_embedding
  limit p_match_count;
$$;

-- RPC: Fallback — fetch most important recent memories (cold start / no embedding)
create or replace function public.get_recent_companion_memories(
  p_companion_id uuid,
  p_limit int default 10
)
returns table (
  id uuid,
  memory_key text,
  memory_value text,
  category text,
  importance_score float,
  created_at timestamptz
)
language sql
stable
security definer
set search_path = public
as $$
  select
    id,
    memory_key,
    memory_value,
    category,
    importance_score,
    created_at
  from public.companion_memories
  where companion_id = p_companion_id
  order by importance_score desc, created_at desc
  limit p_limit;
$$;

-- ==========================================================
-- 10. SPACE PLAYLISTS & SOUND TRIPPING TRACKS
-- ==========================================================
create table if not exists public.space_playlists (
  id uuid default gen_random_uuid() primary key,
  space_id uuid references public.spaces(id) on delete cascade not null,
  created_by uuid references public.profiles(id) on delete set null,
  title text not null,
  artist text default 'Custom Upload',
  audio_url text not null,
  duration_seconds int default 0,
  order_index int default 0,
  is_active boolean default true,
  created_at timestamptz default timezone('utc'::text, now()) not null
);

alter table public.space_playlists enable row level security;

drop policy if exists "Playlists are viewable by everyone" on public.space_playlists;
create policy "Playlists are viewable by everyone" on public.space_playlists
  for select using (true);

drop policy if exists "Authenticated users can insert playlist tracks" on public.space_playlists;
create policy "Authenticated users can insert playlist tracks" on public.space_playlists
  for insert with check (auth.uid() is not null);

drop policy if exists "Creators or space owners can delete playlist tracks" on public.space_playlists;
create policy "Creators or space owners can delete playlist tracks" on public.space_playlists
  for delete using (auth.uid() = created_by or auth.uid() in (select owner_id from public.spaces where id = space_id));

-- ==========================================================
-- 15. AI COMPANION DAILY USAGE LIMITS & QUOTAS
-- ==========================================================
create table if not exists public.ai_usage (
  id uuid default gen_random_uuid() primary key,
  user_id uuid references public.profiles(id) on delete cascade not null,
  usage_date date not null default (current_timestamp at time zone 'utc')::date,
  message_count int not null default 0,
  max_daily_messages int not null default 50,
  created_at timestamptz default timezone('utc'::text, now()) not null,
  updated_at timestamptz default timezone('utc'::text, now()) not null,
  unique (user_id, usage_date)
);

create index if not exists idx_ai_usage_user_date on public.ai_usage(user_id, usage_date);

alter table public.ai_usage enable row level security;

drop policy if exists "Users can view their own ai usage" on public.ai_usage;
create policy "Users can view their own ai usage" on public.ai_usage
  for select using (auth.uid() = user_id);

do $$
begin
  if not exists (
    select 1 from pg_publication_tables 
    where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'ai_usage'
  ) then
    alter publication supabase_realtime add table public.ai_usage;
  end if;
end $$;

create or replace function public.get_ai_usage_status(
  p_daily_limit int default 50
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user_id uuid := auth.uid();
  v_today date := (current_timestamp at time zone 'utc')::date;
  v_count int := 0;
  v_resets_at timestamptz := (v_today + interval '1 day') at time zone 'utc';
begin
  if v_user_id is null then
    return jsonb_build_object('allowed', false, 'remaining', 0, 'error', 'unauthorized');
  end if;

  select coalesce(message_count, 0) into v_count
  from public.ai_usage
  where user_id = v_user_id and usage_date = v_today;

  return jsonb_build_object(
    'allowed', (coalesce(v_count, 0) < p_daily_limit),
    'current_count', coalesce(v_count, 0),
    'daily_limit', p_daily_limit,
    'remaining', greatest(0, p_daily_limit - coalesce(v_count, 0)),
    'resets_at', v_resets_at
  );
end;
$$;

create or replace function public.check_and_increment_ai_usage(
  p_daily_limit int default 50
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user_id uuid := auth.uid();
  v_today date := (current_timestamp at time zone 'utc')::date;
  v_current_count int;
  v_resets_at timestamptz := (v_today + interval '1 day') at time zone 'utc';
  v_is_paid boolean := false;
  v_effective_limit int;
begin
  if v_user_id is null then
    return jsonb_build_object('allowed', false, 'remaining', 0, 'error', 'unauthorized');
  end if;

  -- Look up user subscription status
  select coalesce(is_paid, false) into v_is_paid
  from public.profiles
  where id = v_user_id;

  -- Free accounts receive 5 trial AI messages; paid accounts receive p_daily_limit (default 50)
  if v_is_paid then
    v_effective_limit := coalesce(p_daily_limit, 50);
  else
    v_effective_limit := 5;
  end if;

  insert into public.ai_usage (user_id, usage_date, message_count, max_daily_messages)
  values (v_user_id, v_today, 0, v_effective_limit)
  on conflict (user_id, usage_date) do nothing;

  select message_count into v_current_count
  from public.ai_usage
  where user_id = v_user_id and usage_date = v_today
  for update;

  if v_current_count >= v_effective_limit then
    return jsonb_build_object(
      'allowed', false,
      'current_count', v_current_count,
      'daily_limit', v_effective_limit,
      'remaining', 0,
      'is_trial', not v_is_paid,
      'resets_at', v_resets_at
    );
  end if;

  update public.ai_usage
  set message_count = message_count + 1,
      updated_at = timezone('utc'::text, now())
  where user_id = v_user_id and usage_date = v_today;

  return jsonb_build_object(
    'allowed', true,
    'current_count', v_current_count + 1,
    'daily_limit', v_effective_limit,
    'remaining', v_effective_limit - (v_current_count + 1),
    'is_trial', not v_is_paid,
    'resets_at', v_resets_at
  );
end;
$$;

-- ==========================================================
-- 23. STRIPE SUBSCRIPTIONS & UNLIMITED AI ADD-ON
-- ==========================================================
create table if not exists public.user_subscriptions (
  id uuid default gen_random_uuid() primary key,
  user_id uuid references public.profiles(id) on delete cascade unique not null,
  stripe_customer_id text,
  stripe_subscription_id text,
  plan_id text not null default 'ai_unlimited_monthly',
  status text not null default 'active', -- 'active', 'trialing', 'past_due', 'canceled'
  has_ai_unlimited boolean not null default true,
  current_period_start timestamptz,
  current_period_end timestamptz,
  cancel_at_period_end boolean default false,
  metadata jsonb default '{}'::jsonb,
  created_at timestamptz default timezone('utc'::text, now()) not null,
  updated_at timestamptz default timezone('utc'::text, now()) not null
);

create index if not exists idx_user_subscriptions_user_id on public.user_subscriptions(user_id);
create index if not exists idx_user_subscriptions_stripe_cust on public.user_subscriptions(stripe_customer_id);
create index if not exists idx_user_subscriptions_stripe_sub on public.user_subscriptions(stripe_subscription_id);

alter table public.user_subscriptions enable row level security;

drop policy if exists "Users can view their own subscription" on public.user_subscriptions;
create policy "Users can view their own subscription" on public.user_subscriptions
  for select using (auth.uid() = user_id);

drop policy if exists "Service role can manage all subscriptions" on public.user_subscriptions;
create policy "Service role can manage all subscriptions" on public.user_subscriptions
  for all using (auth.role() = 'service_role');

do $$
begin
  if not exists (
    select 1 from pg_publication_tables 
    where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'user_subscriptions'
  ) then
    alter publication supabase_realtime add table public.user_subscriptions;
  end if;
end $$;

-- ==========================================================
-- 24. DASHBOARD SOCIAL HUB: FRIENDSHIPS, REQUESTS, GROUP CHATS
-- ==========================================================

-- Friendships (accepted friends between two users)
create table if not exists public.friendships (
  id uuid default gen_random_uuid() primary key,
  user_one uuid references public.profiles(id) on delete cascade not null,
  user_two uuid references public.profiles(id) on delete cascade not null,
  created_at timestamptz default timezone('utc'::text, now()) not null,
  check (user_one < user_two),
  unique(user_one, user_two)
);

alter table public.friendships enable row level security;
create index if not exists idx_friendships_user_one on public.friendships(user_one);
create index if not exists idx_friendships_user_two on public.friendships(user_two);

drop policy if exists "Users can view their friendships" on public.friendships;
create policy "Users can view their friendships" on public.friendships
  for select using (auth.uid() in (user_one, user_two));

drop policy if exists "Users can insert friendships" on public.friendships;
create policy "Users can insert friendships" on public.friendships
  for insert with check (auth.uid() in (user_one, user_two));

drop policy if exists "Users can delete their friendships" on public.friendships;
create policy "Users can delete their friendships" on public.friendships
  for delete using (auth.uid() in (user_one, user_two));

-- Friend Requests
create table if not exists public.friend_requests (
  id uuid default gen_random_uuid() primary key,
  sender_id uuid references public.profiles(id) on delete cascade not null,
  receiver_id uuid references public.profiles(id) on delete cascade not null,
  status text not null default 'pending', -- 'pending', 'accepted', 'declined'
  created_at timestamptz default timezone('utc'::text, now()) not null,
  updated_at timestamptz default timezone('utc'::text, now()) not null,
  check (sender_id <> receiver_id),
  unique(sender_id, receiver_id)
);

alter table public.friend_requests enable row level security;
create index if not exists idx_friend_req_receiver on public.friend_requests(receiver_id, status);
create index if not exists idx_friend_req_sender on public.friend_requests(sender_id, status);

drop policy if exists "Users can view their own friend requests" on public.friend_requests;
create policy "Users can view their own friend requests" on public.friend_requests
  for select using (auth.uid() in (sender_id, receiver_id));

drop policy if exists "Users can send friend requests" on public.friend_requests;
create policy "Users can send friend requests" on public.friend_requests
  for insert with check (auth.uid() = sender_id);

drop policy if exists "Receivers or senders can update request status" on public.friend_requests;
create policy "Receivers or senders can update request status" on public.friend_requests
  for update using (auth.uid() in (sender_id, receiver_id));

drop policy if exists "Users can delete friend requests" on public.friend_requests;
create policy "Users can delete friend requests" on public.friend_requests
  for delete using (auth.uid() in (sender_id, receiver_id));

-- Group Squad Conversations
create table if not exists public.group_conversations (
  id uuid default gen_random_uuid() primary key,
  name text not null,
  icon text not null default '👾',
  created_by uuid references public.profiles(id) on delete set null,
  last_message_at timestamptz default timezone('utc'::text, now()) not null,
  last_preview text,
  created_at timestamptz default timezone('utc'::text, now()) not null
);

alter table public.group_conversations enable row level security;

create table if not exists public.group_conversation_members (
  id uuid default gen_random_uuid() primary key,
  conversation_id uuid references public.group_conversations(id) on delete cascade not null,
  user_id uuid references public.profiles(id) on delete cascade not null,
  role text not null default 'member', -- 'owner', 'admin', 'member'
  joined_at timestamptz default timezone('utc'::text, now()) not null,
  last_read_at timestamptz default timezone('utc'::text, now()) not null,
  unique(conversation_id, user_id)
);

alter table public.group_conversation_members enable row level security;
create index if not exists idx_group_members_user on public.group_conversation_members(user_id);
create index if not exists idx_group_members_conv on public.group_conversation_members(conversation_id);

create or replace function public.is_member_of_group(_conversation_id uuid)
returns boolean
language sql
stable security definer
set search_path = public
as $$
  select exists (
    select 1 from public.group_conversation_members
    where conversation_id = _conversation_id and user_id = auth.uid()
  );
$$;

drop policy if exists "Members can view their group conversations" on public.group_conversations;
create policy "Members can view their group conversations" on public.group_conversations
  for select using (public.is_member_of_group(id));

drop policy if exists "Authenticated users can create group conversations" on public.group_conversations;
create policy "Authenticated users can create group conversations" on public.group_conversations
  for insert with check (auth.role() = 'authenticated');

drop policy if exists "Members can view group members" on public.group_conversation_members;
create policy "Members can view group members" on public.group_conversation_members
  for select using (public.is_member_of_group(conversation_id));

drop policy if exists "Users can add group members or join" on public.group_conversation_members;
create policy "Users can add group members or join" on public.group_conversation_members
  for insert with check (
    auth.uid() = user_id or public.is_member_of_group(conversation_id) or auth.role() = 'authenticated'
  );

drop policy if exists "Members can leave or owners can remove members" on public.group_conversation_members;
create policy "Members can leave or owners can remove members" on public.group_conversation_members
  for delete using (auth.uid() = user_id or public.is_member_of_group(conversation_id));

-- Group Messages
create table if not exists public.group_messages (
  id uuid default gen_random_uuid() primary key,
  conversation_id uuid references public.group_conversations(id) on delete cascade not null,
  sender_id uuid references public.profiles(id) on delete cascade not null,
  content text not null,
  created_at timestamptz default timezone('utc'::text, now()) not null
);

alter table public.group_messages enable row level security;
create index if not exists idx_group_messages_conv_created on public.group_messages(conversation_id, created_at desc);

drop policy if exists "Members can view group messages" on public.group_messages;
create policy "Members can view group messages" on public.group_messages
  for select using (public.is_member_of_group(conversation_id));

drop policy if exists "Members can insert group messages" on public.group_messages;
create policy "Members can insert group messages" on public.group_messages
  for insert with check (
    auth.uid() = sender_id and public.is_member_of_group(conversation_id)
  );

-- Atomic Accept Friend Request RPC
create or replace function public.accept_friend_request(p_request_id uuid)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  v_req public.friend_requests;
  v_u1 uuid;
  v_u2 uuid;
begin
  select * into v_req from public.friend_requests where id = p_request_id and receiver_id = auth.uid();
  if v_req.id is null then
    return false;
  end if;

  update public.friend_requests
  set status = 'accepted', updated_at = now()
  where id = p_request_id;

  if v_req.sender_id < v_req.receiver_id then
    v_u1 := v_req.sender_id;
    v_u2 := v_req.receiver_id;
  else
    v_u1 := v_req.receiver_id;
    v_u2 := v_req.sender_id;
  end if;

  insert into public.friendships(user_one, user_two)
  values (v_u1, v_u2)
  on conflict (user_one, user_two) do nothing;

  return true;
end;
$$;

grant execute on function public.accept_friend_request(uuid) to authenticated;

-- Realtime Publication for Social Hub
do $$
begin
  if not exists (
    select 1 from pg_publication_tables 
    where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'friend_requests'
  ) then
    alter publication supabase_realtime add table public.friend_requests;
  end if;

  if not exists (
    select 1 from pg_publication_tables 
    where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'group_conversations'
  ) then
    alter publication supabase_realtime add table public.group_conversations;
  end if;

  if not exists (
    select 1 from pg_publication_tables 
    where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'group_messages'
  ) then
    alter publication supabase_realtime add table public.group_messages;
  end if;
end $$;

-- ==========================================================
-- 25. 3NF NORMALIZED ENTERPRISE TABLES & SECURITY HARDENING
-- ==========================================================

-- User Preferences (Multi-device settings)
create table if not exists public.user_preferences (
  user_id uuid references public.profiles(id) on delete cascade primary key,
  theme text not null default 'system' check (theme in ('light', 'dark', 'system')),
  master_volume float not null default 1.0,
  sfx_volume float not null default 0.8,
  sfx_enabled boolean not null default true,
  mic_device_id text,
  camera_device_id text,
  speaker_device_id text,
  noise_cancellation_enabled boolean not null default true,
  notifications_enabled boolean not null default true,
  keybindings jsonb not null default '{}'::jsonb,
  updated_at timestamptz default timezone('utc'::text, now()) not null
);
alter table public.user_preferences enable row level security;

-- User Sessions & Audit
create table if not exists public.user_sessions (
  id uuid default gen_random_uuid() primary key,
  user_id uuid references public.profiles(id) on delete cascade not null,
  device_type text not null default 'desktop',
  user_agent text,
  ip_address inet,
  last_active_at timestamptz default timezone('utc'::text, now()) not null,
  created_at timestamptz default timezone('utc'::text, now()) not null
);
alter table public.user_sessions enable row level security;
create index if not exists idx_user_sessions_user_active on public.user_sessions(user_id, last_active_at desc);

-- Avatar Catalog Items & User Inventory
create table if not exists public.avatar_catalog_items (
  id uuid default gen_random_uuid() primary key,
  item_type text not null check (item_type in ('hair', 'accessory', 'skin', 'shirt', 'outfit', 'pet')),
  item_key text unique not null,
  display_name text not null,
  asset_svg text,
  rarity text not null default 'common' check (rarity in ('common', 'rare', 'epic', 'legendary')),
  required_tier text not null default 'free' check (required_tier in ('free', 'pro', 'studio')),
  is_active boolean not null default true,
  created_at timestamptz default timezone('utc'::text, now()) not null
);
alter table public.avatar_catalog_items enable row level security;

create table if not exists public.user_avatar_inventory (
  id uuid default gen_random_uuid() primary key,
  user_id uuid references public.profiles(id) on delete cascade not null,
  item_id uuid references public.avatar_catalog_items(id) on delete cascade not null,
  is_equipped boolean not null default false,
  acquired_at timestamptz default timezone('utc'::text, now()) not null,
  unique(user_id, item_id)
);
alter table public.user_avatar_inventory enable row level security;
create index if not exists idx_user_avatar_inv_user on public.user_avatar_inventory(user_id);
create index if not exists idx_user_avatar_inv_item on public.user_avatar_inventory(item_id);

-- Space Settings & Roles (RBAC)
create table if not exists public.space_settings (
  space_id uuid references public.spaces(id) on delete cascade primary key,
  default_spawn_x double precision not null default 600.0,
  default_spawn_y double precision not null default 400.0,
  allow_guest_chat boolean not null default true,
  allow_screen_share boolean not null default true,
  max_audio_bitrate int not null default 64000,
  background_music_volume double precision not null default 0.5,
  welcome_message text,
  updated_at timestamptz default timezone('utc'::text, now()) not null
);
alter table public.space_settings enable row level security;

create table if not exists public.space_roles (
  id uuid default gen_random_uuid() primary key,
  space_id uuid references public.spaces(id) on delete cascade not null,
  name text not null,
  color text not null default '#3b82f6',
  priority int not null default 0,
  is_default boolean not null default false,
  permissions jsonb not null default '{
    "can_invite": true,
    "can_kick": false,
    "can_ban": false,
    "can_manage_rooms": false,
    "can_broadcast_stage": false,
    "can_edit_world": false,
    "can_play_music": true
  }'::jsonb,
  created_at timestamptz default timezone('utc'::text, now()) not null
);
alter table public.space_roles enable row level security;
create index if not exists idx_space_roles_space_priority on public.space_roles(space_id, priority desc);

alter table public.space_members add column if not exists role_id uuid references public.space_roles(id) on delete set null;
create index if not exists idx_space_members_role_id on public.space_members(role_id);

-- Moderation: Bans, Mutes, Audit Logs & User Reports
create table if not exists public.space_bans (
  id uuid default gen_random_uuid() primary key,
  space_id uuid references public.spaces(id) on delete cascade not null,
  user_id uuid references public.profiles(id) on delete cascade not null,
  banned_by uuid references public.profiles(id) on delete set null,
  reason text,
  expires_at timestamptz,
  created_at timestamptz default timezone('utc'::text, now()) not null,
  unique(space_id, user_id)
);
alter table public.space_bans enable row level security;
create index if not exists idx_space_bans_lookup on public.space_bans(space_id, user_id);
create index if not exists idx_space_bans_banned_by on public.space_bans(banned_by);
create index if not exists idx_space_bans_user on public.space_bans(user_id);

create table if not exists public.space_mutes (
  id uuid default gen_random_uuid() primary key,
  space_id uuid references public.spaces(id) on delete cascade not null,
  user_id uuid references public.profiles(id) on delete cascade not null,
  muted_by uuid references public.profiles(id) on delete set null,
  mute_type text not null default 'all' check (mute_type in ('all', 'voice', 'chat')),
  reason text,
  expires_at timestamptz,
  created_at timestamptz default timezone('utc'::text, now()) not null,
  unique(space_id, user_id, mute_type)
);
alter table public.space_mutes enable row level security;
create index if not exists idx_space_mutes_lookup on public.space_mutes(space_id, user_id);
create index if not exists idx_space_mutes_muted_by on public.space_mutes(muted_by);
create index if not exists idx_space_mutes_user on public.space_mutes(user_id);

create table if not exists public.space_audit_logs (
  id uuid default gen_random_uuid() primary key,
  space_id uuid references public.spaces(id) on delete cascade not null,
  actor_id uuid references public.profiles(id) on delete set null,
  action text not null,
  target_type text,
  target_id text,
  details jsonb not null default '{}'::jsonb,
  created_at timestamptz default timezone('utc'::text, now()) not null
);
alter table public.space_audit_logs enable row level security;
create index if not exists idx_space_audit_space_created on public.space_audit_logs(space_id, created_at desc);
create index if not exists idx_space_audit_actor on public.space_audit_logs(actor_id);

create table if not exists public.user_reports (
  id uuid default gen_random_uuid() primary key,
  reporter_id uuid references public.profiles(id) on delete set null not null,
  reported_user_id uuid references public.profiles(id) on delete cascade not null,
  space_id uuid references public.spaces(id) on delete set null,
  room_id text,
  reason text not null,
  details text,
  status text not null default 'pending' check (status in ('pending', 'reviewing', 'resolved', 'dismissed')),
  resolved_by uuid references public.profiles(id) on delete set null,
  created_at timestamptz default timezone('utc'::text, now()) not null,
  updated_at timestamptz default timezone('utc'::text, now()) not null
);
alter table public.user_reports enable row level security;
create index if not exists idx_user_reports_reported on public.user_reports(reported_user_id);
create index if not exists idx_user_reports_reporter on public.user_reports(reporter_id);
create index if not exists idx_user_reports_status on public.user_reports(status);
create index if not exists idx_user_reports_resolved_by on public.user_reports(resolved_by);
create index if not exists idx_user_reports_space_id on public.user_reports(space_id);

-- Chat Attachments, Mentions & DM Attachments
create table if not exists public.message_attachments (
  id uuid default gen_random_uuid() primary key,
  message_id uuid references public.messages(id) on delete cascade not null,
  file_name text not null,
  file_url text not null,
  file_size_bytes bigint not null default 0,
  mime_type text not null default 'application/octet-stream',
  width int,
  height int,
  created_at timestamptz default timezone('utc'::text, now()) not null
);
alter table public.message_attachments enable row level security;
create index if not exists idx_message_attachments_msg on public.message_attachments(message_id);

create table if not exists public.message_mentions (
  id uuid default gen_random_uuid() primary key,
  message_id uuid references public.messages(id) on delete cascade not null,
  mentioned_user_id uuid references public.profiles(id) on delete cascade not null,
  is_read boolean not null default false,
  created_at timestamptz default timezone('utc'::text, now()) not null,
  unique(message_id, mentioned_user_id)
);
alter table public.message_mentions enable row level security;
create index if not exists idx_message_mentions_user_unread on public.message_mentions(mentioned_user_id, is_read);
create index if not exists idx_message_mentions_msg on public.message_mentions(message_id);

create table if not exists public.direct_message_attachments (
  id uuid default gen_random_uuid() primary key,
  direct_message_id uuid references public.direct_messages(id) on delete cascade not null,
  file_name text not null,
  file_url text not null,
  file_size_bytes bigint not null default 0,
  mime_type text not null default 'application/octet-stream',
  created_at timestamptz default timezone('utc'::text, now()) not null
);
alter table public.direct_message_attachments enable row level security;
create index if not exists idx_dm_attachments_msg on public.direct_message_attachments(direct_message_id);

-- User Blocks
create table if not exists public.user_blocks (
  id uuid default gen_random_uuid() primary key,
  blocker_id uuid references public.profiles(id) on delete cascade not null,
  blocked_user_id uuid references public.profiles(id) on delete cascade not null,
  created_at timestamptz default timezone('utc'::text, now()) not null,
  check (blocker_id <> blocked_user_id),
  unique(blocker_id, blocked_user_id)
);
alter table public.user_blocks enable row level security;
create index if not exists idx_user_blocks_blocker on public.user_blocks(blocker_id);
create index if not exists idx_user_blocks_blocked on public.user_blocks(blocked_user_id);

-- Call Sessions & Participants (LiveKit Integration)
create table if not exists public.call_sessions (
  id uuid default gen_random_uuid() primary key,
  room_name text unique not null,
  call_type text not null default 'dm' check (call_type in ('dm', 'group', 'space_room')),
  space_id uuid references public.spaces(id) on delete cascade,
  conversation_id uuid,
  started_by uuid references public.profiles(id) on delete set null not null,
  is_video boolean not null default false,
  status text not null default 'calling' check (status in ('calling', 'active', 'ended')),
  started_at timestamptz default timezone('utc'::text, now()) not null,
  ended_at timestamptz,
  duration_seconds int not null default 0
);
alter table public.call_sessions enable row level security;
create index if not exists idx_call_sessions_space on public.call_sessions(space_id);
create index if not exists idx_call_sessions_started_by on public.call_sessions(started_by);
create index if not exists idx_call_sessions_status on public.call_sessions(status);

create table if not exists public.call_participants (
  id uuid default gen_random_uuid() primary key,
  call_session_id uuid references public.call_sessions(id) on delete cascade not null,
  user_id uuid references public.profiles(id) on delete cascade not null,
  joined_at timestamptz default timezone('utc'::text, now()) not null,
  left_at timestamptz,
  duration_seconds int not null default 0,
  end_reason text default 'hung_up',
  unique(call_session_id, user_id)
);
alter table public.call_participants enable row level security;
create index if not exists idx_call_participants_session on public.call_participants(call_session_id);
create index if not exists idx_call_participants_user on public.call_participants(user_id);

-- Space Tilemaps & Whiteboards
create table if not exists public.space_tilemaps (
  id uuid default gen_random_uuid() primary key,
  space_id uuid references public.spaces(id) on delete cascade unique not null,
  map_width int not null default 40,
  map_height int not null default 30,
  tile_size int not null default 32,
  layers jsonb not null default '[]'::jsonb,
  collision_matrix jsonb not null default '[]'::jsonb,
  version int not null default 1,
  updated_at timestamptz default timezone('utc'::text, now()) not null
);
alter table public.space_tilemaps enable row level security;
create index if not exists idx_space_tilemaps_space on public.space_tilemaps(space_id);

create table if not exists public.whiteboard_sessions (
  id uuid default gen_random_uuid() primary key,
  world_object_id uuid references public.world_objects(id) on delete cascade unique not null,
  space_id uuid references public.spaces(id) on delete cascade not null,
  board_data jsonb not null default '{"elements": []}'::jsonb,
  version int not null default 1,
  last_edited_by uuid references public.profiles(id) on delete set null,
  updated_at timestamptz default timezone('utc'::text, now()) not null
);
alter table public.whiteboard_sessions enable row level security;
create index if not exists idx_whiteboard_space on public.whiteboard_sessions(space_id);
create index if not exists idx_whiteboard_editor on public.whiteboard_sessions(last_edited_by);

-- Playlist Tracks
create table if not exists public.playlist_tracks (
  id uuid default gen_random_uuid() primary key,
  playlist_id uuid references public.space_playlists(id) on delete cascade not null,
  title text not null,
  artist text default 'Custom Upload',
  audio_url text not null,
  duration_seconds int default 0,
  order_index int default 0,
  is_active boolean default true,
  created_by uuid references public.profiles(id) on delete set null,
  created_at timestamptz default timezone('utc'::text, now()) not null
);
alter table public.playlist_tracks enable row level security;
create index if not exists idx_playlist_tracks_playlist on public.playlist_tracks(playlist_id, order_index);
create index if not exists idx_playlist_tracks_created_by on public.playlist_tracks(created_by);

-- Billing Invoices
create table if not exists public.billing_invoices (
  id uuid default gen_random_uuid() primary key,
  user_id uuid references public.profiles(id) on delete cascade not null,
  stripe_invoice_id text unique,
  amount_cents int not null default 0,
  currency text not null default 'usd',
  status text not null default 'paid' check (status in ('paid', 'open', 'void', 'uncollectible')),
  invoice_pdf text,
  paid_at timestamptz,
  created_at timestamptz default timezone('utc'::text, now()) not null
);
alter table public.billing_invoices enable row level security;
create index if not exists idx_billing_invoices_user on public.billing_invoices(user_id);
create index if not exists idx_billing_invoices_stripe on public.billing_invoices(stripe_invoice_id);

-- Covering Indexes for Foreign Keys
create index if not exists idx_messages_sender_id on public.messages(sender_id);
create index if not exists idx_messages_reply_to_id on public.messages(reply_to_id);
create index if not exists idx_direct_messages_sender_id on public.direct_messages(sender_id);
create index if not exists idx_message_reactions_user_id on public.message_reactions(user_id);
create index if not exists idx_companion_messages_user_id on public.companion_messages(user_id);
create index if not exists idx_space_invites_created_by on public.space_invites(created_by);
create index if not exists idx_space_invites_space_id on public.space_invites(space_id);
create index if not exists idx_spaces_owner_id on public.spaces(owner_id);
create index if not exists idx_world_objects_placed_by on public.world_objects(placed_by);
create index if not exists idx_space_playlists_created_by on public.space_playlists(created_by);
create index if not exists idx_space_playlists_space_id on public.space_playlists(space_id);
create index if not exists idx_worlds_created_by on public.worlds(created_by);





-- ==========================================================
-- SECURITY HARDENING (2026-10-31)
-- 1. Billing columns on profiles can only be changed server-side.
-- 2. profiles.is_paid is derived from user_subscriptions (Stripe webhook).
-- 3. cleanup_guest_user is no longer callable by clients.
-- Idempotent: safe to re-run.
-- ==========================================================

-- 1. Guard billing columns against client writes.
-- Client requests run as 'anon' / 'authenticated'; triggers and SECURITY DEFINER
-- functions run as the owner, and the webhook runs as 'service_role'.
create or replace function public.guard_profile_billing_columns()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  if current_user not in ('anon', 'authenticated') then
    return new;
  end if;

  if tg_op = 'INSERT' then
    new.is_paid := false;
    new.tier := 'free';
    new.has_ai_companion := false;
  else
    new.is_paid := old.is_paid;
    new.tier := old.tier;
    new.has_ai_companion := old.has_ai_companion;
  end if;
  return new;
end;
$$;

drop trigger if exists guard_profile_billing_columns on public.profiles;
create trigger guard_profile_billing_columns
  before insert or update on public.profiles
  for each row execute function public.guard_profile_billing_columns();

-- 2. Keep profiles.is_paid in sync with the Stripe-managed subscription row.
create or replace function public.sync_profile_paid_status()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_active boolean;
begin
  if tg_op = 'DELETE' then
    update public.profiles set is_paid = false, tier = 'free' where id = old.user_id;
    return old;
  end if;

  v_active := new.status in ('active', 'trialing');
  update public.profiles
  set is_paid = v_active,
      tier = case when v_active then 'paid' else 'free' end
  where id = new.user_id;
  return new;
end;
$$;

drop trigger if exists sync_profile_paid_status on public.user_subscriptions;
create trigger sync_profile_paid_status
  after insert or update of status or delete on public.user_subscriptions
  for each row execute function public.sync_profile_paid_status();

-- Backfill: reset any self-granted paid flags to match real subscriptions.
update public.profiles p
set is_paid = exists (
      select 1 from public.user_subscriptions s
      where s.user_id = p.id and s.status in ('active', 'trialing')
    ),
    tier = case when exists (
      select 1 from public.user_subscriptions s
      where s.user_id = p.id and s.status in ('active', 'trialing')
    ) then 'paid' else 'free' end;

-- 3. Clients must not delete arbitrary guest accounts by id.
-- Guests remove themselves via delete_guest_account(); server code uses service_role.
revoke execute on function public.cleanup_guest_user(uuid) from public, anon, authenticated;

-- 4. Group membership: only the group's creator or an existing member may add rows.
-- (created_by covers the creator's initial batch insert, where is_member_of_group
-- cannot yet see the rows being inserted.)
drop policy if exists "Users can add group members or join" on public.group_conversation_members;
create policy "Users can add group members or join" on public.group_conversation_members
  for insert with check (
    public.is_member_of_group(conversation_id)
    or exists (
      select 1 from public.group_conversations g
      where g.id = conversation_id and g.created_by = auth.uid()
    )
  );

-- 5. Space membership: direct joins only for public spaces or the owner.
-- Private/unlisted spaces are joined through join_space_via_invite (SECURITY DEFINER).
drop policy if exists "Users can join public spaces or with invites" on public.space_members;
create policy "Users can join public spaces or with invites" on public.space_members
  for insert with check (
    auth.uid() = user_id
    and exists (
      select 1 from public.spaces s
      where s.id = space_id and (s.visibility = 'public' or s.owner_id = auth.uid())
    )
  );

-- Playlists no longer leak space ids of spaces the viewer cannot see.
drop policy if exists "Playlists are viewable by everyone" on public.space_playlists;
create policy "Playlists are viewable by everyone" on public.space_playlists
  for select using (exists (select 1 from public.spaces s where s.id = space_id));

-- 6. Space tier/capacity can only be raised server-side.
create or replace function public.guard_space_billing_columns()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  if current_user not in ('anon', 'authenticated') then
    return new;
  end if;

  if tg_op = 'INSERT' then
    new.tier := 'free';
    new.max_capacity := least(coalesce(new.max_capacity, 15), 50);
  else
    new.tier := old.tier;
    new.max_capacity := old.max_capacity;
  end if;
  return new;
end;
$$;

drop trigger if exists guard_space_billing_columns on public.spaces;
create trigger guard_space_billing_columns
  before insert or update on public.spaces
  for each row execute function public.guard_space_billing_columns();

-- ==========================================================
-- CRITICAL ACCESS FIXES (2026-11-02)
-- 1. Invite codes are no longer readable by everyone; lookups go through
--    resolve_space_invite (SECURITY DEFINER), which only returns the space.
-- 2. Companion memory RPCs only return memories of the caller's own companion,
--    and memories can only be written to a companion the caller owns.
-- 3. Friendships can only exist on top of an accepted friend request, and only
--    the receiver can change a request's status.
-- 4. Guest provisioning is throttled per client IP and globally, and its inputs
--    are bounded.
-- 5. The legacy 3-arg guest provisioner (unthrottled) is removed.
-- 6. accept_friend_request exists so accepting creates the friendship.
-- Idempotent: safe to re-run.
-- ==========================================================

-- 1. Space invites: only the space's members / owner can list its codes.
drop policy if exists "Anyone can inspect valid invite code" on public.space_invites;
drop policy if exists "Members can view space invites" on public.space_invites;
create policy "Members can view space invites" on public.space_invites
  for select using (
    public.is_member_of_space(space_id)
    or exists (select 1 from public.spaces s where s.id = space_id and s.owner_id = auth.uid())
  );

-- 2. Companion memories: scope the SECURITY DEFINER RPCs to the caller.
create or replace function public.match_companion_memories(
  p_companion_id uuid,
  p_query_embedding vector(768),
  p_match_count int default 6,
  p_min_similarity float default 0.65
)
returns table (
  id uuid,
  memory_key text,
  memory_value text,
  category text,
  importance_score float,
  similarity float,
  created_at timestamptz
)
language sql
stable
security definer
set search_path = public
as $$
  select
    cm.id,
    cm.memory_key,
    cm.memory_value,
    cm.category,
    cm.importance_score,
    1 - (cm.embedding <=> p_query_embedding) as similarity,
    cm.created_at
  from public.companion_memories cm
  join public.ai_companions c on c.id = cm.companion_id
  where
    cm.companion_id = p_companion_id
    and c.user_id = auth.uid()
    and cm.embedding is not null
    and 1 - (cm.embedding <=> p_query_embedding) >= p_min_similarity
  order by cm.embedding <=> p_query_embedding
  limit least(greatest(p_match_count, 0), 50);
$$;

create or replace function public.get_recent_companion_memories(
  p_companion_id uuid,
  p_limit int default 10
)
returns table (
  id uuid,
  memory_key text,
  memory_value text,
  category text,
  importance_score float,
  created_at timestamptz
)
language sql
stable
security definer
set search_path = public
as $$
  select
    cm.id,
    cm.memory_key,
    cm.memory_value,
    cm.category,
    cm.importance_score,
    cm.created_at
  from public.companion_memories cm
  join public.ai_companions c on c.id = cm.companion_id
  where cm.companion_id = p_companion_id
    and c.user_id = auth.uid()
  order by cm.importance_score desc, cm.created_at desc
  limit least(greatest(p_limit, 0), 50);
$$;

revoke execute on function public.match_companion_memories(uuid, vector, int, float) from public, anon;
revoke execute on function public.get_recent_companion_memories(uuid, int) from public, anon;
grant execute on function public.match_companion_memories(uuid, vector, int, float) to authenticated;
grant execute on function public.get_recent_companion_memories(uuid, int) to authenticated;

drop policy if exists "Users can insert their companion memories" on public.companion_memories;
create policy "Users can insert their companion memories" on public.companion_memories
  for insert with check (
    auth.uid() = user_id
    and exists (
      select 1 from public.ai_companions c
      where c.id = companion_id and c.user_id = auth.uid()
    )
  );

drop policy if exists "Users can update their companion memories" on public.companion_memories;
create policy "Users can update their companion memories" on public.companion_memories
  for update using (auth.uid() = user_id)
  with check (
    auth.uid() = user_id
    and exists (
      select 1 from public.ai_companions c
      where c.id = companion_id and c.user_id = auth.uid()
    )
  );

-- 3. Friendships require an accepted request (accept_friend_request inserts them
--    as SECURITY DEFINER, so this only blocks direct client inserts).
drop policy if exists "Users can insert friendships" on public.friendships;
create policy "Users can insert friendships" on public.friendships
  for insert with check (
    auth.uid() in (user_one, user_two)
    and exists (
      select 1 from public.friend_requests fr
      where fr.status = 'accepted'
        and (
          (fr.sender_id = user_one and fr.receiver_id = user_two)
          or (fr.sender_id = user_two and fr.receiver_id = user_one)
        )
    )
  );

-- Only the receiver answers a request; senders withdraw by deleting it.
drop policy if exists "Receivers or senders can update request status" on public.friend_requests;
drop policy if exists "Receivers can update request status" on public.friend_requests;
create policy "Receivers can update request status" on public.friend_requests
  for update using (auth.uid() = receiver_id)
  with check (auth.uid() = receiver_id);

-- Requests are always created as pending.
drop policy if exists "Users can send friend requests" on public.friend_requests;
create policy "Users can send friend requests" on public.friend_requests
  for insert with check (auth.uid() = sender_id and status = 'pending');

-- 4. Guest provisioning throttle.
-- RLS on with no policies: only SECURITY DEFINER functions can touch it.
create table if not exists public.guest_provision_log (
  id bigint generated always as identity primary key,
  client_ip text not null,
  country_code text default 'XX',
  guest_username text,
  session_id text,
  created_at timestamptz not null default now()
);
alter table public.guest_provision_log enable row level security;
create index if not exists idx_guest_provision_log_ip_created
  on public.guest_provision_log (client_ip, created_at desc);
create index if not exists idx_guest_provision_log_created
  on public.guest_provision_log (created_at desc);
create index if not exists idx_guest_provision_log_country
  on public.guest_provision_log (country_code);

create or replace function public.provision_guest_account(
  p_display_name text,
  p_password text,
  p_avatar_config jsonb default '{}'::jsonb,
  p_gender text default 'male',
  p_username text default null,
  p_country_code text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, auth, extensions
as $$
declare
  v_user_id uuid := gen_random_uuid();
  v_headers json;
  v_ip text;
  v_country text;
  v_base text;
  v_username text;
  v_display_name text;
  v_email text;
  v_encrypted_pw text;
  v_gender text;
  v_attempt int := 0;
begin
  -- Client IP as seen by the API gateway (Cloudflare sets cf-connecting-ip).
  v_headers := nullif(current_setting('request.headers', true), '')::json;
  v_ip := coalesce(
    nullif(v_headers->>'cf-connecting-ip', ''),
    nullif(v_headers->>'x-real-ip', ''),
    nullif(btrim(split_part(coalesce(v_headers->>'x-forwarded-for', ''), ',', 1)), ''),
    'unknown'
  );

  -- Country code from parameters, Cloudflare header, or Vercel header
  v_country := coalesce(
    nullif(upper(btrim(p_country_code)), ''),
    nullif(upper(btrim(v_headers->>'cf-ipcountry')), ''),
    nullif(upper(btrim(v_headers->>'x-vercel-ip-country')), ''),
    'XX'
  );
  if length(v_country) > 3 or v_country in ('T1', 'A1', 'A2') then
    v_country := 'XX';
  end if;

  -- Serialize throttle checks per IP so concurrent calls cannot overshoot.
  perform pg_advisory_xact_lock(hashtext('guest_provision:' || v_ip));

  if (select count(*) from public.guest_provision_log
      where client_ip = v_ip and created_at > now() - interval '15 minutes') >= 10 then
    raise exception 'Too many guest sessions from this network. Please try again later.'
      using errcode = 'P0429';
  end if;

  if (select count(*) from public.guest_provision_log
      where created_at > now() - interval '1 minute') >= 300 then
    raise exception 'Guest sign-ups are temporarily busy. Please try again shortly.'
      using errcode = 'P0429';
  end if;

  delete from public.guest_provision_log where created_at < now() - interval '1 day';
  insert into public.guest_provision_log (client_ip, country_code, guest_username, session_id)
  values (v_ip, v_country, coalesce(p_username, 'guest'), v_user_id::text);

  if p_password is null or length(p_password) < 12 or length(p_password) > 128 then
    raise exception 'Invalid guest credentials' using errcode = '22023';
  end if;

  v_gender := lower(coalesce(nullif(p_gender, ''), 'male'));
  if v_gender not in ('male', 'female') then
    v_gender := 'male';
  end if;

  v_display_name := left(coalesce(nullif(btrim(p_display_name), ''), 'Explorer'), 32);

  if p_avatar_config is null or jsonb_typeof(p_avatar_config) <> 'object'
     or length(p_avatar_config::text) > 4096 then
    p_avatar_config := '{}'::jsonb;
  end if;

  v_base := left(lower(regexp_replace(coalesce(p_username, ''), '[^a-zA-Z0-9_]', '', 'g')), 24);
  if length(v_base) < 3 then
    v_base := 'guest_' || floor(random() * 9000 + 1000)::int;
  end if;

  -- Pick a free username, retrying with fresh discriminators on collision.
  v_username := v_base;
  while exists (select 1 from public.profiles where username = v_username)
     or exists (select 1 from auth.users where email = v_username || '@guest.teemchat.local') loop
    v_attempt := v_attempt + 1;
    if v_attempt > 8 then
      v_username := 'guest_' || replace(gen_random_uuid()::text, '-', '');
      exit;
    end if;
    v_username := v_base || '_' || floor(random() * 90000 + 10000)::int;
  end loop;

  -- Update log with actual allocated guest username
  update public.guest_provision_log
  set guest_username = v_username
  where session_id = v_user_id::text;

  v_email := v_username || '@guest.teemchat.local';
  v_encrypted_pw := crypt(p_password, gen_salt('bf'));

  insert into auth.users (
    id, instance_id, aud, role, email, encrypted_password, email_confirmed_at,
    confirmation_token, recovery_token, email_change_token_new, email_change,
    phone, phone_change, phone_change_token, email_change_token_current,
    reauthentication_token, raw_app_meta_data, raw_user_meta_data, is_anonymous,
    created_at, updated_at
  ) values (
    v_user_id, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
    v_email, v_encrypted_pw, now(),
    '', '', '', '',
    null, '', '', '',
    '',
    jsonb_build_object('provider', 'email', 'providers', array['email'], 'is_guest', true),
    jsonb_build_object('display_name', v_display_name, 'username', v_username, 'is_guest', true, 'gender', v_gender, 'country_code', v_country),
    false,
    now(), now()
  );

  insert into auth.identities (
    id, user_id, identity_data, provider, provider_id, last_sign_in_at, created_at, updated_at
  ) values (
    gen_random_uuid(),
    v_user_id,
    jsonb_build_object('sub', v_user_id::text, 'email', v_email, 'email_verified', true, 'phone_verified', false),
    'email',
    v_user_id::text,
    now(), now(), now()
  );

  insert into public.profiles (
    id, username, display_name, gender, avatar_config, is_paid, tier, has_ai_companion, country_code, created_at, updated_at
  ) values (
    v_user_id, v_username, v_display_name, v_gender, p_avatar_config, false, 'free', false, v_country, now(), now()
  )
  on conflict (id) do update set
    username = excluded.username,
    display_name = excluded.display_name,
    avatar_config = excluded.avatar_config,
    gender = excluded.gender,
    country_code = coalesce(excluded.country_code, public.profiles.country_code);

  return jsonb_build_object(
    'user_id', v_user_id,
    'email', v_email,
    'username', v_username,
    'display_name', v_display_name,
    'gender', v_gender,
    'country_code', v_country
  );
end;
$$;

-- 5-argument backward-compatible wrapper
create or replace function public.provision_guest_account(
  p_display_name text,
  p_password text,
  p_avatar_config jsonb default '{}'::jsonb,
  p_gender text default 'male',
  p_username text default null
)
returns jsonb
language sql
security definer
set search_path = public, auth, extensions
as $$
  select public.provision_guest_account(p_display_name, p_password, p_avatar_config, p_gender, p_username, null);
$$;

grant execute on function public.provision_guest_account(text, text, jsonb, text, text, text) to anon, authenticated;
grant execute on function public.provision_guest_account(text, text, jsonb, text, text) to anon, authenticated;

-- 5. Remove the legacy 3-argument guest provisioner: it is still anon-callable on
--    older databases and would bypass the throttle above. The app uses the 5-arg form.
drop function if exists public.provision_guest_account(text, text, jsonb);
drop function if exists public.provision_guest_account(text, text, jsonb, text);

-- 6. Accepting a request creates the friendship server-side (friendships cannot be
--    inserted directly by clients). Only the receiver of a pending request can accept.
create or replace function public.accept_friend_request(p_request_id uuid)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  v_req public.friend_requests;
begin
  select * into v_req from public.friend_requests
  where id = p_request_id and receiver_id = auth.uid() and status in ('pending', 'accepted')
  for update;
  if v_req.id is null then
    return false;
  end if;

  update public.friend_requests
  set status = 'accepted', updated_at = now()
  where id = p_request_id;

  insert into public.friendships(user_one, user_two)
  values (least(v_req.sender_id, v_req.receiver_id), greatest(v_req.sender_id, v_req.receiver_id))
  on conflict (user_one, user_two) do nothing;

  return true;
end;
$$;

revoke execute on function public.accept_friend_request(uuid) from public, anon;
grant execute on function public.accept_friend_request(uuid) to authenticated;

-- ==========================================================
-- FRIENDSHIP BACKFILL & TRIGGER FUNCTION GRANTS (2026-11-02)
-- 1. Requests accepted while accept_friend_request was missing never got a
--    friendships row; create the missing ones.
-- 2. Trigger functions are not meant to be called over the API. EXECUTE is only
--    checked when a trigger is created, not when it fires, so revoking it is safe.
-- Idempotent: safe to re-run. Inserts only; nothing is deleted.
-- ==========================================================

-- 1. Backfill friendships for accepted requests.
insert into public.friendships (user_one, user_two)
select distinct least(fr.sender_id, fr.receiver_id), greatest(fr.sender_id, fr.receiver_id)
from public.friend_requests fr
where fr.status = 'accepted'
on conflict (user_one, user_two) do nothing;

-- 2. Trigger / event-trigger functions: no direct API access.
do $$
declare
  fn text;
begin
  foreach fn in array array[
    'public.handle_new_user()',
    'public.sync_profile_paid_status()',
    'public.sync_space_member_count()',
    'public.rls_auto_enable()'
  ] loop
    if to_regprocedure(fn) is not null then
      execute format('revoke execute on function %s from public, anon, authenticated', fn);
    end if;
  end loop;
end;
$$;

-- ==========================================================
-- GUEST ACCOUNT DELETION (2026-11-03)
-- 1. delete_guest_account() failed for any guest who had sent a chat message:
--    messages.sender_id (and user_reports.reporter_id, call_sessions.started_by)
--    are NOT NULL but ON DELETE SET NULL, so deleting the auth.users row raised
--    23502 and the guest (plus its friendships) stayed behind. purge_guest_user()
--    removes those rows and guest-owned spaces first, then deletes the auth user;
--    profiles, friendships, friend_requests, space_members etc. cascade.
-- 2. delete_guest_account() only deletes the caller, and only when the caller's
--    server-controlled app metadata marks it as a guest.
-- 3. cleanup_stale_guest_accounts() removes guests with no session activity for
--    a day. It is service_role-only and also runs (bounded, best effort) each
--    time a new guest is provisioned, since pg_cron is not installed.
-- Idempotent: safe to re-run. Applying it deletes nothing by itself; the stale
-- cleanup first runs on the next guest provisioning.
-- ==========================================================

-- 1. Internal purge helper: not callable over the API.
create or replace function public.purge_guest_user(p_user_id uuid)
returns boolean
language plpgsql
security definer
set search_path = public, auth
as $$
declare
  v_is_guest boolean;
begin
  if p_user_id is null then
    return false;
  end if;

  select coalesce((raw_app_meta_data->>'is_guest')::boolean, is_anonymous, false)
  into v_is_guest
  from auth.users
  where id = p_user_id;

  if v_is_guest is not true then
    return false;
  end if;

  -- Rows whose NOT NULL foreign key would otherwise block the delete.
  delete from public.messages where sender_id = p_user_id;
  delete from public.user_reports where reporter_id = p_user_id;
  delete from public.call_sessions where started_by = p_user_id;
  -- Guest spaces are temporary; don't leave them ownerless.
  delete from public.spaces where owner_id = p_user_id;

  delete from auth.users where id = p_user_id;
  return true;
end;
$$;

revoke execute on function public.purge_guest_user(uuid) from public, anon, authenticated;

-- 2. Self-service deletion on guest sign-out.
create or replace function public.delete_guest_account()
returns boolean
language plpgsql
security definer
set search_path = public, auth
as $$
begin
  if auth.uid() is null then
    return false;
  end if;
  return public.purge_guest_user(auth.uid());
end;
$$;

revoke execute on function public.delete_guest_account() from public, anon;
grant execute on function public.delete_guest_account() to authenticated;

-- 3. Abandoned guests: no session created or refreshed within p_max_idle.
create or replace function public.cleanup_stale_guest_accounts(
  p_max_idle interval default interval '24 hours',
  p_limit int default 50
)
returns int
language plpgsql
security definer
set search_path = public, auth
as $$
declare
  v_id uuid;
  v_count int := 0;
begin
  for v_id in
    select u.id
    from auth.users u
    where coalesce((u.raw_app_meta_data->>'is_guest')::boolean, u.is_anonymous, false)
      and greatest(
            u.created_at,
            coalesce(u.last_sign_in_at, u.created_at),
            coalesce((
              select max(coalesce(s.refreshed_at, s.updated_at, s.created_at))
              from auth.sessions s
              where s.user_id = u.id
            ), u.created_at)
          ) < now() - p_max_idle
    order by u.created_at
    limit greatest(p_limit, 0)
  loop
    if public.purge_guest_user(v_id) then
      v_count := v_count + 1;
    end if;
  end loop;
  return v_count;
end;
$$;

revoke execute on function public.cleanup_stale_guest_accounts(interval, int) from public, anon, authenticated;
grant execute on function public.cleanup_stale_guest_accounts(interval, int) to service_role;

-- Run a small cleanup batch whenever a guest is provisioned. Failures must
-- never block provisioning.
create or replace function public.cleanup_stale_guests_on_provision()
returns trigger
language plpgsql
security definer
set search_path = public, auth
as $$
begin
  begin
    perform public.cleanup_stale_guest_accounts(interval '24 hours', 20);
  exception when others then
    raise warning 'cleanup_stale_guest_accounts failed: %', sqlerrm;
  end;
  return null;
end;
$$;

revoke execute on function public.cleanup_stale_guests_on_provision() from public, anon, authenticated;

drop trigger if exists trg_cleanup_stale_guests on public.guest_provision_log;
create trigger trg_cleanup_stale_guests
  after insert on public.guest_provision_log
  for each statement execute function public.cleanup_stale_guests_on_provision();

-- 4. cleanup_guest_user(uuid) keeps its signature for server code, but now
--    shares the purge path so it no longer fails on chat history.
create or replace function public.cleanup_guest_user(p_user_id uuid)
returns boolean
language plpgsql
security definer
set search_path = public, auth
as $$
begin
  return public.purge_guest_user(p_user_id);
end;
$$;

revoke execute on function public.cleanup_guest_user(uuid) from public, anon, authenticated;

-- ==========================================================
-- LIVING AI COMPANION (2026-11-04)
-- Personality traits, mood, bond (relationship level), tour progress,
-- rolling session summaries with follow-up threads, and reminders.
-- Idempotent and non-destructive: safe to re-run, drops no data.
-- ==========================================================

-- 1. Companion personality / relationship columns
alter table public.ai_companions
  add column if not exists traits jsonb not null
    default '{"playful": 0.7, "curious": 0.7, "sassy": 0.3, "calm": 0.5}'::jsonb;
alter table public.ai_companions add column if not exists mood text not null default 'happy';
alter table public.ai_companions add column if not exists bond_xp int not null default 0;
alter table public.ai_companions add column if not exists last_bond_at timestamptz;
alter table public.ai_companions add column if not exists nickname_for_owner text;
alter table public.ai_companions add column if not exists last_seen_owner_at timestamptz;
alter table public.ai_companions add column if not exists tour_progress jsonb not null default '{}'::jsonb;

-- Bond XP is earned, not edited: client roles cannot change it directly.
-- award_companion_bond() (SECURITY DEFINER) is the only writer.
create or replace function public.guard_companion_bond_columns()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  if current_user not in ('anon', 'authenticated') then
    return new;
  end if;

  if tg_op = 'INSERT' then
    new.bond_xp := 0;
    new.last_bond_at := null;
  else
    new.bond_xp := old.bond_xp;
    new.last_bond_at := old.last_bond_at;
  end if;
  return new;
end;
$$;

drop trigger if exists guard_companion_bond_columns on public.ai_companions;
create trigger guard_companion_bond_columns
  before insert or update on public.ai_companions
  for each row execute function public.guard_companion_bond_columns();

-- Award bond XP to the caller's own companion. Capped per call and
-- throttled to once every 20 seconds so it cannot be farmed.
create or replace function public.award_companion_bond(p_xp int default 1)
returns int
language plpgsql
security definer
set search_path = public
as $$
declare
  v_xp int;
begin
  update public.ai_companions
     set bond_xp = bond_xp + least(greatest(coalesce(p_xp, 1), 0), 5),
         last_bond_at = now()
   where user_id = auth.uid()
     and (last_bond_at is null or last_bond_at < now() - interval '20 seconds')
  returning bond_xp into v_xp;

  if v_xp is null then
    select bond_xp into v_xp from public.ai_companions where user_id = auth.uid();
  end if;
  return coalesce(v_xp, 0);
end;
$$;

revoke execute on function public.award_companion_bond(int) from public, anon;
grant execute on function public.award_companion_bond(int) to authenticated;

-- 2. Memory bookkeeping (dedupe by key happens in the API, so existing
--    duplicate rows are left untouched — no unique index, no deletes)
alter table public.companion_memories add column if not exists confidence real not null default 0.7;
alter table public.companion_memories add column if not exists last_referenced_at timestamptz;
create index if not exists idx_companion_memories_companion_key
  on public.companion_memories (companion_id, memory_key);

-- 3. Chat history inserts must target a companion the caller owns
drop policy if exists "Users can insert companion chat history" on public.companion_messages;
create policy "Users can insert companion chat history" on public.companion_messages
  for insert with check (
    (select auth.uid()) = user_id
    and exists (
      select 1 from public.ai_companions c
      where c.id = companion_id and c.user_id = (select auth.uid())
    )
  );

-- 4. Rolling session summaries ("episodic memory") + open follow-up threads
create table if not exists public.companion_summaries (
  id uuid default gen_random_uuid() primary key,
  companion_id uuid references public.ai_companions(id) on delete cascade not null,
  user_id uuid references public.profiles(id) on delete cascade not null,
  summary text not null check (char_length(summary) <= 1200),
  open_threads jsonb not null default '[]'::jsonb,
  created_at timestamptz default timezone('utc'::text, now()) not null
);

alter table public.companion_summaries enable row level security;

drop policy if exists "Owners can view companion summaries" on public.companion_summaries;
create policy "Owners can view companion summaries" on public.companion_summaries
  for select using ((select auth.uid()) = user_id);

drop policy if exists "Owners can insert companion summaries" on public.companion_summaries;
create policy "Owners can insert companion summaries" on public.companion_summaries
  for insert with check (
    (select auth.uid()) = user_id
    and exists (
      select 1 from public.ai_companions c
      where c.id = companion_id and c.user_id = (select auth.uid())
    )
  );

drop policy if exists "Owners can update companion summaries" on public.companion_summaries;
create policy "Owners can update companion summaries" on public.companion_summaries
  for update using ((select auth.uid()) = user_id)
  with check (
    (select auth.uid()) = user_id
    and exists (
      select 1 from public.ai_companions c
      where c.id = companion_id and c.user_id = (select auth.uid())
    )
  );

drop policy if exists "Owners can delete companion summaries" on public.companion_summaries;
create policy "Owners can delete companion summaries" on public.companion_summaries
  for delete using ((select auth.uid()) = user_id);

create index if not exists idx_companion_summaries_comp_created
  on public.companion_summaries (companion_id, created_at desc);
create index if not exists idx_companion_summaries_user
  on public.companion_summaries (user_id);

-- 5. Reminders the companion sets for its owner
create table if not exists public.companion_reminders (
  id uuid default gen_random_uuid() primary key,
  companion_id uuid references public.ai_companions(id) on delete cascade not null,
  user_id uuid references public.profiles(id) on delete cascade not null,
  text text not null check (char_length(text) <= 280),
  due_at timestamptz not null,
  done boolean not null default false,
  created_at timestamptz default timezone('utc'::text, now()) not null
);

alter table public.companion_reminders enable row level security;

drop policy if exists "Owners can view companion reminders" on public.companion_reminders;
create policy "Owners can view companion reminders" on public.companion_reminders
  for select using ((select auth.uid()) = user_id);

drop policy if exists "Owners can insert companion reminders" on public.companion_reminders;
create policy "Owners can insert companion reminders" on public.companion_reminders
  for insert with check (
    (select auth.uid()) = user_id
    and exists (
      select 1 from public.ai_companions c
      where c.id = companion_id and c.user_id = (select auth.uid())
    )
  );

drop policy if exists "Owners can update companion reminders" on public.companion_reminders;
create policy "Owners can update companion reminders" on public.companion_reminders
  for update using ((select auth.uid()) = user_id)
  with check (
    (select auth.uid()) = user_id
    and exists (
      select 1 from public.ai_companions c
      where c.id = companion_id and c.user_id = (select auth.uid())
    )
  );

drop policy if exists "Owners can delete companion reminders" on public.companion_reminders;
create policy "Owners can delete companion reminders" on public.companion_reminders
  for delete using ((select auth.uid()) = user_id);

create index if not exists idx_companion_reminders_user_due
  on public.companion_reminders (user_id, done, due_at);
create index if not exists idx_companion_reminders_companion
  on public.companion_reminders (companion_id);

-- ==========================================================
-- SPACE MEMBER ROLE GUARD (2026-11-07)
-- Security fix: the space_members INSERT policy never constrained `role`, so any
-- authenticated user (guests included) could join a public space with
-- role = 'owner' / 'admin' and pass is_admin_of_space() — kicking members,
-- deleting chat, editing rooms/world objects, banning, etc.
--
--   1. INSERT policy: public-space joins must be role 'member'; the space owner
--      may add themself as 'member' or 'owner'.
--   2. BEFORE INSERT/UPDATE trigger (defense in depth, mirrors
--      guard_space_billing_columns): for client roles, role is forced to
--      'owner' for the space owner and 'member' for everyone else, role_id is
--      cleared on insert, and role / role_id can never be changed by an update.
--      SECURITY DEFINER code (e.g. join_space_via_invite) is unaffected.
--   3. CHECK constraint on allowed role values (NOT VALID: enforced for new and
--      updated rows, existing rows are left untouched).
--
-- Idempotent and non-destructive: safe to re-run. No existing rows are changed.
--
-- Follow-up audit (read-only) for roles that may already have been self-granted:
--   select m.space_id, m.user_id, m.role, s.owner_id
--   from public.space_members m join public.spaces s on s.id = m.space_id
--   where m.role in ('owner', 'admin') and m.user_id <> s.owner_id;
-- ==========================================================

-- 1. Tighten the INSERT policy.
drop policy if exists "Users can join public spaces or with invites" on public.space_members;
create policy "Users can join public spaces or with invites" on public.space_members
  for insert with check (
    (select auth.uid()) = user_id
    and exists (
      select 1 from public.spaces s
      where s.id = space_id
        and (
          (s.visibility = 'public' and role = 'member')
          or (s.owner_id = (select auth.uid()) and role in ('member', 'owner'))
        )
    )
  );

-- 2. Role guard trigger. Runs as the invoker (not SECURITY DEFINER) so that
-- current_user reflects the API role; the owner lookup therefore only succeeds
-- for spaces the caller can actually see as owner, which fails safe to 'member'.
create or replace function public.guard_space_member_role()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  if current_user not in ('anon', 'authenticated') then
    return new;
  end if;

  if tg_op = 'INSERT' then
    if exists (
      select 1 from public.spaces s
      where s.id = new.space_id and s.owner_id = auth.uid() and new.user_id = auth.uid()
    ) then
      new.role := case when new.role = 'member' then 'member' else 'owner' end;
    else
      new.role := 'member';
    end if;
    new.role_id := null;
  else
    new.role := old.role;
    new.role_id := old.role_id;
  end if;
  return new;
end;
$$;

drop trigger if exists guard_space_member_role on public.space_members;
create trigger guard_space_member_role
  before insert or update on public.space_members
  for each row execute function public.guard_space_member_role();

-- 3. Allowed role values.
do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'space_members_role_check'
      and conrelid = 'public.space_members'::regclass
  ) then
    alter table public.space_members
      add constraint space_members_role_check
      check (role in ('owner', 'admin', 'moderator', 'member', 'guest')) not valid;
  end if;
end $$;

-- ==========================================================
-- 35. ADMIN DASHBOARD BACKEND & AUDIT TRAIL
-- ==========================================================
create or replace function public.guard_profile_system_role()
returns trigger language plpgsql security definer
set search_path = public, pg_temp as $$
begin
  if (TG_OP = 'INSERT') then
    if new.system_role is not null and new.system_role <> 'user' then
      if auth.role() is distinct from 'service_role' and not public.is_system_admin(auth.uid()) then
        raise exception 'Unauthorized: Only system administrators can set elevated system_role';
      end if;
    end if;
  elsif (TG_OP = 'UPDATE') then
    if (old.system_role is distinct from new.system_role) then
      if auth.role() is distinct from 'service_role' and not public.is_system_admin(auth.uid()) then
        raise exception 'Unauthorized: Only system administrators can alter system_role';
      end if;
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists guard_profile_system_role_trg on public.profiles;
create trigger guard_profile_system_role_trg
  before insert or update on public.profiles
  for each row execute function public.guard_profile_system_role();

create or replace function public.is_system_admin(p_user_id uuid)
returns boolean language sql stable security definer
set search_path = public, pg_temp as $$
  select exists (
    select 1 from public.profiles
    where id = p_user_id and system_role in ('admin', 'superadmin')
  );
$$;

create table if not exists public.admin_audit_logs (
  id uuid default gen_random_uuid() primary key,
  admin_id uuid references public.profiles(id) on delete set null,
  action text not null,
  target_table text,
  target_id text,
  changes_before jsonb default null,
  changes_after jsonb default null,
  ip_address text,
  user_agent text,
  created_at timestamptz default timezone('utc'::text, now()) not null
);

create index if not exists idx_admin_audit_logs_created on public.admin_audit_logs(created_at desc);
create index if not exists idx_admin_audit_logs_admin on public.admin_audit_logs(admin_id);
create index if not exists idx_admin_audit_logs_action on public.admin_audit_logs(action);
create index if not exists idx_admin_audit_logs_target on public.admin_audit_logs(target_table, target_id);

alter table public.admin_audit_logs enable row level security;

drop policy if exists "Admins can view admin audit logs" on public.admin_audit_logs;
create policy "Admins can view admin audit logs" on public.admin_audit_logs
  for select using (
    auth.role() = 'service_role' or public.is_system_admin(auth.uid())
  );

drop policy if exists "Admins and service role can insert admin audit logs" on public.admin_audit_logs;
create policy "Admins and service role can insert admin audit logs" on public.admin_audit_logs
  for insert with check (
    auth.role() = 'service_role' or public.is_system_admin(auth.uid())
  );

create or replace function public.get_admin_overview_metrics()
returns jsonb language plpgsql security definer
set search_path = public, pg_temp as $$
declare
  v_total_users int;
  v_new_users_24h int;
  v_active_subscriptions int;
  v_total_revenue_cents bigint;
  v_pending_reports int;
  v_active_spaces int;
  v_today_ai_messages int;
begin
  if auth.role() is distinct from 'service_role' and not public.is_system_admin(auth.uid()) then
    raise exception 'Unauthorized: Insufficient administrative privileges';
  end if;

  select count(*) into v_total_users from public.profiles;
  select count(*) into v_new_users_24h from public.profiles where created_at >= (now() - interval '24 hours');
  select count(*) into v_active_subscriptions from public.user_subscriptions where status = 'active';
  select coalesce(sum(amount_cents), 0) into v_total_revenue_cents from public.billing_invoices where status = 'paid';
  select count(*) into v_pending_reports from public.user_reports where status = 'pending';
  select count(*) into v_active_spaces from public.spaces where is_active = true;
  select coalesce(sum(message_count), 0) into v_today_ai_messages from public.ai_usage where usage_date = (timezone('utc', now()))::date;

  return jsonb_build_object(
    'totalUsers', v_total_users,
    'newUsers24h', v_new_users_24h,
    'activeSubscriptions', v_active_subscriptions,
    'totalRevenueCents', v_total_revenue_cents,
    'pendingReports', v_pending_reports,
    'activeSpaces', v_active_spaces,
    'todayAiMessages', v_today_ai_messages
  );
end;
$$;

revoke execute on function public.get_admin_overview_metrics() from public, anon, authenticated;
grant execute on function public.get_admin_overview_metrics() to service_role;

-- Covering indexes for high-scale admin queries
create index if not exists idx_profiles_created_at on public.profiles(created_at desc);
create index if not exists idx_user_subscriptions_status on public.user_subscriptions(status);
create index if not exists idx_billing_invoices_status_amount on public.billing_invoices(status, amount_cents);
create index if not exists idx_ai_usage_usage_date on public.ai_usage(usage_date);

-- ==========================================================
-- SAFETY & FAMILY MODE (2026-11-10)
-- ----------------------------------------------------------
-- * user_safety: private birthdate + family-mode preferences (owner read only,
--   writes only through RPCs so the birthdate is write-once).
-- * private.* helpers (not exposed through PostgREST) used by RLS:
--   age bands, blocks, friendship and "can these two users contact" checks.
-- * Tightened INSERT policies on friend_requests, buddy_conversations,
--   direct_messages, messages and space_members (blocks, minors, bans, mutes).
-- * Host moderation RPC (kick / ban / mute) with audit log.
-- Idempotent. Guests are real auth.users rows, so everything keys on auth.uid().
-- ==========================================================

create schema if not exists private;
grant usage on schema private to authenticated, service_role;

-- ----------------------------------------------------------
-- 1. user_safety
-- ----------------------------------------------------------
create table if not exists public.user_safety (
  user_id uuid references public.profiles(id) on delete cascade primary key,
  birth_date date,
  chat_filter boolean not null default true,
  dm_privacy text not null default 'friends' check (dm_privacy in ('everyone', 'friends')),
  created_at timestamptz default timezone('utc'::text, now()) not null,
  updated_at timestamptz default timezone('utc'::text, now()) not null
);
alter table public.user_safety enable row level security;

drop policy if exists "Users can view their own safety settings" on public.user_safety;
create policy "Users can view their own safety settings" on public.user_safety
  for select using ((select auth.uid()) = user_id);
-- No insert/update/delete policies: writes go through the RPCs below.

-- ----------------------------------------------------------
-- 2. Private helpers (callable from RLS, not from the REST API)
-- ----------------------------------------------------------
create or replace function private.age_band_of(p_user uuid)
returns text
language sql
stable security definer
set search_path = public
as $$
  select case
    when b.birth_date is null then 'unknown'
    when b.birth_date > (current_date - interval '13 years')::date then 'child'
    when b.birth_date > (current_date - interval '18 years')::date then 'teen'
    else 'adult'
  end
  from (select (select s.birth_date from public.user_safety s where s.user_id = p_user) as birth_date) b;
$$;

create or replace function private.is_blocked_between(p_a uuid, p_b uuid)
returns boolean
language sql
stable security definer
set search_path = public
as $$
  select exists (
    select 1 from public.user_blocks
    where (blocker_id = p_a and blocked_user_id = p_b)
       or (blocker_id = p_b and blocked_user_id = p_a)
  );
$$;

create or replace function private.are_friends(p_a uuid, p_b uuid)
returns boolean
language sql
stable security definer
set search_path = public
as $$
  select exists (
    select 1 from public.friendships
    where user_one = least(p_a, p_b) and user_two = greatest(p_a, p_b)
  );
$$;

-- Friend requests: not blocked either way, and never adult <-> child.
create or replace function private.can_befriend(p_sender uuid, p_receiver uuid)
returns boolean
language sql
stable security definer
set search_path = public
as $$
  select not private.is_blocked_between(p_sender, p_receiver)
    and not (
      (private.age_band_of(p_sender) = 'adult' and private.age_band_of(p_receiver) = 'child')
      or (private.age_band_of(p_sender) = 'child' and private.age_band_of(p_receiver) = 'adult')
    );
$$;

-- Direct messages: can_befriend, plus minors / friends-only users only hear from friends.
create or replace function private.can_contact(p_sender uuid, p_receiver uuid)
returns boolean
language sql
stable security definer
set search_path = public
as $$
  select private.can_befriend(p_sender, p_receiver)
    and (
      private.are_friends(p_sender, p_receiver)
      or (
        private.age_band_of(p_receiver) = 'adult'
        and private.age_band_of(p_sender) <> 'child'
        and coalesce(
          (select s.dm_privacy from public.user_safety s where s.user_id = p_receiver),
          'friends'
        ) = 'everyone'
      )
    );
$$;

create or replace function private.has_space_restriction(p_space uuid, p_user uuid, p_kind text)
returns boolean
language sql
stable security definer
set search_path = public
as $$
  select case p_kind
    when 'ban' then exists (
      select 1 from public.space_bans b
      where b.space_id = p_space and b.user_id = p_user
        and (b.expires_at is null or b.expires_at > now())
    )
    else exists (
      select 1 from public.space_mutes m
      where m.space_id = p_space and m.user_id = p_user
        and m.mute_type in (p_kind, 'all')
        and (m.expires_at is null or m.expires_at > now())
    )
  end;
$$;

revoke all on all functions in schema private from public, anon;
grant execute on function private.age_band_of(uuid) to authenticated, service_role;
grant execute on function private.is_blocked_between(uuid, uuid) to authenticated, service_role;
grant execute on function private.are_friends(uuid, uuid) to authenticated, service_role;
grant execute on function private.can_befriend(uuid, uuid) to authenticated, service_role;
grant execute on function private.can_contact(uuid, uuid) to authenticated, service_role;
grant execute on function private.has_space_restriction(uuid, uuid, text) to authenticated, service_role;

-- ----------------------------------------------------------
-- 3. Public RPCs
-- ----------------------------------------------------------
create or replace function public.get_my_safety()
returns jsonb
language plpgsql
stable security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_row public.user_safety%rowtype;
begin
  if v_uid is null then
    raise exception 'Not authenticated';
  end if;
  select * into v_row from public.user_safety where user_id = v_uid;
  return jsonb_build_object(
    'age_band', private.age_band_of(v_uid),
    'has_birth_date', v_row.birth_date is not null,
    'chat_filter', coalesce(v_row.chat_filter, true),
    'dm_privacy', coalesce(v_row.dm_privacy, 'friends')
  );
end;
$$;

-- Write-once. With p_date null it falls back to the birth_date captured at signup
-- (auth user metadata), so password signups never see the age gate.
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

  -- No under-13 accounts (20261125_block_under_13.sql): never store the date.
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

create or replace function public.update_my_safety(p_chat_filter boolean default null, p_dm_privacy text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_child boolean;
begin
  if v_uid is null then
    raise exception 'Not authenticated';
  end if;
  if p_dm_privacy is not null and p_dm_privacy not in ('everyone', 'friends') then
    raise exception 'Invalid dm_privacy';
  end if;

  v_child := private.age_band_of(v_uid) = 'child';

  insert into public.user_safety (user_id) values (v_uid) on conflict (user_id) do nothing;

  update public.user_safety set
    chat_filter = case when v_child then true else coalesce(p_chat_filter, chat_filter) end,
    dm_privacy = case when v_child then 'friends' else coalesce(p_dm_privacy, dm_privacy) end,
    updated_at = now()
  where user_id = v_uid;

  return public.get_my_safety();
end;
$$;

-- Lets the UI hide "Add Friend" / "Message" before the insert would be rejected.
-- Returns booleans only: never reveals the other user's age band.
create or replace function public.contact_permissions(p_other uuid)
returns jsonb
language sql
stable security definer
set search_path = public
as $$
  select jsonb_build_object(
    'can_befriend', private.can_befriend(auth.uid(), p_other),
    'can_message', private.can_contact(auth.uid(), p_other)
  );
$$;

create or replace function public.my_space_restrictions(p_space uuid)
returns jsonb
language sql
stable security definer
set search_path = public
as $$
  select jsonb_build_object(
    'banned', private.has_space_restriction(p_space, auth.uid(), 'ban'),
    'voice_muted', private.has_space_restriction(p_space, auth.uid(), 'voice'),
    'chat_muted', private.has_space_restriction(p_space, auth.uid(), 'chat')
  );
$$;

create or replace function public.am_i_space_moderator(p_space uuid)
returns boolean
language sql
stable security definer
set search_path = public
as $$
  select public.is_admin_of_space(p_space)
    or exists (select 1 from public.spaces s where s.id = p_space and s.owner_id = auth.uid());
$$;

create or replace function public.moderate_space_member(
  p_space uuid,
  p_user uuid,
  p_action text,
  p_minutes int default null,
  p_reason text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_owner uuid;
  v_expires timestamptz;
  v_reason text := left(nullif(trim(coalesce(p_reason, '')), ''), 300);
begin
  if v_uid is null then
    raise exception 'Not authenticated';
  end if;
  if not public.am_i_space_moderator(p_space) then
    raise exception 'Not a moderator of this space';
  end if;
  if p_user is null or p_user = v_uid then
    raise exception 'Invalid target';
  end if;
  select owner_id into v_owner from public.spaces where id = p_space;
  if v_owner = p_user then
    raise exception 'Cannot moderate the space owner';
  end if;
  -- Admins cannot act on other admins; only the owner can.
  if v_owner <> v_uid and exists (
    select 1 from public.space_members
    where space_id = p_space and user_id = p_user and role in ('owner', 'admin')
  ) then
    raise exception 'Only the owner can moderate admins';
  end if;

  if p_action = 'kick' then
    v_expires := now() + interval '10 minutes';
  elsif p_minutes is not null and p_minutes > 0 then
    v_expires := now() + make_interval(mins => least(p_minutes, 525600));
  else
    v_expires := null; -- permanent
  end if;

  if p_action in ('kick', 'ban') then
    insert into public.space_bans (space_id, user_id, banned_by, reason, expires_at)
    values (p_space, p_user, v_uid, v_reason, v_expires)
    on conflict (space_id, user_id) do update
      set banned_by = excluded.banned_by, reason = excluded.reason,
          expires_at = excluded.expires_at, created_at = now();
    delete from public.space_members
    where space_id = p_space and user_id = p_user and role = 'member';
  elsif p_action = 'unban' then
    delete from public.space_bans where space_id = p_space and user_id = p_user;
  elsif p_action in ('mute_voice', 'mute_chat') then
    insert into public.space_mutes (space_id, user_id, muted_by, mute_type, reason, expires_at)
    values (p_space, p_user, v_uid, case p_action when 'mute_voice' then 'voice' else 'chat' end, v_reason, v_expires)
    on conflict (space_id, user_id, mute_type) do update
      set muted_by = excluded.muted_by, reason = excluded.reason,
          expires_at = excluded.expires_at, created_at = now();
  elsif p_action = 'unmute' then
    delete from public.space_mutes where space_id = p_space and user_id = p_user;
  else
    raise exception 'Unknown action';
  end if;

  insert into public.space_audit_logs (space_id, actor_id, action, target_type, target_id, details)
  values (
    p_space, v_uid, 'moderation.' || p_action, 'user', p_user::text,
    jsonb_build_object('reason', v_reason, 'expires_at', v_expires)
  );

  return jsonb_build_object('ok', true, 'action', p_action, 'expires_at', v_expires);
end;
$$;

revoke execute on function public.get_my_safety() from public, anon;
revoke execute on function public.set_my_birth_date(date) from public, anon;
revoke execute on function public.update_my_safety(boolean, text) from public, anon;
revoke execute on function public.contact_permissions(uuid) from public, anon;
revoke execute on function public.my_space_restrictions(uuid) from public, anon;
revoke execute on function public.am_i_space_moderator(uuid) from public, anon;
revoke execute on function public.moderate_space_member(uuid, uuid, text, int, text) from public, anon;
grant execute on function public.get_my_safety() to authenticated;
grant execute on function public.set_my_birth_date(date) to authenticated;
grant execute on function public.update_my_safety(boolean, text) to authenticated;
grant execute on function public.contact_permissions(uuid) to authenticated;
grant execute on function public.my_space_restrictions(uuid) to authenticated;
grant execute on function public.am_i_space_moderator(uuid) to authenticated;
grant execute on function public.moderate_space_member(uuid, uuid, text, int, text) to authenticated;

-- ----------------------------------------------------------
-- 4. Tightened INSERT policies (existing conditions kept, safety added)
-- ----------------------------------------------------------
drop policy if exists "Users can send friend requests" on public.friend_requests;
create policy "Users can send friend requests" on public.friend_requests
  for insert with check (
    (select auth.uid()) = sender_id
    and status = 'pending'
    and private.can_befriend(sender_id, receiver_id)
  );

drop policy if exists "Participants can create buddy conversations" on public.buddy_conversations;
create policy "Participants can create buddy conversations" on public.buddy_conversations
  for insert with check (
    (select auth.uid()) in (user_one, user_two)
    and private.can_contact(
      (select auth.uid()),
      case when user_one = (select auth.uid()) then user_two else user_one end
    )
  );

drop policy if exists "Participants can send direct messages" on public.direct_messages;
create policy "Participants can send direct messages" on public.direct_messages
  for insert with check (
    (select auth.uid()) = sender_id
    and exists (
      select 1 from public.buddy_conversations c
      where c.id = conversation_id
        and (select auth.uid()) in (c.user_one, c.user_two)
        and private.can_contact(
          (select auth.uid()),
          case when c.user_one = (select auth.uid()) then c.user_two else c.user_one end
        )
    )
  );

-- Production also had "Anyone can insert room messages into public spaces" (no sender
-- check): it allowed sender spoofing and would bypass chat mutes. This policy replaces it
-- and also covers unlisted spaces, which that one allowed.
drop policy if exists "Anyone can insert room messages into public spaces" on public.messages;
drop policy if exists "Members can insert room messages" on public.messages;
create policy "Members can insert room messages" on public.messages
  for insert with check (
    (select auth.uid()) = sender_id
    and (
      public.is_member_of_space(space_id)
      or exists (
        select 1 from public.spaces s
        where s.id = space_id and s.visibility in ('public', 'unlisted')
      )
    )
    and not private.has_space_restriction(space_id, (select auth.uid()), 'ban')
    and not private.has_space_restriction(space_id, (select auth.uid()), 'chat')
  );

drop policy if exists "Users can join public spaces or with invites" on public.space_members;
create policy "Users can join public spaces or with invites" on public.space_members
  for insert with check (
    (select auth.uid()) = user_id
    and not private.has_space_restriction(space_id, (select auth.uid()), 'ban')
    and exists (
      select 1 from public.spaces s
      where s.id = space_id
        and (
          (s.visibility = 'public' and role = 'member')
          or (s.owner_id = (select auth.uid()) and role in ('member', 'owner'))
        )
    )
  );

-- ----------------------------------------------------------
-- 5. Invite joins respect bans (security definer bypasses the space_members policy)
-- ----------------------------------------------------------
create or replace function public.join_space_via_invite(p_code text)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_space public.spaces;
  v_uid uuid := auth.uid();
begin
  select * into v_space from public.resolve_space_invite(p_code);
  if v_space.id is null then
    return null;
  end if;

  if v_uid is not null and private.has_space_restriction(v_space.id, v_uid, 'ban') then
    return null;
  end if;

  if v_uid is not null and exists (select 1 from public.profiles where id = v_uid) then
    insert into public.space_members(space_id, user_id, role)
    values (v_space.id, v_uid, 'member')
    on conflict (space_id, user_id) do nothing;

    update public.space_invites
    set uses_count = uses_count + 1
    where space_id = v_space.id and lower(code) = lower(btrim(p_code));
  end if;

  return v_space.id;
end;
$$;

-- ==========================================================
-- FUNCTION GRANT & SEARCH_PATH HARDENING (2026-11-11)
-- Fixes Supabase security advisor findings:
--   * anon_security_definer_function_executable — SECURITY DEFINER functions in
--     `public` callable by anon via /rest/v1/rpc/...
--   * function_search_path_mutable — functions without a fixed search_path.
--
-- Postgres grants EXECUTE to PUBLIC by default, so `revoke ... from anon` alone
-- is not enough: PUBLIC must be revoked too.
--
-- Trigger functions: EXECUTE is only checked at CREATE TRIGGER time, never when
-- the trigger fires, so revoking it from client roles cannot break the triggers.
--
-- Deliberately UNCHANGED (anon keeps EXECUTE):
--   * provision_guest_account — called by signed-out visitors to create a guest.
--   * resolve_space_invite    — invite / space-code lookup before sign-in.
--   * is_member_of_space, is_admin_of_space, is_member_of_group — RLS helpers
--     used by policies scoped to role PUBLIC (spaces, messages, rooms, ...).
--     Policies run as the querying role, so revoking anon would turn anon reads
--     of those tables into "permission denied" errors. They only answer about
--     auth.uid(), which is null for anon, so they leak nothing.
--
-- Idempotent and non-destructive: only grants and function config change.
-- ==========================================================

-- 1. Trigger-only functions: no client role should call them directly.
revoke execute on function public.auto_confirm_new_user()      from public, anon, authenticated;
revoke execute on function public.handle_new_user()            from public, anon, authenticated;
revoke execute on function public.sync_space_member_count()    from public, anon, authenticated;
revoke execute on function public.purge_expired_messages()     from public, anon, authenticated;
revoke execute on function public.guard_profile_system_role()  from public, anon, authenticated;

-- 2. Admin metrics: only the service-role admin API route calls this.
revoke execute on function public.get_admin_overview_metrics() from public, anon, authenticated;
grant  execute on function public.get_admin_overview_metrics() to service_role;

-- 3. Signed-in only (guests are real authenticated users).
--    is_system_admin: used by admin_audit_logs RLS + guard trigger; anon could
--    otherwise probe arbitrary user ids for admin status.
revoke execute on function public.is_system_admin(uuid)                from public, anon;
grant  execute on function public.is_system_admin(uuid)                to authenticated;
--    AI quota: called by companion API routes with the user's JWT.
revoke execute on function public.check_and_increment_ai_usage(integer) from public, anon;
grant  execute on function public.check_and_increment_ai_usage(integer) to authenticated;
revoke execute on function public.get_ai_usage_status(integer)          from public, anon;
grant  execute on function public.get_ai_usage_status(integer)          to authenticated;
--    Joining a space needs a user; for anon it only duplicated resolve_space_invite.
revoke execute on function public.join_space_via_invite(text)           from public, anon;
grant  execute on function public.join_space_via_invite(text)           to authenticated;

-- 4. Pin search_path on every function the advisor flagged as mutable.
alter function public.handle_new_user()             set search_path = public, pg_temp;
alter function public.sync_space_member_count()     set search_path = public, pg_temp;
alter function public.auto_confirm_new_user()       set search_path = public, pg_temp;
alter function public.purge_expired_messages()      set search_path = public, pg_temp;
alter function public.guard_profile_system_role()   set search_path = public, pg_temp;
alter function public.is_system_admin(uuid)         set search_path = public, pg_temp;
alter function public.get_admin_overview_metrics()  set search_path = public, pg_temp;

-- ==========================================================
-- WAVE 1 COLLABORATION (2026-11-11)
-- ----------------------------------------------------------
-- * whiteboard_sessions writes: banned / chat-muted players become read-only,
--   and a board must belong to a whiteboard object in the same space.
-- * world_objects: visitors of unlisted spaces can see placed objects (boards).
-- * profiles.status already accepts 'focus' (no check constraint on it).
-- Idempotent. Depends on private.has_space_restriction (20261110_safety_family_mode.sql).
-- ==========================================================

drop policy if exists "Space members can edit whiteboards" on public.whiteboard_sessions;
create policy "Space members can edit whiteboards" on public.whiteboard_sessions
  for all
  using (
    (
      public.is_member_of_space(space_id)
      or exists (
        select 1 from public.spaces s
        where s.id = whiteboard_sessions.space_id and s.visibility in ('public', 'unlisted')
      )
    )
    and not private.has_space_restriction(space_id, (select auth.uid()), 'ban')
    and not private.has_space_restriction(space_id, (select auth.uid()), 'chat')
  )
  with check (
    (
      public.is_member_of_space(space_id)
      or exists (
        select 1 from public.spaces s
        where s.id = whiteboard_sessions.space_id and s.visibility in ('public', 'unlisted')
      )
    )
    and not private.has_space_restriction(space_id, (select auth.uid()), 'ban')
    and not private.has_space_restriction(space_id, (select auth.uid()), 'chat')
    and exists (
      select 1 from public.world_objects o
      where o.id = whiteboard_sessions.world_object_id
        and o.space_id = whiteboard_sessions.space_id
        and o.object_type = 'whiteboard'
    )
  );

drop policy if exists "World objects are viewable by space viewers" on public.world_objects;
create policy "World objects are viewable by space viewers" on public.world_objects
  for select using (
    public.is_member_of_space(space_id)
    or exists (
      select 1 from public.spaces s
      where s.id = world_objects.space_id and s.visibility in ('public', 'unlisted')
    )
  );

-- ==========================================================
-- WAVE 2 PRODUCTIVITY (2026-11-12)
-- ----------------------------------------------------------
-- * board_tasks: Kanban cards on placed task boards (hosts edit, viewers read; realtime)
-- * space_meetings: scheduled meetings (hosts create; creator or host edits)
-- * meeting_notes: AI meeting summaries (author inserts; viewers read)
-- Idempotent. RLS on every table. Guests are real auth.users rows.
-- ==========================================================

-- Shared "can see this space" check (member, or public/unlisted space), matching
-- the whiteboard_sessions / world_objects read policies.
create or replace function private.can_view_space(p_space uuid)
returns boolean
language sql
stable security definer
set search_path = public
as $$
  select public.is_member_of_space(p_space)
    or exists (select 1 from public.spaces s where s.id = p_space and s.visibility in ('public', 'unlisted'));
$$;
revoke all on function private.can_view_space(uuid) from public, anon;
grant execute on function private.can_view_space(uuid) to authenticated, service_role;

-- ----------------------------------------------------------
-- 1. board_tasks
-- ----------------------------------------------------------
create table if not exists public.board_tasks (
  id uuid default gen_random_uuid() primary key,
  space_id uuid references public.spaces(id) on delete cascade not null,
  world_object_id uuid references public.world_objects(id) on delete cascade not null,
  title text not null check (char_length(title) between 1 and 140),
  status text not null default 'todo' check (status in ('todo', 'doing', 'done')),
  position int not null default 0,
  assignee_id uuid references public.profiles(id) on delete set null,
  created_by uuid references public.profiles(id) on delete set null,
  created_at timestamptz default timezone('utc'::text, now()) not null,
  updated_at timestamptz default timezone('utc'::text, now()) not null
);
alter table public.board_tasks enable row level security;
-- DELETE events must carry world_object_id for the realtime filter.
alter table public.board_tasks replica identity full;
create index if not exists idx_board_tasks_board on public.board_tasks(world_object_id, status, position);
create index if not exists idx_board_tasks_space on public.board_tasks(space_id);
create index if not exists idx_board_tasks_assignee on public.board_tasks(assignee_id);
create index if not exists idx_board_tasks_created_by on public.board_tasks(created_by);

drop policy if exists "Space viewers can read board tasks" on public.board_tasks;
create policy "Space viewers can read board tasks" on public.board_tasks
  for select using (private.can_view_space(space_id));

drop policy if exists "Hosts can manage board tasks" on public.board_tasks;
create policy "Hosts can manage board tasks" on public.board_tasks
  for all
  using (public.am_i_space_moderator(space_id))
  with check (
    public.am_i_space_moderator(space_id)
    and exists (
      select 1 from public.world_objects o
      where o.id = board_tasks.world_object_id
        and o.space_id = board_tasks.space_id
        and o.object_type = 'taskBoard'
    )
  );

do $$
begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'board_tasks'
  ) then
    alter publication supabase_realtime add table public.board_tasks;
  end if;
end $$;

-- ----------------------------------------------------------
-- 2. space_meetings
-- ----------------------------------------------------------
create table if not exists public.space_meetings (
  id uuid default gen_random_uuid() primary key,
  space_id uuid references public.spaces(id) on delete cascade not null,
  room_id text check (room_id is null or room_id ~ '^[a-z0-9-]{1,48}$'),
  title text not null check (char_length(title) between 1 and 120),
  agenda text check (agenda is null or char_length(agenda) <= 2000),
  starts_at timestamptz not null,
  duration_min int not null default 30 check (duration_min between 5 and 480),
  created_by uuid references public.profiles(id) on delete set null,
  created_at timestamptz default timezone('utc'::text, now()) not null
);
alter table public.space_meetings enable row level security;
create index if not exists idx_space_meetings_space_start on public.space_meetings(space_id, starts_at);
create index if not exists idx_space_meetings_created_by on public.space_meetings(created_by);

drop policy if exists "Space viewers can read meetings" on public.space_meetings;
create policy "Space viewers can read meetings" on public.space_meetings
  for select using (private.can_view_space(space_id));

drop policy if exists "Hosts can schedule meetings" on public.space_meetings;
create policy "Hosts can schedule meetings" on public.space_meetings
  for insert with check (
    public.am_i_space_moderator(space_id) and created_by = (select auth.uid())
  );

drop policy if exists "Creator or host can edit meetings" on public.space_meetings;
create policy "Creator or host can edit meetings" on public.space_meetings
  for update using (created_by = (select auth.uid()) or public.am_i_space_moderator(space_id))
  with check (created_by = (select auth.uid()) or public.am_i_space_moderator(space_id));

drop policy if exists "Creator or host can delete meetings" on public.space_meetings;
create policy "Creator or host can delete meetings" on public.space_meetings
  for delete using (created_by = (select auth.uid()) or public.am_i_space_moderator(space_id));

-- ----------------------------------------------------------
-- 3. meeting_notes
-- ----------------------------------------------------------
create table if not exists public.meeting_notes (
  id uuid default gen_random_uuid() primary key,
  space_id uuid references public.spaces(id) on delete cascade not null,
  meeting_id uuid references public.space_meetings(id) on delete set null,
  room_id text check (room_id is null or room_id ~ '^[a-z0-9-]{1,48}$'),
  title text not null check (char_length(title) between 1 and 120),
  summary text not null check (char_length(summary) <= 4000),
  decisions jsonb not null default '[]'::jsonb,
  action_items jsonb not null default '[]'::jsonb,
  attendees jsonb not null default '[]'::jsonb,
  created_by uuid references public.profiles(id) on delete set null,
  created_at timestamptz default timezone('utc'::text, now()) not null
);
alter table public.meeting_notes enable row level security;
create index if not exists idx_meeting_notes_space_created on public.meeting_notes(space_id, created_at desc);
create index if not exists idx_meeting_notes_meeting on public.meeting_notes(meeting_id);
create index if not exists idx_meeting_notes_created_by on public.meeting_notes(created_by);

drop policy if exists "Space viewers can read meeting notes" on public.meeting_notes;
create policy "Space viewers can read meeting notes" on public.meeting_notes
  for select using (private.can_view_space(space_id));

drop policy if exists "Authors can save meeting notes" on public.meeting_notes;
create policy "Authors can save meeting notes" on public.meeting_notes
  for insert with check (created_by = (select auth.uid()) and private.can_view_space(space_id));

drop policy if exists "Author or host can delete meeting notes" on public.meeting_notes;
create policy "Author or host can delete meeting notes" on public.meeting_notes
  for delete using (created_by = (select auth.uid()) or public.am_i_space_moderator(space_id));

-- ==========================================================
-- AI IS PAID-ONLY (2026-11-16)
-- AI features (companion chat, screen help, meeting notes) are available only to
-- accounts holding an active AI add-on. The free trial is gone: without the add-on
-- check_and_increment_ai_usage() refuses and counts nothing.
--   * Add-on holders keep the rolling 5-hour window (60 messages).
--   * has_active_ai_addon() stays the single source of truth; only service_role /
--     definer code can write user_subscriptions.has_ai_addon.
-- Self-contained (re-creates the add-on column, window table and helper if they are
-- missing) so that re-running schema.sql can never bring a free tier back.
-- Idempotent: safe to re-run. No data is deleted.
-- ==========================================================

-- 1. Add-on flag on the subscription row.
alter table public.user_subscriptions
  add column if not exists has_ai_addon boolean not null default false;

-- 2. Rolling 5-hour usage window, one row per user.
create table if not exists public.ai_usage_windows (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  window_started_at timestamptz not null default now(),
  message_count int not null default 0,
  updated_at timestamptz not null default now()
);

alter table public.ai_usage_windows enable row level security;

drop policy if exists "Users can view their own AI window" on public.ai_usage_windows;
create policy "Users can view their own AI window" on public.ai_usage_windows
  for select using (auth.uid() = user_id);

-- 3. Helper: does this user currently hold an active AI add-on?
create or replace function public.has_active_ai_addon(p_user_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.user_subscriptions
    where user_id = p_user_id
      and has_ai_addon = true
      and status in ('active', 'trialing')
      and (current_period_end is null or current_period_end > now())
  );
$$;

revoke execute on function public.has_active_ai_addon(uuid) from public, anon, authenticated;

-- 4. Quota check + increment. No add-on means no AI at all.
create or replace function public.check_and_increment_ai_usage(
  p_daily_limit int default 50
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  c_window_hours constant int := 5;
  c_window_limit constant int := 60;
  v_user_id uuid := auth.uid();
  v_count int;
  v_started timestamptz;
begin
  if v_user_id is null then
    return jsonb_build_object('allowed', false, 'remaining', 0, 'error', 'unauthorized');
  end if;

  if not public.has_active_ai_addon(v_user_id) then
    -- is_trial stays true so older clients still show the purchase buttons.
    return jsonb_build_object(
      'allowed', false, 'is_trial', true, 'limit_type', 'addon_required',
      'requires_addon', true, 'current_count', 0, 'remaining', 0, 'resets_at', null
    );
  end if;

  insert into public.ai_usage_windows (user_id, window_started_at, message_count)
  values (v_user_id, now(), 0)
  on conflict (user_id) do nothing;

  select window_started_at, message_count into v_started, v_count
  from public.ai_usage_windows
  where user_id = v_user_id
  for update;

  -- Expired window: the next message opens a new one.
  if v_started + make_interval(hours => c_window_hours) <= now() then
    v_started := now();
    v_count := 0;
    update public.ai_usage_windows
    set window_started_at = v_started, message_count = 0, updated_at = now()
    where user_id = v_user_id;
  end if;

  if v_count >= c_window_limit then
    return jsonb_build_object(
      'allowed', false, 'is_trial', false, 'limit_type', 'window',
      'current_count', v_count, 'window_limit', c_window_limit, 'window_hours', c_window_hours,
      'remaining', 0, 'resets_at', v_started + make_interval(hours => c_window_hours)
    );
  end if;

  update public.ai_usage_windows
  set message_count = message_count + 1, updated_at = now()
  where user_id = v_user_id;

  return jsonb_build_object(
    'allowed', true, 'is_trial', false, 'limit_type', 'window',
    'current_count', v_count + 1, 'window_limit', c_window_limit, 'window_hours', c_window_hours,
    'remaining', c_window_limit - (v_count + 1),
    'resets_at', v_started + make_interval(hours => c_window_hours)
  );
end;
$$;

-- 5. Read-only status for UI meters.
create or replace function public.get_ai_usage_status(
  p_daily_limit int default 50
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  c_window_hours constant int := 5;
  c_window_limit constant int := 60;
  v_user_id uuid := auth.uid();
  v_count int := 0;
  v_started timestamptz;
begin
  if v_user_id is null then
    return jsonb_build_object('allowed', false, 'remaining', 0, 'error', 'unauthorized');
  end if;

  if not public.has_active_ai_addon(v_user_id) then
    return jsonb_build_object(
      'allowed', false, 'is_trial', true, 'limit_type', 'addon_required',
      'requires_addon', true, 'current_count', 0, 'remaining', 0, 'resets_at', null
    );
  end if;

  select window_started_at, message_count into v_started, v_count
  from public.ai_usage_windows
  where user_id = v_user_id;

  if v_started is null or v_started + make_interval(hours => c_window_hours) <= now() then
    return jsonb_build_object(
      'allowed', true, 'is_trial', false, 'limit_type', 'window',
      'current_count', 0, 'window_limit', c_window_limit, 'window_hours', c_window_hours,
      'remaining', c_window_limit, 'resets_at', null
    );
  end if;

  return jsonb_build_object(
    'allowed', v_count < c_window_limit, 'is_trial', false, 'limit_type', 'window',
    'current_count', v_count, 'window_limit', c_window_limit, 'window_hours', c_window_hours,
    'remaining', greatest(0, c_window_limit - v_count),
    'resets_at', v_started + make_interval(hours => c_window_hours)
  );
end;
$$;

-- 6. Signed-in callers only (guests are refused by the API before reaching these).
revoke execute on function public.check_and_increment_ai_usage(integer) from public, anon;
grant  execute on function public.check_and_increment_ai_usage(integer) to authenticated;
revoke execute on function public.get_ai_usage_status(integer)          from public, anon;
grant  execute on function public.get_ai_usage_status(integer)          to authenticated;


-- ==============================================================================
-- End-to-End Encryption (E2EE) Cryptographic Keys & Backups
-- ==============================================================================
alter table public.profiles add column if not exists public_key text;

create table if not exists public.user_crypto_backups (
  user_id uuid references public.profiles(id) on delete cascade primary key,
  public_key text not null,
  encrypted_private_key text not null,
  key_salt text not null,
  key_iv text not null,
  created_at timestamptz default timezone('utc'::text, now()) not null,
  updated_at timestamptz default timezone('utc'::text, now()) not null
);

alter table public.user_crypto_backups enable row level security;

drop policy if exists "Users can only read their own crypto backup" on public.user_crypto_backups;
create policy "Users can only read their own crypto backup" on public.user_crypto_backups
  for select using (auth.uid() = user_id);

drop policy if exists "Users can insert their own crypto backup" on public.user_crypto_backups;
create policy "Users can insert their own crypto backup" on public.user_crypto_backups
  for insert with check (auth.uid() = user_id);

drop policy if exists "Users can update their own crypto backup" on public.user_crypto_backups;
create policy "Users can update their own crypto backup" on public.user_crypto_backups
  for update using (auth.uid() = user_id) with check (auth.uid() = user_id);

drop policy if exists "Users can delete their own crypto backup" on public.user_crypto_backups;
create policy "Users can delete their own crypto backup" on public.user_crypto_backups
  for delete using (auth.uid() = user_id);


-- ==============================================================================
-- Phase 2 E2EE: Multi-Party Room Keys (Squads & Private Spaces) + Report Evidence
-- ==============================================================================
create table if not exists public.group_encryption_keys (
  id uuid default gen_random_uuid() primary key,
  conversation_id uuid references public.group_conversations(id) on delete cascade not null,
  user_id uuid references public.profiles(id) on delete cascade not null,
  sender_id uuid references public.profiles(id) on delete set null,
  encrypted_room_key text not null,
  key_version int not null default 1,
  created_at timestamptz default timezone('utc'::text, now()) not null,
  unique(conversation_id, user_id, key_version)
);

alter table public.group_encryption_keys enable row level security;
create index if not exists idx_group_keys_lookup on public.group_encryption_keys(conversation_id, user_id, key_version desc);

drop policy if exists "Members can read own group encryption keys" on public.group_encryption_keys;
create policy "Members can read own group encryption keys" on public.group_encryption_keys
  for select using ((select auth.uid()) = user_id);

drop policy if exists "Group members can share group encryption keys" on public.group_encryption_keys;
create policy "Group members can share group encryption keys" on public.group_encryption_keys
  for insert with check (
    (select auth.uid()) = sender_id
    and (
      public.is_member_of_group(conversation_id)
      or exists (
        select 1 from public.group_conversations g
        where g.id = conversation_id and g.created_by = (select auth.uid())
      )
    )
  );

drop policy if exists "Members can remove own stale group keys" on public.group_encryption_keys;
create policy "Members can remove own stale group keys" on public.group_encryption_keys
  for delete using ((select auth.uid()) = user_id);

create table if not exists public.space_encryption_keys (
  id uuid default gen_random_uuid() primary key,
  space_id uuid references public.spaces(id) on delete cascade not null,
  user_id uuid references public.profiles(id) on delete cascade not null,
  sender_id uuid references public.profiles(id) on delete set null,
  encrypted_room_key text not null,
  key_version int not null default 1,
  created_at timestamptz default timezone('utc'::text, now()) not null,
  unique(space_id, user_id, key_version)
);

alter table public.space_encryption_keys enable row level security;
create index if not exists idx_space_keys_lookup on public.space_encryption_keys(space_id, user_id, key_version desc);

drop policy if exists "Members can read own space encryption keys" on public.space_encryption_keys;
create policy "Members can read own space encryption keys" on public.space_encryption_keys
  for select using ((select auth.uid()) = user_id);

drop policy if exists "Space members can share space encryption keys" on public.space_encryption_keys;
create policy "Space members can share space encryption keys" on public.space_encryption_keys
  for insert with check (
    (select auth.uid()) = sender_id
    and (
      public.is_member_of_space(space_id)
      or exists (
        select 1 from public.spaces s
        where s.id = space_id and s.owner_id = (select auth.uid())
      )
    )
  );

drop policy if exists "Admins or owners can rotate space keys" on public.space_encryption_keys;
create policy "Admins or owners can rotate space keys" on public.space_encryption_keys
  for delete using (
    public.is_admin_of_space(space_id)
    or (select auth.uid()) = user_id
  );

alter table public.user_reports add column if not exists evidence_snapshot jsonb;

-- ============================================================
-- Zombie Survival persistence (sandbox Phase 9)
--   survival_world_saves  : the shared world of a survival space, two
--                           alternating slots so a bad or interrupted save
--                           always leaves the previous one to fall back on
--   survival_player_saves : one survivor per user per space (permadeath
--                           deletes it)
--   survival_rules        : the space's difficulty preset / custom rules
-- Idempotent; RLS on every table; nothing here is in supabase_realtime
-- (live play already syncs over broadcast channels).
-- Guests are real auth.users rows, so every policy works for them too.
-- ============================================================

create table if not exists public.survival_world_saves (
  space_id uuid not null references public.spaces(id) on delete cascade,
  slot smallint not null check (slot in (0, 1)),
  version integer not null check (version > 0),
  -- Increases with every save; the newest valid slot wins on load
  seq bigint not null check (seq >= 0),
  state jsonb not null,
  saved_by uuid references public.profiles(id) on delete set null default auth.uid(),
  saved_at timestamptz not null default timezone('utc'::text, now()),
  primary key (space_id, slot),
  -- A world save is a few hundred KB at most; refuse anything absurd
  constraint survival_world_saves_size check (pg_column_size(state) < 4000000)
);

create table if not exists public.survival_player_saves (
  space_id uuid not null references public.spaces(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade default auth.uid(),
  version integer not null check (version > 0),
  state jsonb not null,
  saved_at timestamptz not null default timezone('utc'::text, now()),
  primary key (space_id, user_id),
  constraint survival_player_saves_size check (pg_column_size(state) < 500000)
);

create table if not exists public.survival_rules (
  space_id uuid primary key references public.spaces(id) on delete cascade,
  rules jsonb not null default '{}'::jsonb,
  updated_by uuid references public.profiles(id) on delete set null default auth.uid(),
  updated_at timestamptz not null default timezone('utc'::text, now()),
  constraint survival_rules_size check (pg_column_size(rules) < 20000)
);

alter table public.survival_world_saves enable row level security;
alter table public.survival_player_saves enable row level security;
alter table public.survival_rules enable row level security;

-- ------------------------------------------------------------ world saves
-- Whoever can play in the space (members, or anyone in a public / unlisted
-- space) can read and write its world: any of them may be the host. Banned
-- users can't. Only admins can wipe it.
drop policy if exists "Survival world saves are readable by players" on public.survival_world_saves;
create policy "Survival world saves are readable by players" on public.survival_world_saves
  for select using (
    public.is_member_of_space(space_id)
    or exists (select 1 from public.spaces s where s.id = space_id and s.visibility in ('public', 'unlisted'))
  );

drop policy if exists "Survival world saves are written by players" on public.survival_world_saves;
create policy "Survival world saves are written by players" on public.survival_world_saves
  for insert with check (
    auth.uid() is not null
    and (
      public.is_member_of_space(space_id)
      or exists (select 1 from public.spaces s where s.id = space_id and s.visibility in ('public', 'unlisted'))
    )
    and not private.has_space_restriction(space_id, auth.uid(), 'ban')
  );

drop policy if exists "Survival world saves are updated by players" on public.survival_world_saves;
create policy "Survival world saves are updated by players" on public.survival_world_saves
  for update using (
    auth.uid() is not null
    and (
      public.is_member_of_space(space_id)
      or exists (select 1 from public.spaces s where s.id = space_id and s.visibility in ('public', 'unlisted'))
    )
    and not private.has_space_restriction(space_id, auth.uid(), 'ban')
  );

drop policy if exists "Space admins can wipe survival world saves" on public.survival_world_saves;
create policy "Space admins can wipe survival world saves" on public.survival_world_saves
  for delete using (public.is_admin_of_space(space_id));

-- ------------------------------------------------------------ player saves
-- Your survivor is yours alone.
drop policy if exists "Players manage their own survivor save" on public.survival_player_saves;
create policy "Players manage their own survivor save" on public.survival_player_saves
  for all using (auth.uid() = user_id)
  with check (auth.uid() = user_id);

-- ------------------------------------------------------------ rules
drop policy if exists "Survival rules are readable by players" on public.survival_rules;
create policy "Survival rules are readable by players" on public.survival_rules
  for select using (
    public.is_member_of_space(space_id)
    or exists (select 1 from public.spaces s where s.id = space_id and s.visibility in ('public', 'unlisted'))
  );

drop policy if exists "Space admins set survival rules" on public.survival_rules;
create policy "Space admins set survival rules" on public.survival_rules
  for all using (
    public.is_admin_of_space(space_id)
    or exists (select 1 from public.spaces s where s.id = space_id and s.owner_id = auth.uid())
  )
  with check (
    public.is_admin_of_space(space_id)
    or exists (select 1 from public.spaces s where s.id = space_id and s.owner_id = auth.uid())
  );


-- ==========================================================
-- MEMBERSHIP PLANS & PRICING TIERS (2026-11-20)
-- Beta mode is ON by default (billing_settings.beta_free_membership = true).
-- To launch paid plans: update public.billing_settings set beta_free_membership = false, updated_at = now();
-- ==========================================================
create table if not exists public.billing_settings (
  id boolean primary key default true check (id),
  beta_free_membership boolean not null default true,
  updated_at timestamptz not null default timezone('utc'::text, now())
);

insert into public.billing_settings (id, beta_free_membership)
values (true, true)
on conflict (id) do nothing;

alter table public.billing_settings enable row level security;

drop policy if exists "Billing settings are readable by everyone" on public.billing_settings;
create policy "Billing settings are readable by everyone" on public.billing_settings
  for select using (true);

drop policy if exists "Service role can manage billing settings" on public.billing_settings;
create policy "Service role can manage billing settings" on public.billing_settings
  for all using (auth.role() = 'service_role')
  with check (auth.role() = 'service_role');

-- Ads kill switch (2026-11-22): ads show to Free/Guest only while true.
alter table public.billing_settings
  add column if not exists ads_enabled boolean not null default false;

alter table public.profiles
  add column if not exists plan text not null default 'free';

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'profiles_plan_check'
      and conrelid = 'public.profiles'::regclass
  ) then
    alter table public.profiles
      add constraint profiles_plan_check check (plan in ('free', 'plus', 'host', 'team'));
  end if;
end $$;

alter table public.user_subscriptions
  add column if not exists membership_plan text not null default 'free',
  add column if not exists membership_status text,
  add column if not exists membership_stripe_subscription_id text,
  add column if not exists membership_interval text,
  add column if not exists membership_period_end timestamptz,
  add column if not exists membership_cancel_at_period_end boolean not null default false,
  add column if not exists is_founding_member boolean not null default false;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'user_subscriptions_membership_plan_check'
      and conrelid = 'public.user_subscriptions'::regclass
  ) then
    alter table public.user_subscriptions
      add constraint user_subscriptions_membership_plan_check
      check (membership_plan in ('free', 'plus', 'host', 'team'));
  end if;

  if not exists (
    select 1 from pg_constraint
    where conname = 'user_subscriptions_membership_interval_check'
      and conrelid = 'public.user_subscriptions'::regclass
  ) then
    alter table public.user_subscriptions
      add constraint user_subscriptions_membership_interval_check
      check (membership_interval is null or membership_interval in ('month', 'year'));
  end if;
end $$;

create index if not exists idx_user_subscriptions_membership_stripe_sub
  on public.user_subscriptions(membership_stripe_subscription_id);

create or replace function public.guard_profile_billing_columns()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
begin
  if current_user not in ('anon', 'authenticated') then
    return new;
  end if;

  if tg_op = 'INSERT' then
    new.is_paid := false;
    new.tier := 'free';
    new.plan := 'free';
    new.has_ai_companion := false;
  else
    new.is_paid := old.is_paid;
    new.tier := old.tier;
    new.plan := old.plan;
    new.has_ai_companion := old.has_ai_companion;
  end if;
  return new;
end;
$$;

drop trigger if exists guard_profile_billing_columns on public.profiles;
create trigger guard_profile_billing_columns
  before insert or update on public.profiles
  for each row execute function public.guard_profile_billing_columns();

create or replace function public.sync_profile_paid_status()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_plan text;
  v_is_paid boolean;
  v_ai_active boolean;
begin
  if tg_op = 'DELETE' then
    update public.profiles
    set plan = 'free', is_paid = false, tier = 'free', has_ai_companion = false
    where id = old.user_id;
    return old;
  end if;

  if new.membership_status in ('active', 'trialing')
     and (new.membership_period_end is null or new.membership_period_end > now()) then
    v_plan := coalesce(new.membership_plan, 'free');
  else
    v_plan := 'free';
  end if;

  v_is_paid := (v_plan <> 'free');
  v_ai_active := (new.status in ('active', 'trialing')) and coalesce(new.has_ai_addon, false);

  update public.profiles
  set plan = v_plan,
      is_paid = v_is_paid,
      tier = case when v_is_paid then 'paid' else 'free' end,
      has_ai_companion = v_ai_active
  where id = new.user_id;
  return new;
end;
$$;

drop trigger if exists sync_profile_paid_status on public.user_subscriptions;
create trigger sync_profile_paid_status
  after insert or update of status, has_ai_addon, membership_plan, membership_status, membership_period_end or delete
  on public.user_subscriptions
  for each row execute function public.sync_profile_paid_status();

create or replace function public.plan_map_limit(p_plan text)
returns int
language sql
immutable
set search_path = public, pg_temp
as $$
  select case p_plan
    when 'plus' then 10
    when 'host' then 25
    when 'team' then 100
    else 1
  end;
$$;

create or replace function public.plan_capacity_limit(p_plan text)
returns int
language sql
immutable
set search_path = public, pg_temp
as $$
  select case p_plan
    when 'plus' then 50
    when 'host' then 150
    when 'team' then 250
    else 15
  end;
$$;

create or replace function public.effective_plan(p_user_id uuid)
returns text
language plpgsql
stable
security definer
set search_path = public, auth, pg_temp
as $$
declare
  v_is_guest boolean := false;
  v_plan text := 'free';
  v_beta boolean := true;
begin
  if p_user_id is null then
    return 'free';
  end if;

  select
    coalesce((raw_app_meta_data->>'is_guest')::boolean, is_anonymous, false)
    or coalesce(email like '%@guest.teemchat.local', false)
  into v_is_guest
  from auth.users
  where id = p_user_id;

  if coalesce(v_is_guest, false) then
    return 'free';
  end if;

  select coalesce(plan, 'free') into v_plan
  from public.profiles
  where id = p_user_id;

  v_plan := coalesce(v_plan, 'free');

  if v_plan = 'free' then
    select beta_free_membership into v_beta
    from public.billing_settings
    where id = true;

    if coalesce(v_beta, true) then
      return 'plus';
    end if;
  end if;

  return v_plan;
end;
$$;

create or replace function public.guard_space_billing_columns()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_cap_limit int;
begin
  if current_user not in ('anon', 'authenticated') then
    return new;
  end if;

  v_cap_limit := public.plan_capacity_limit(public.effective_plan(coalesce(auth.uid(), new.owner_id)));

  if tg_op = 'INSERT' then
    new.tier := 'free';
    new.max_capacity := least(greatest(coalesce(new.max_capacity, 15), 1), v_cap_limit);
  else
    new.tier := old.tier;
    if new.max_capacity is distinct from old.max_capacity then
      if new.max_capacity is null then
        new.max_capacity := old.max_capacity;
      else
        new.max_capacity := least(greatest(new.max_capacity, 1), v_cap_limit);
      end if;
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists guard_space_billing_columns on public.spaces;
create trigger guard_space_billing_columns
  before insert or update on public.spaces
  for each row execute function public.guard_space_billing_columns();

create or replace function public.enforce_space_map_limit()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_owner_id uuid;
  v_plan text;
  v_limit int;
  v_count int;
begin
  if current_user not in ('anon', 'authenticated') then
    return new;
  end if;

  v_owner_id := coalesce(new.owner_id, auth.uid());
  if v_owner_id is null then
    return new;
  end if;

  v_plan := public.effective_plan(v_owner_id);
  v_limit := public.plan_map_limit(v_plan);

  select count(*) into v_count
  from public.spaces
  where owner_id = v_owner_id;

  if v_count >= v_limit then
    raise exception 'Map limit reached (% maps on % plan). Upgrade your plan to create more.', v_limit, v_plan
      using errcode = 'P0001';
  end if;

  return new;
end;
$$;

drop trigger if exists enforce_space_map_limit on public.spaces;
create trigger enforce_space_map_limit
  before insert on public.spaces
  for each row execute function public.enforce_space_map_limit();

revoke execute on function public.guard_profile_billing_columns() from public, anon, authenticated;
revoke execute on function public.sync_profile_paid_status() from public, anon, authenticated;
revoke execute on function public.guard_space_billing_columns() from public, anon, authenticated;
revoke execute on function public.enforce_space_map_limit() from public, anon, authenticated;
revoke execute on function public.effective_plan(uuid) from public, anon, authenticated;
grant  execute on function public.effective_plan(uuid) to service_role;
revoke execute on function public.plan_map_limit(text) from public, anon;
grant  execute on function public.plan_map_limit(text) to authenticated, service_role;
revoke execute on function public.plan_capacity_limit(text) from public, anon;
grant  execute on function public.plan_capacity_limit(text) to authenticated, service_role;

-- ==========================================================
-- Migration: Verify Email Later (2026-11-21)
-- New email/password accounts sign in straight away, then prove they own the
-- address by entering a 6-digit code (Supabase email OTP, sent with
-- signInWithOtp + shouldCreateUser:false) or clicking the magic link.
--
-- 1. Keeps auto-confirm on, so Supabase's own "Confirm email" gate never blocks
--    sign-in (re-created here in case an earlier draft migration dropped it).
-- 2. public.email_verifications records who has proven inbox ownership. Only
--    SECURITY DEFINER functions write it, so users cannot mark themselves.
-- 3. Existing accounts are grandfathered as verified; Google/Apple sign-ups are
--    verified by their provider. Guests are exempt (they expire within a day).
-- 4. public.check_email_verification() returns the caller's status and records
--    verification when the caller's JWT was minted by an email OTP / magic link
--    in the last 15 minutes (the signed `amr` claim, so it cannot be faked).
-- 5. Friend requests and direct messages require a verified email (RLS).
-- 6. cleanup_unverified_accounts() deletes email accounts still unverified 7
--    days after sign-up (never paid or staff accounts). pg_cron is not
--    installed, so it also runs bounded, best effort, from each status check.
-- Idempotent: safe to re-run. Applying it deletes nothing by itself.
-- ==========================================================

-- 1. Auto-confirm (sign-in is never blocked on email confirmation)
create or replace function public.auto_confirm_new_user()
returns trigger as $$
begin
  if new.email_confirmed_at is null then
    new.email_confirmed_at := now();
  end if;
  return new;
end;
$$ language plpgsql security definer;

drop trigger if exists on_auth_user_created_auto_confirm on auth.users;
create trigger on_auth_user_created_auto_confirm
  before insert on auth.users
  for each row execute procedure public.auto_confirm_new_user();

revoke execute on function public.auto_confirm_new_user() from public, anon, authenticated;
alter function public.auto_confirm_new_user() set search_path = public, pg_temp;

-- 2. Verification records
create table if not exists public.email_verifications (
  user_id uuid primary key references auth.users(id) on delete cascade,
  method text not null default 'otp', -- 'otp', 'magiclink', 'google', 'apple', 'grandfathered', 'admin'
  verified_at timestamptz not null default now()
);

alter table public.email_verifications enable row level security;

drop policy if exists "Users can view their own email verification" on public.email_verifications;
create policy "Users can view their own email verification" on public.email_verifications
  for select using ((select auth.uid()) = user_id);
-- No insert/update/delete policies: only the SECURITY DEFINER functions below write it.

-- 3a. Grandfather every existing non-guest account
insert into public.email_verifications (user_id, method, verified_at)
select u.id, 'grandfathered', now()
from auth.users u
where coalesce((u.raw_app_meta_data->>'is_guest')::boolean, u.is_anonymous, false) is not true
on conflict (user_id) do nothing;

-- 3b. OAuth sign-ups arrive with a provider-verified email
create or replace function public.record_provider_email_verification()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_provider text := coalesce(new.raw_app_meta_data->>'provider', 'email');
begin
  if v_provider <> 'email'
     and coalesce((new.raw_app_meta_data->>'is_guest')::boolean, new.is_anonymous, false) is not true then
    insert into public.email_verifications (user_id, method)
    values (new.id, v_provider)
    on conflict (user_id) do nothing;
  end if;
  return new;
end;
$$;

drop trigger if exists on_auth_user_created_provider_verified on auth.users;
create trigger on_auth_user_created_provider_verified
  after insert on auth.users
  for each row execute procedure public.record_provider_email_verification();

revoke execute on function public.record_provider_email_verification() from public, anon, authenticated;

-- 4a. RLS helper: verified, or a guest (guests have no real inbox and expire in a day)
create or replace function private.is_email_verified(p_user uuid)
returns boolean
language sql
stable
security definer
set search_path = public, auth, pg_temp
as $$
  select p_user is not null and (
    exists (select 1 from public.email_verifications v where v.user_id = p_user)
    or exists (
      select 1 from auth.users u
      where u.id = p_user
        and coalesce((u.raw_app_meta_data->>'is_guest')::boolean, u.is_anonymous, false)
    )
  );
$$;

revoke execute on function private.is_email_verified(uuid) from public, anon;
grant execute on function private.is_email_verified(uuid) to authenticated, service_role;

-- 6. Cleanup (defined before 4b, which calls it)
create or replace function public.cleanup_unverified_accounts(p_limit int default 10, p_days int default 7)
returns int
language plpgsql
security definer
set search_path = public, auth, pg_temp
as $$
declare
  v_user record;
  v_deleted int := 0;
begin
  for v_user in
    select u.id
    from auth.users u
    left join public.profiles p on p.id = u.id
    where u.created_at < now() - make_interval(days => greatest(p_days, 1))
      and coalesce(u.raw_app_meta_data->>'provider', 'email') = 'email'
      and coalesce((u.raw_app_meta_data->>'is_guest')::boolean, u.is_anonymous, false) is not true
      and not exists (select 1 from public.email_verifications v where v.user_id = u.id)
      and coalesce(p.is_paid, false) = false
      and coalesce(p.plan, 'free') = 'free'
      and p.system_role is null
    order by u.created_at
    limit least(greatest(p_limit, 1), 100)
  loop
    begin
      -- Rows whose NOT NULL foreign key would otherwise block the delete (as purge_guest_user).
      delete from public.messages where sender_id = v_user.id;
      delete from public.user_reports where reporter_id = v_user.id;
      delete from public.call_sessions where started_by = v_user.id;
      delete from public.spaces where owner_id = v_user.id;
      delete from auth.users where id = v_user.id;
      v_deleted := v_deleted + 1;
    exception when others then
      raise notice 'cleanup_unverified_accounts: skipped % (%)', v_user.id, sqlerrm;
    end;
  end loop;
  return v_deleted;
end;
$$;

revoke execute on function public.cleanup_unverified_accounts(int, int) from public, anon, authenticated;
grant execute on function public.cleanup_unverified_accounts(int, int) to service_role;

-- 4b. Status check + verification capture for the signed-in user
create or replace function public.check_email_verification()
returns boolean
language plpgsql
security definer
set search_path = public, auth, pg_temp
as $$
declare
  v_uid uuid := auth.uid();
  v_amr jsonb := coalesce(auth.jwt() -> 'amr', '[]'::jsonb);
  v_method text;
begin
  if v_uid is null then
    return false;
  end if;

  -- Best effort, bounded housekeeping (no pg_cron); never blocks the status check.
  begin
    perform public.cleanup_unverified_accounts(5, 7);
  exception when others then
    null;
  end;

  if private.is_email_verified(v_uid) then
    return true;
  end if;

  -- A session minted by an email OTP / magic link proves the caller reads this inbox.
  select elem->>'method' into v_method
  from jsonb_array_elements(case when jsonb_typeof(v_amr) = 'array' then v_amr else '[]'::jsonb end) elem
  -- Never 'password' / 'email/signup': those come from the (unverified) sign-up itself.
  where elem->>'method' in ('otp', 'magiclink', 'recovery')
    and coalesce((elem->>'timestamp')::bigint, 0) >= extract(epoch from now())::bigint - 900
  limit 1;

  if v_method is null then
    return false;
  end if;

  insert into public.email_verifications (user_id, method)
  values (v_uid, case when v_method = 'magiclink' then 'magiclink' else 'otp' end)
  on conflict (user_id) do nothing;
  return true;
end;
$$;

revoke execute on function public.check_email_verification() from public, anon;
grant execute on function public.check_email_verification() to authenticated;

-- 5. Friend requests and DMs need a verified email (existing conditions kept)
drop policy if exists "Users can send friend requests" on public.friend_requests;
create policy "Users can send friend requests" on public.friend_requests
  for insert with check (
    (select auth.uid()) = sender_id
    and status = 'pending'
    and private.can_befriend(sender_id, receiver_id)
    and private.is_email_verified((select auth.uid()))
  );

drop policy if exists "Participants can send direct messages" on public.direct_messages;
create policy "Participants can send direct messages" on public.direct_messages
  for insert with check (
    (select auth.uid()) = sender_id
    and private.is_email_verified((select auth.uid()))
    and exists (
      select 1 from public.buddy_conversations c
      where c.id = conversation_id
        and (select auth.uid()) in (c.user_one, c.user_two)
        and private.can_contact(
          (select auth.uid()),
          case when c.user_one = (select auth.uid()) then c.user_two else c.user_one end
        )
    )
  );


-- ==========================================================
-- Mirrored from supabase/migrations/20261212_space_events_rsvp.sql
-- ==========================================================
-- ==========================================================
-- Space events + RSVP (2026-12-12)
-- * space_meetings.is_event: a meeting the host lists in the public
--   "Upcoming events" directory (only shown for public spaces).
-- * meeting_rsvps: one row per user per meeting ('going' | 'interested').
-- Additive and idempotent: nothing is dropped or rewritten.
-- ==========================================================

alter table public.space_meetings
  add column if not exists is_event boolean not null default false;

create index if not exists idx_space_meetings_events_start
  on public.space_meetings(starts_at)
  where is_event;

create table if not exists public.meeting_rsvps (
  meeting_id uuid references public.space_meetings(id) on delete cascade not null,
  user_id uuid references public.profiles(id) on delete cascade not null,
  status text not null default 'going' check (status in ('going', 'interested')),
  created_at timestamptz default timezone('utc'::text, now()) not null,
  primary key (meeting_id, user_id)
);
alter table public.meeting_rsvps enable row level security;
create index if not exists idx_meeting_rsvps_user on public.meeting_rsvps(user_id);

-- "Can see the meeting's space" (member, or public / unlisted space).
create or replace function private.can_view_meeting(p_meeting uuid)
returns boolean
language sql
stable security definer
set search_path = public
as $$
  select exists (
    select 1 from public.space_meetings m
    where m.id = p_meeting and private.can_view_space(m.space_id)
  );
$$;
revoke all on function private.can_view_meeting(uuid) from public, anon;
grant execute on function private.can_view_meeting(uuid) to authenticated, service_role;

drop policy if exists "Space viewers can read RSVPs" on public.meeting_rsvps;
create policy "Space viewers can read RSVPs" on public.meeting_rsvps
  for select using (private.can_view_meeting(meeting_id));

drop policy if exists "Users can RSVP for themselves" on public.meeting_rsvps;
create policy "Users can RSVP for themselves" on public.meeting_rsvps
  for insert with check (
    user_id = (select auth.uid())
    and private.can_view_meeting(meeting_id)
    and not exists (
      select 1 from public.space_meetings m
      where m.id = meeting_id
        and private.has_space_restriction(m.space_id, (select auth.uid()), 'ban')
    )
  );

drop policy if exists "Users can change their RSVP" on public.meeting_rsvps;
create policy "Users can change their RSVP" on public.meeting_rsvps
  for update using (user_id = (select auth.uid()))
  with check (user_id = (select auth.uid()) and private.can_view_meeting(meeting_id));

drop policy if exists "Users can remove their RSVP" on public.meeting_rsvps;
create policy "Users can remove their RSVP" on public.meeting_rsvps
  for delete using (user_id = (select auth.uid()));

grant select, insert, update, delete on public.meeting_rsvps to authenticated;


-- ==========================================================
-- Mirrored from supabase/migrations/20261213_cosmetics_shop.sql
-- ==========================================================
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


-- ==========================================================
-- Mirrored from supabase/migrations/20261214_push_notifications.sql
-- ==========================================================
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
