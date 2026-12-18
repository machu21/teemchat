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
