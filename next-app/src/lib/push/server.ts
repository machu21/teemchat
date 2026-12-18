import { createSign } from 'node:crypto';
import { connect } from 'node:http2';
import * as webpush from 'web-push';
import { createClient, type SupabaseClient } from '@supabase/supabase-js';

/**
 * Server-side push delivery. Never import from client code.
 *
 * Environment (all optional; a missing channel is skipped, not an error):
 *  - Web push: NEXT_PUBLIC_VAPID_PUBLIC_KEY, VAPID_PRIVATE_KEY, VAPID_SUBJECT (mailto: or https:)
 *  - Android (FCM HTTP v1): FIREBASE_SERVICE_ACCOUNT (service account JSON, raw or base64)
 *  - iOS (APNs): APNS_KEY (.p8 contents), APNS_KEY_ID, APNS_TEAM_ID,
 *    APNS_BUNDLE_ID (default com.antigravity.virtualworld), APNS_ENV ('production' | 'development')
 */

export interface PushTarget {
  subscription_id: string;
  platform: 'web' | 'android' | 'ios';
  token: string;
  keys: { p256dh?: string; auth?: string } | null;
  title: string;
  body: string;
  url: string;
  tag: string;
}

export interface PushPayload {
  title: string;
  body: string;
  url: string;
  tag: string;
}

export type SendResult = 'ok' | 'gone' | 'skipped' | 'error';

export function serviceClient(): SupabaseClient | null {
  const url = process.env.NEXT_PUBLIC_SUPABASE_URL?.trim();
  const key = process.env.SUPABASE_SERVICE_ROLE_KEY?.trim();
  if (!url || !key) return null;
  return createClient(url, key, { auth: { persistSession: false, autoRefreshToken: false } });
}

/** Only same-site relative paths may be opened from a notification. */
export function safeNotificationUrl(url: string): string {
  return typeof url === 'string' && url.startsWith('/') && !url.startsWith('//') ? url.slice(0, 300) : '/dashboard';
}

export function toPayload(t: PushTarget): PushPayload {
  return {
    title: String(t.title || 'TeemChat').slice(0, 80),
    body: String(t.body || '').slice(0, 180),
    url: safeNotificationUrl(t.url),
    tag: String(t.tag || 'teemchat').slice(0, 64),
  };
}

// ---------------------------------------------------------------- web push

let vapidReady: boolean | null = null;
function ensureVapid(): boolean {
  if (vapidReady !== null) return vapidReady;
  const pub = process.env.NEXT_PUBLIC_VAPID_PUBLIC_KEY?.trim();
  const priv = process.env.VAPID_PRIVATE_KEY?.trim();
  const subject = process.env.VAPID_SUBJECT?.trim() || 'https://www.teemchat.chat';
  vapidReady = Boolean(pub && priv);
  if (vapidReady) webpush.setVapidDetails(subject, pub as string, priv as string);
  return vapidReady;
}

async function sendWeb(t: PushTarget, p: PushPayload): Promise<SendResult> {
  if (!ensureVapid()) return 'skipped';
  if (!t.keys?.p256dh || !t.keys?.auth) return 'gone';
  try {
    await webpush.sendNotification(
      { endpoint: t.token, keys: { p256dh: t.keys.p256dh, auth: t.keys.auth } },
      JSON.stringify(p),
      { TTL: 60 * 60, urgency: 'normal', topic: p.tag.replace(/[^A-Za-z0-9_-]/g, '').slice(0, 32) || undefined }
    );
    return 'ok';
  } catch (e) {
    const status = (e as { statusCode?: number }).statusCode;
    return status === 404 || status === 410 ? 'gone' : 'error';
  }
}

// ---------------------------------------------------------------- shared JWT

