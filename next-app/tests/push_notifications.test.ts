import { describe, it, expect, vi, beforeAll } from 'vitest';
import { generateKeyPairSync, createVerify } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import * as webpush from 'web-push';

vi.mock('../src/lib/supabase', () => ({
  supabase: { from: vi.fn(), rpc: vi.fn(), auth: { getSession: vi.fn() }, channel: vi.fn() },
  removeRealtimeChannel: vi.fn(),
  cleanupExistingChannel: vi.fn(),
}));

import { parseNotifyRequest } from '../src/lib/push/notifyRequest';
import { urlBase64ToUint8Array } from '../src/lib/push/client';
import { deliver, safeNotificationUrl, signJwt, toPayload, type PushTarget } from '../src/lib/push/server';

const ID = '11111111-1111-4111-8111-111111111111';
const migration = readFileSync(resolve(__dirname, '..', '..', 'supabase/migrations/20261214_push_notifications.sql'), 'utf8');

function decode(part: string) {
  return JSON.parse(Buffer.from(part.replace(/-/g, '+').replace(/_/g, '/'), 'base64').toString('utf8'));
}

describe('notify request validation', () => {
  it('accepts known kinds with a uuid', () => {
    expect(parseNotifyRequest({ kind: 'dm', id: ID })).toEqual({ kind: 'dm', id: ID });
    expect(parseNotifyRequest({ kind: 'game_turn', id: ID })).toEqual({ kind: 'game_turn', id: ID });
  });

  it('rejects anything else', () => {
    expect(parseNotifyRequest({ kind: 'broadcast', id: ID })).toBeNull();
    expect(parseNotifyRequest({ kind: 'dm', id: 'x' })).toBeNull();
    expect(parseNotifyRequest({ kind: 'dm' })).toBeNull();
    expect(parseNotifyRequest(null)).toBeNull();
    expect(parseNotifyRequest('dm')).toBeNull();
  });
});

describe('notification payloads', () => {
  it('only opens same-site paths', () => {
    expect(safeNotificationUrl('/dashboard?dm=1')).toBe('/dashboard?dm=1');
    expect(safeNotificationUrl('https://evil.example')).toBe('/dashboard');
    expect(safeNotificationUrl('//evil.example')).toBe('/dashboard');
    expect(safeNotificationUrl('javascript:alert(1)')).toBe('/dashboard');
  });

  it('trims long text and fills defaults', () => {
    const p = toPayload({
      subscription_id: ID, platform: 'web', token: 't', keys: null,
      title: '', body: 'x'.repeat(500), url: 'https://x', tag: '',
    });
    expect(p.title).toBe('TeemChat');
    expect(p.body).toHaveLength(180);
    expect(p.url).toBe('/dashboard');
    expect(p.tag).toBe('teemchat');
  });

  it('decodes a VAPID key for the Push API', () => {
    const { publicKey } = webpush.generateVAPIDKeys();
    const bytes = urlBase64ToUint8Array(publicKey);
    expect(bytes).toBeInstanceOf(Uint8Array);
    expect(bytes.length).toBe(65); // uncompressed P-256 point
    expect(bytes[0]).toBe(4);
  });
});

describe('JWT signing (FCM uses RS256, APNs uses ES256)', () => {
  it('RS256 verifies with the public key', () => {
    const { privateKey, publicKey } = generateKeyPairSync('rsa', { modulusLength: 2048 });
    const pem = privateKey.export({ type: 'pkcs8', format: 'pem' }).toString();
    const jwt = signJwt({ alg: 'RS256', typ: 'JWT' }, { iss: 'a@b' }, pem, 'RS256');
    const [h, c, s] = jwt.split('.');
    expect(decode(h).alg).toBe('RS256');
    expect(decode(c).iss).toBe('a@b');
    const ok = createVerify('SHA256').update(`${h}.${c}`).verify(publicKey, Buffer.from(s.replace(/-/g, '+').replace(/_/g, '/'), 'base64'));
    expect(ok).toBe(true);
  });

  it('ES256 produces a 64-byte JOSE signature that verifies', () => {
    const { privateKey, publicKey } = generateKeyPairSync('ec', { namedCurve: 'P-256' });
    const pem = privateKey.export({ type: 'pkcs8', format: 'pem' }).toString();
    const jwt = signJwt({ alg: 'ES256', kid: 'K' }, { iss: 'TEAM' }, pem, 'ES256');
    const [h, c, s] = jwt.split('.');
    const sig = Buffer.from(s.replace(/-/g, '+').replace(/_/g, '/'), 'base64');
    expect(sig.length).toBe(64);
    const ok = createVerify('SHA256').update(`${h}.${c}`).verify({ key: publicKey, dsaEncoding: 'ieee-p1363' }, sig);
    expect(ok).toBe(true);
  });
});

describe('deliver', () => {
  beforeAll(() => {
    const keys = webpush.generateVAPIDKeys();
    process.env.NEXT_PUBLIC_VAPID_PUBLIC_KEY = keys.publicKey;
    process.env.VAPID_PRIVATE_KEY = keys.privateKey;
  });

  it('removes subscriptions that can never work and skips unconfigured channels', async () => {
    const rpc = vi.fn().mockResolvedValue({ error: null });
    const db = { rpc } as never;
    const base = { title: 'T', body: 'B', url: '/dashboard', tag: 'x' };
    const targets: PushTarget[] = [
      // Web subscription with no keys: unusable, removed.
      { subscription_id: 'web-broken', platform: 'web', token: 'https://push.example/abc', keys: null, ...base },
      // Android without FIREBASE_SERVICE_ACCOUNT: skipped, kept.
      { subscription_id: 'android', platform: 'android', token: 'fcm-token-123', keys: null, ...base },
      // iOS without APNs keys: skipped, kept.
      { subscription_id: 'ios', platform: 'ios', token: 'ab'.repeat(32), keys: null, ...base },
    ];
    const res = await deliver(db, targets);
    expect(res).toEqual({ sent: 0, removed: 1 });
    expect(rpc).toHaveBeenCalledWith('remove_push_subscriptions', { p_ids: ['web-broken'] });
  });

  it('does nothing for an empty list', async () => {
    const rpc = vi.fn();
    const res = await deliver({ rpc } as never, []);
    expect(res).toEqual({ sent: 0, removed: 0 });
    expect(rpc).not.toHaveBeenCalled();
  });
});

describe('push SQL safety', () => {
  it('server-only functions are not callable by users', () => {
    for (const fn of [
      'push_targets_for(text, uuid, uuid)',
      'push_due_reminders()',
      'remove_push_subscriptions(uuid[])',
    ]) {
      expect(migration).toContain(`revoke all on function public.${fn} from public, anon, authenticated;`);
      expect(migration).toContain(`grant execute on function public.${fn} to service_role;`);
    }
    expect(migration).toContain('alter table public.push_log enable row level security;');
    expect(migration).not.toMatch(/on public\.push_log\s+for/);
    expect(migration).not.toMatch(/drop table/i);
  });

  it('checks the actor caused the event before notifying', () => {
    expect(migration).toMatch(/m\.sender_id = p_actor/);
    expect(migration).toMatch(/r\.sender_id = p_actor and r\.status = 'pending'/);
    expect(migration).toMatch(/private\.is_blocked_between\(p_actor, v_recipient\)/);
  });
});
