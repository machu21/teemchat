import { NextRequest, NextResponse } from 'next/server';
import { createClient } from '@supabase/supabase-js';
import { RATE_LIMITS, checkRateLimit } from '@/lib/rateLimit';
import { deliver, serviceClient, type PushTarget } from '@/lib/push/server';
import { parseNotifyRequest } from '@/lib/push/notifyRequest';

export const runtime = 'nodejs';

const supabaseUrl = process.env.NEXT_PUBLIC_SUPABASE_URL || process.env.SUPABASE_URL || '';
const supabaseAnonKey = process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY || process.env.SUPABASE_ANON_KEY || '';

/**
 * POST /api/push/notify  { kind: 'dm' | 'friend_request' | 'game_invite' | 'game_turn', id: uuid }
 * Called by the sender's app right after the action. The database function
 * push_targets_for checks that the caller really caused the event, applies
 * blocks, preferences and dedupe, and returns the devices to notify.
 */
export async function POST(req: NextRequest) {
  const token = req.headers.get('authorization')?.replace(/^Bearer\s+/i, '').trim();
  if (!token) return NextResponse.json({ error: 'Unauthorized' }, { status: 401 });

  const anon = createClient(supabaseUrl, supabaseAnonKey, { auth: { persistSession: false } });
  const { data: { user }, error } = await anon.auth.getUser(token);
  if (error || !user) return NextResponse.json({ error: 'Unauthorized' }, { status: 401 });

  const rate = checkRateLimit(`user:push-notify:${user.id}`, RATE_LIMITS.USER_PUSH_NOTIFY);
  if (!rate.success) return NextResponse.json({ error: 'Too many requests' }, { status: 429 });

  let body: unknown;
  try {
    body = await req.json();
  } catch {
    return NextResponse.json({ error: 'Invalid JSON' }, { status: 400 });
  }
  const parsed = parseNotifyRequest(body);
  if (!parsed) return NextResponse.json({ error: 'Invalid request' }, { status: 400 });

  const db = serviceClient();
  if (!db) return NextResponse.json({ sent: 0, configured: false });

  const { data, error: rpcError } = await db.rpc('push_targets_for', {
    p_kind: parsed.kind,
    p_ref: parsed.id,
    p_actor: user.id,
  });
  if (rpcError) {
    console.error('push_targets_for failed:', rpcError.message);
    return NextResponse.json({ sent: 0 }, { status: 200 });
  }
  const result = await deliver(db, (data ?? []) as PushTarget[]);
  return NextResponse.json(result);
}