function base64url(input: Buffer | string): string {
  return Buffer.from(input).toString('base64').replace(/=+$/, '').replace(/\+/g, '-').replace(/\//g, '_');
}

/** Signs a compact JWT. ES256 uses raw r||s (JOSE) encoding. */
export function signJwt(header: object, claims: object, pem: string, alg: 'RS256' | 'ES256'): string {
  const input = `${base64url(JSON.stringify(header))}.${base64url(JSON.stringify(claims))}`;
  const signer = createSign('SHA256');
  signer.update(input);
  signer.end();
  const sig =
    alg === 'ES256' ? signer.sign({ key: pem, dsaEncoding: 'ieee-p1363' }) : signer.sign(pem);
  return `${input}.${base64url(sig)}`;
}

function normalizePem(raw: string): string {
  return raw.includes('\\n') ? raw.replace(/\\n/g, '\n') : raw;
}

// ---------------------------------------------------------------- FCM (Android)

interface ServiceAccount {
  project_id: string;
  client_email: string;
  private_key: string;
}

let serviceAccount: ServiceAccount | null | undefined;
function readServiceAccount(): ServiceAccount | null {
  if (serviceAccount !== undefined) return serviceAccount;
  const raw = process.env.FIREBASE_SERVICE_ACCOUNT?.trim();
  serviceAccount = null;
  if (!raw) return null;
  try {
    const json = raw.startsWith('{') ? raw : Buffer.from(raw, 'base64').toString('utf8');
    const sa = JSON.parse(json) as ServiceAccount;
    if (sa.project_id && sa.client_email && sa.private_key) serviceAccount = { ...sa, private_key: normalizePem(sa.private_key) };
  } catch {
    console.error('FIREBASE_SERVICE_ACCOUNT is not valid JSON');
  }
  return serviceAccount;
}

let fcmToken: { value: string; expiresAt: number } | null = null;
async function fcmAccessToken(sa: ServiceAccount): Promise<string | null> {
  if (fcmToken && fcmToken.expiresAt > Date.now() + 60_000) return fcmToken.value;
  const now = Math.floor(Date.now() / 1000);
  const assertion = signJwt(
    { alg: 'RS256', typ: 'JWT' },
    {
      iss: sa.client_email,
      scope: 'https://www.googleapis.com/auth/firebase.messaging',
      aud: 'https://oauth2.googleapis.com/token',
      iat: now,
      exp: now + 3600,
    },
    sa.private_key,
    'RS256'
  );
  const res = await fetch('https://oauth2.googleapis.com/token', {
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({ grant_type: 'urn:ietf:params:oauth:grant-type:jwt-bearer', assertion }),
  });
  if (!res.ok) return null;
  const data = (await res.json()) as { access_token?: string; expires_in?: number };
  if (!data.access_token) return null;
  fcmToken = { value: data.access_token, expiresAt: Date.now() + (data.expires_in ?? 3600) * 1000 };
  return fcmToken.value;
}

async function sendFcm(t: PushTarget, p: PushPayload): Promise<SendResult> {
  const sa = readServiceAccount();
  if (!sa) return 'skipped';
  const access = await fcmAccessToken(sa);
  if (!access) return 'error';
  const res = await fetch(`https://fcm.googleapis.com/v1/projects/${sa.project_id}/messages:send`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${access}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({
      message: {
        token: t.token,
        notification: { title: p.title, body: p.body },
        data: { url: p.url, tag: p.tag },
        android: { priority: 'high', notification: { tag: p.tag } },
      },
    }),
  });
  if (res.ok) return 'ok';
  if (res.status === 404) return 'gone';
  const text = await res.text().catch(() => '');
  return /UNREGISTERED|registration-token-not-registered/i.test(text) ? 'gone' : 'error';
}

// ---------------------------------------------------------------- APNs (iOS)

let apnsJwt: { value: string; issuedAt: number } | null = null;
function apnsToken(): string | null {
  const key = process.env.APNS_KEY?.trim();
  const keyId = process.env.APNS_KEY_ID?.trim();
  const teamId = process.env.APNS_TEAM_ID?.trim();
  if (!key || !keyId || !teamId) return null;
  // Apple accepts a token for up to an hour; refresh every 50 minutes.
  if (apnsJwt && Date.now() - apnsJwt.issuedAt < 50 * 60_000) return apnsJwt.value;
  const value = signJwt({ alg: 'ES256', kid: keyId }, { iss: teamId, iat: Math.floor(Date.now() / 1000) }, normalizePem(key), 'ES256');
  apnsJwt = { value, issuedAt: Date.now() };
  return value;
}

async function sendApns(t: PushTarget, p: PushPayload): Promise<SendResult> {
  const jwt = apnsToken();
  if (!jwt) return 'skipped';
  if (!/^[0-9a-f]{32,200}$/i.test(t.token)) return 'gone';
  const host = process.env.APNS_ENV === 'development' ? 'https://api.sandbox.push.apple.com' : 'https://api.push.apple.com';
  const topic = process.env.APNS_BUNDLE_ID?.trim() || 'com.antigravity.virtualworld';
  const body = JSON.stringify({
    aps: { alert: { title: p.title, body: p.body }, sound: 'default', 'thread-id': p.tag },
    url: p.url,
    tag: p.tag,
  });

  return new Promise<SendResult>((resolve) => {
    let settled = false;
    const done = (r: SendResult) => {
      if (settled) return;
      settled = true;
      client.close();
      resolve(r);
    };
    const client = connect(host);
    client.on('error', () => done('error'));
    const req = client.request({
      ':method': 'POST',
      ':path': `/3/device/${t.token}`,
      authorization: `bearer ${jwt}`,
      'apns-topic': topic,
      'apns-push-type': 'alert',
      'apns-priority': '10',
      'apns-collapse-id': p.tag.slice(0, 64),
      'content-type': 'application/json',
    });
    req.setTimeout(10_000, () => done('error'));
    let status = 0;
    req.on('response', (headers) => {
      status = Number(headers[':status']) || 0;
    });
    req.on('data', () => {});
    // 410 = the device token is no longer active; anything else is a failure.
    req.on('end', () => done(status === 200 ? 'ok' : status === 410 ? 'gone' : 'error'));
    req.on('error', () => done('error'));
    req.end(body);
  });
}

// ---------------------------------------------------------------- deliver

export async function sendOne(t: PushTarget): Promise<SendResult> {
  const p = toPayload(t);
  try {
    if (t.platform === 'web') return await sendWeb(t, p);
    if (t.platform === 'android') return await sendFcm(t, p);
    if (t.platform === 'ios') return await sendApns(t, p);
    return 'skipped';
  } catch {
    return 'error';
  }
}

/** Sends to every target, then removes subscriptions the push service rejected as gone. */
export async function deliver(db: SupabaseClient, targets: PushTarget[]): Promise<{ sent: number; removed: number }> {
  const results = await Promise.all(targets.map((t) => sendOne(t)));
  const gone = targets.filter((_, i) => results[i] === 'gone').map((t) => t.subscription_id);
  if (gone.length > 0) {
    await db.rpc('remove_push_subscriptions', { p_ids: gone });
  }
  return { sent: results.filter((r) => r === 'ok').length, removed: gone.length };
}
