import { supabase } from '../supabase';
import { isMissingColumn, upcomingOnly, type MeetingWithSpace } from './meetings';

const UUID_REGEX = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export type RsvpStatus = 'going' | 'interested';

export interface RsvpSummary {
  going: number;
  interested: number;
  /** The signed-in user's answer, or null. */
  mine: RsvpStatus | null;
}

export const EMPTY_RSVP: RsvpSummary = { going: 0, interested: 0, mine: null };

interface RsvpRow {
  meeting_id: string;
  user_id: string;
  status: string;
}

function isRsvpStatus(v: unknown): v is RsvpStatus {
  return v === 'going' || v === 'interested';
}

/** Folds RSVP rows into per-meeting counts plus the viewer's own answer. */
export function summarizeRsvps(rows: RsvpRow[], meetingIds: string[], userId: string | null): Record<string, RsvpSummary> {
  const out: Record<string, RsvpSummary> = {};
  for (const id of meetingIds) out[id] = { ...EMPTY_RSVP };
  for (const r of rows) {
    const s = out[r.meeting_id];
    if (!s || !isRsvpStatus(r.status)) continue;
    s[r.status] += 1;
    if (userId && r.user_id === userId) s.mine = r.status;
  }
  return out;
}

/**
 * The next RSVP after pressing a button: pressing the answer you already gave
 * clears it, pressing the other one switches.
 */
export function nextRsvp(current: RsvpStatus | null, pressed: RsvpStatus): RsvpStatus | null {
  return current === pressed ? null : pressed;
}

/** Applies a change of the viewer's answer to a summary without refetching. */
export function applyRsvpChange(summary: RsvpSummary, next: RsvpStatus | null): RsvpSummary {
  const s = { ...summary };
  if (s.mine) s[s.mine] = Math.max(0, s[s.mine] - 1);
  if (next) s[next] += 1;
  s.mine = next;
  return s;
}

interface EventRow {
  id: string;
  space_id: string;
  room_id: string | null;
  title: string;
  agenda: string | null;
  starts_at: string;
  duration_min: number;
  created_by: string | null;
  is_event: boolean | null;
  spaces?: { name?: string; slug?: string | null; visibility?: string } | null;
}

export class EventService {
  /** RSVP counts and the viewer's own answer for a set of meetings. */
  static async summaries(meetingIds: string[], userId: string | null): Promise<Record<string, RsvpSummary>> {
    const ids = meetingIds.filter((id) => UUID_REGEX.test(id)).slice(0, 100);
    if (ids.length === 0) return {};
    const { data, error } = await supabase
      .from('meeting_rsvps')
      .select('meeting_id, user_id, status')
      .in('meeting_id', ids)
      .limit(2000);
    if (error || !data) return summarizeRsvps([], ids, userId);
    return summarizeRsvps(data as RsvpRow[], ids, userId);
  }

  /** Sets (or clears, with null) the viewer's RSVP. Returns false on failure. */
  static async setRsvp(meetingId: string, userId: string, status: RsvpStatus | null): Promise<boolean> {
    if (!UUID_REGEX.test(meetingId) || !UUID_REGEX.test(userId)) return false;
    if (status === null) {
      const { error } = await supabase.from('meeting_rsvps').delete().eq('meeting_id', meetingId).eq('user_id', userId);
      return !error;
    }
    const { error } = await supabase
      .from('meeting_rsvps')
      .upsert({ meeting_id: meetingId, user_id: userId, status }, { onConflict: 'meeting_id,user_id' });
    return !error;
  }

  /** Upcoming events hosts listed publicly, across all public spaces. */
  static async listPublicUpcoming(limit = 12): Promise<MeetingWithSpace[]> {
    const since = new Date(Date.now() - 8 * 60 * 60_000).toISOString();
    const { data, error } = await supabase
      .from('space_meetings')
      .select(
        'id, space_id, room_id, title, agenda, starts_at, duration_min, created_by, is_event, spaces!inner(name, slug, visibility)'
      )
      .eq('is_event', true)
      .eq('spaces.visibility', 'public')
      .gte('starts_at', since)
      .order('starts_at', { ascending: true })
      .limit(Math.min(Math.max(limit, 1), 50));
    if (isMissingColumn(error) || error || !data) return [];
    return upcomingOnly(
      (data as unknown as EventRow[]).map((r) => ({
        id: r.id,
        spaceId: r.space_id,
        roomId: r.room_id,
        title: r.title,
        agenda: r.agenda,
        startsAt: new Date(r.starts_at),
        durationMin: Number(r.duration_min) || 30,
        createdBy: r.created_by,
        isEvent: true,
        spaceName: r.spaces?.name || 'Space',
        spaceSlug: r.spaces?.slug ?? null,
      }))
    );
  }
}
