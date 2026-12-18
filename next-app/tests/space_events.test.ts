import { describe, it, expect, vi, beforeEach } from 'vitest';

const calls: { table: string; op: string; args: unknown[] }[] = [];
type Result = { data: unknown; error: unknown };
let nextResult: Result = { data: [], error: null };
/** Results for successive awaited queries; falls back to nextResult. */
let queue: Result[] = [];

function builder(table: string) {
  const chain: Record<string, unknown> = {};
  const record = (op: string) => (...args: unknown[]) => {
    calls.push({ table, op, args });
    return chain;
  };
  for (const op of ['select', 'eq', 'in', 'gte', 'order', 'limit', 'delete', 'upsert', 'insert', 'maybeSingle', 'single']) {
    chain[op] = record(op);
  }
  chain.then = (resolve: (v: unknown) => unknown) => resolve(queue.length ? queue.shift() : nextResult);
  return chain;
}

vi.mock('../src/lib/supabase', () => ({
  supabase: { from: vi.fn((t: string) => builder(t)), channel: vi.fn(), auth: { getSession: vi.fn() } },
  removeRealtimeChannel: vi.fn(),
  cleanupExistingChannel: vi.fn(),
}));

import { EMPTY_RSVP, EventService, applyRsvpChange, nextRsvp, summarizeRsvps } from '../src/lib/services/events';
import { MeetingService, isMissingColumn } from '../src/lib/services/meetings';

const M1 = '11111111-1111-4111-8111-111111111111';
const M2 = '22222222-2222-4222-8222-222222222222';
const ME = '33333333-3333-4333-8333-333333333333';
const OTHER = '44444444-4444-4444-8444-444444444444';

beforeEach(() => {
  calls.length = 0;
  nextResult = { data: [], error: null };
  queue = [];
});

describe('RSVP helpers', () => {
  it('summarizes counts and the viewer answer, ignoring unknown rows', () => {
    const out = summarizeRsvps(
      [
        { meeting_id: M1, user_id: ME, status: 'going' },
        { meeting_id: M1, user_id: OTHER, status: 'going' },
        { meeting_id: M1, user_id: 'x', status: 'interested' },
        { meeting_id: M2, user_id: OTHER, status: 'maybe' },
        { meeting_id: 'not-asked', user_id: ME, status: 'going' },
      ],
      [M1, M2],
      ME
    );
    expect(out[M1]).toEqual({ going: 2, interested: 1, mine: 'going' });
    expect(out[M2]).toEqual(EMPTY_RSVP);
    expect(out['not-asked']).toBeUndefined();
  });

  it('toggles: same button clears, other button switches', () => {
    expect(nextRsvp(null, 'going')).toBe('going');
    expect(nextRsvp('going', 'going')).toBeNull();
    expect(nextRsvp('going', 'interested')).toBe('interested');
  });

  it('applies a change of answer to counts without going negative', () => {
    const s = { going: 3, interested: 1, mine: 'going' as const };
    expect(applyRsvpChange(s, 'interested')).toEqual({ going: 2, interested: 2, mine: 'interested' });
    expect(applyRsvpChange(s, null)).toEqual({ going: 2, interested: 1, mine: null });
    expect(applyRsvpChange({ going: 0, interested: 0, mine: 'going' }, null).going).toBe(0);
    expect(applyRsvpChange(EMPTY_RSVP, 'going')).toEqual({ going: 1, interested: 0, mine: 'going' });
  });

  it('detects the not-yet-migrated column error', () => {
    expect(isMissingColumn({ code: '42703' })).toBe(true);
    expect(isMissingColumn({ code: '42501' })).toBe(false);
    expect(isMissingColumn(null)).toBe(false);
  });
});

describe('EventService', () => {
  it('rejects bad ids without touching the database', async () => {
    expect(await EventService.setRsvp('nope', ME, 'going')).toBe(false);
    expect(await EventService.summaries(['nope'], ME)).toEqual({});
    expect(calls).toHaveLength(0);
  });

  it('upserts on the composite key and deletes to clear', async () => {
    expect(await EventService.setRsvp(M1, ME, 'interested')).toBe(true);
    const up = calls.find((c) => c.op === 'upsert');
    expect(up?.table).toBe('meeting_rsvps');
    expect(up?.args[0]).toEqual({ meeting_id: M1, user_id: ME, status: 'interested' });
    expect(up?.args[1]).toEqual({ onConflict: 'meeting_id,user_id' });

    calls.length = 0;
    expect(await EventService.setRsvp(M1, ME, null)).toBe(true);
    expect(calls.map((c) => c.op)).toEqual(['delete', 'eq', 'eq']);
  });

  it('lists only public events and maps rows', async () => {
    const start = new Date(Date.now() + 60 * 60_000).toISOString();
    nextResult = {
      data: [
        {
          id: M1, space_id: OTHER, room_id: null, title: 'Game night', agenda: null, starts_at: start,
          duration_min: 60, created_by: ME, is_event: true, spaces: { name: 'Arcade', slug: 'arcade', visibility: 'public' },
        },
      ],
      error: null,
    };
    const list = await EventService.listPublicUpcoming();
    expect(list).toHaveLength(1);
    expect(list[0]).toMatchObject({ title: 'Game night', spaceName: 'Arcade', spaceSlug: 'arcade', isEvent: true, durationMin: 60 });
    const eqs = calls.filter((c) => c.op === 'eq').map((c) => c.args);
    expect(eqs).toContainEqual(['is_event', true]);
    expect(eqs).toContainEqual(['spaces.visibility', 'public']);
  });

  it('returns no events when the database has no is_event column yet', async () => {
    nextResult = { data: null, error: { code: '42703' } };
    expect(await EventService.listPublicUpcoming()).toEqual([]);
  });
});

describe('MeetingService event flag', () => {
  it('sends is_event only when asked', async () => {
    const startsAt = new Date(Date.now() + 60 * 60_000);
    nextResult = {
      data: { id: M1, space_id: OTHER, room_id: null, title: 'T', agenda: null, starts_at: startsAt.toISOString(), duration_min: 30, created_by: ME, is_event: true },
      error: null,
    };
    const res = await MeetingService.create(OTHER, ME, { title: 'T', startsAt, durationMin: 30, roomId: null, isEvent: true });
    expect(res.meeting?.isEvent).toBe(true);
    expect((calls.find((c) => c.op === 'insert')?.args[0] as Record<string, unknown>).is_event).toBe(true);

    calls.length = 0;
    await MeetingService.create(OTHER, ME, { title: 'T', startsAt, durationMin: 30, roomId: null });
    expect(calls.find((c) => c.op === 'insert')?.args[0]).not.toHaveProperty('is_event');
  });

  it('falls back to the old columns before the migration is applied', async () => {
    const startsAt = new Date(Date.now() + 60 * 60_000).toISOString();
    queue = [
      { data: null, error: { code: '42703' } },
      { data: [{ id: M1, space_id: OTHER, room_id: null, title: 'Old', agenda: null, starts_at: startsAt, duration_min: 30, created_by: ME }], error: null },
    ];
    const list = await MeetingService.listUpcoming(OTHER);
    expect(list.map((m) => m.title)).toEqual(['Old']);
    expect(list[0].isEvent).toBe(false);
    const selects = calls.filter((c) => c.op === 'select').map((c) => String(c.args[0]));
    expect(selects[0]).toContain('is_event');
    expect(selects[1]).not.toContain('is_event');
  });
});
