import { NextRequest, NextResponse } from 'next/server';
import { timingSafeEqual } from 'node:crypto';
import { deliver, serviceClient, type PushTarget } from '@/lib/push/server';

export const runtime = 'nodejs';

function authorized(req: NextRequest): boolean {
  const secret = process.env.CRON_SECRET?.trim();
  if (!secret) return false;
  const given = req.headers.get('authorization')?.replace(/^Bearer\s+/i, '').trim() ?? '';
  const a = Buffer.from(given);
  const b = Buffer.from(secret);
  return a.length === b.length && timingSafeEqual(a, b);
}

/**
 * GET /api/push/reminders  (Authorization: Bearer $CRON_SECRET)
 * Sends "starting soon" pushes for events in the next 15 minutes to people
 * who RSVP'd. Safe to call as often as every minute: each person is reminded
 * once per event. Scheduled by .github/workflows/push-reminders.yml.
 */
export async function GET(req: NextRequest) {
  if (!authorized(req)) return NextResponse.json({ error: 'Unauthorized' }, { status: 401 });
  const db = serviceClient();
  if (!db) return NextResponse.json({ error: 'Not configured' }, { status: 503 });
  const { data, error } = await db.rpc('push_due_reminders');
  if (error) {
    console.error('push_due_reminders failed:', error.message);
    return NextResponse.json({ error: 'Reminder query failed' }, { status: 500 });
  }
  const result = await deliver(db, (data ?? []) as PushTarget[]);
  return NextResponse.json({ due: (data ?? []).length, ...result });
}
