'use client';

import { supabase } from '../supabase';
import { isIosApp, isNativeApp } from '../platform/nativeApp';
import type { PushKind } from './notifyRequest';

/**
 * Client side of push notifications.
 *
 * Web: a service worker (public/push-sw.js) + the Push API with the VAPID key
 * in NEXT_PUBLIC_VAPID_PUBLIC_KEY.
 * Native (Capacitor): @capacitor/push-notifications. Turned on only when
 * NEXT_PUBLIC_NATIVE_PUSH=1, because registering on Android without a
 * google-services.json (Firebase) crashes the app.
 */

const DEVICE_TOKEN_KEY = 'teem_push_device_token';
const SW_URL = '/push-sw.js';

export type PushSupport = 'native' | 'web' | 'none';

export interface PushPreferences {
  dms: boolean;
  friends: boolean;
  games: boolean;
  events: boolean;
}

export const DEFAULT_PUSH_PREFERENCES: PushPreferences = { dms: true, friends: true, games: true, events: true };

function vapidKey(): string {
  return process.env.NEXT_PUBLIC_VAPID_PUBLIC_KEY?.trim() || '';
}

export function pushSupport(): PushSupport {
  if (typeof window === 'undefined') return 'none';
  if (isNativeApp()) return process.env.NEXT_PUBLIC_NATIVE_PUSH === '1' ? 'native' : 'none';
  if (!('serviceWorker' in navigator) || !('PushManager' in window) || !('Notification' in window)) return 'none';
  return vapidKey() ? 'web' : 'none';
}

/** Base64url VAPID key to the Uint8Array the Push API wants. */
export function urlBase64ToUint8Array(base64: string): Uint8Array<ArrayBuffer> {
  const padding = '='.repeat((4 - (base64.length % 4)) % 4);
  const raw = atob((base64 + padding).replace(/-/g, '+').replace(/_/g, '/'));
  const out = new Uint8Array(new ArrayBuffer(raw.length));
  for (let i = 0; i < raw.length; i++) out[i] = raw.charCodeAt(i);
  return out;
}

function storedToken(): string | null {
  try {
    return localStorage.getItem(DEVICE_TOKEN_KEY);
  } catch {
    return null;
  }
}

function storeToken(token: string | null) {
  try {
    if (token) localStorage.setItem(DEVICE_TOKEN_KEY, token);
    else localStorage.removeItem(DEVICE_TOKEN_KEY);
  } catch {
    // Private mode: the device just won't remember it is subscribed.
  }
}

async function saveDevice(platform: 'web' | 'android' | 'ios', token: string, keys: Record<string, string> | null) {
  const { error } = await supabase.rpc('register_push_device', {
    p_platform: platform,
    p_token: token,
    p_keys: keys,
    p_user_agent: typeof navigator !== 'undefined' ? navigator.userAgent.slice(0, 300) : null,
  });
  if (error) throw new Error('Could not save this device. Please try again.');
  storeToken(token);
}

/** True when this browser / app already sends pushes for the signed-in user. */
export async function isPushEnabledHere(): Promise<boolean> {
  const support = pushSupport();
  if (support === 'none') return false;
  if (support === 'web') {
    if (Notification.permission !== 'granted') return false;
    const reg = await navigator.serviceWorker.getRegistration(SW_URL);
    const sub = await reg?.pushManager.getSubscription();
    return Boolean(sub && storedToken() === sub.endpoint);
  }
  return Boolean(storedToken());
}

async function enableWeb(): Promise<void> {
  const permission = await Notification.requestPermission();
  if (permission !== 'granted') {
    throw new Error('Notifications are blocked. Allow them in your browser settings, then try again.');
  }
  const reg = await navigator.serviceWorker.register(SW_URL, { scope: '/' });
  await navigator.serviceWorker.ready;
  const existing = await reg.pushManager.getSubscription();
  const sub =
    existing ??
    (await reg.pushManager.subscribe({ userVisibleOnly: true, applicationServerKey: urlBase64ToUint8Array(vapidKey()) }));
  const json = sub.toJSON() as { endpoint?: string; keys?: Record<string, string> };
  if (!json.endpoint || !json.keys?.p256dh || !json.keys?.auth) throw new Error('This browser returned an invalid subscription.');
  await saveDevice('web', json.endpoint, { p256dh: json.keys.p256dh, auth: json.keys.auth });
}

async function enableNative(): Promise<void> {
  const { PushNotifications } = await import('@capacitor/push-notifications');
  let perm = await PushNotifications.checkPermissions();
  if (perm.receive === 'prompt' || perm.receive === 'prompt-with-rationale') perm = await PushNotifications.requestPermissions();
  if (perm.receive !== 'granted') throw new Error('Notifications are turned off for TeemChat in your phone settings.');

  const token = await new Promise<string>((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error('The phone did not answer. Please try again.')), 15_000);
    PushNotifications.addListener('registration', (t) => {
      clearTimeout(timer);
      resolve(t.value);
    }).catch(reject);
    PushNotifications.addListener('registrationError', () => {
      clearTimeout(timer);
      reject(new Error('Could not register for notifications.'));
    }).catch(reject);
    PushNotifications.register().catch(reject);
  });
  await saveDevice(isIosApp() ? 'ios' : 'android', token, null);
}

export async function enablePush(): Promise<{ ok: boolean; error?: string }> {
  const support = pushSupport();
  if (support === 'none') return { ok: false, error: 'Push notifications are not available on this device.' };
  try {
    if (support === 'web') await enableWeb();
    else await enableNative();
    return { ok: true };
  } catch (e) {
    return { ok: false, error: e instanceof Error ? e.message : 'Could not turn on notifications.' };
  }
}

export async function disablePush(): Promise<void> {
  const token = storedToken();
  if (token) await supabase.from('push_subscriptions').delete().eq('token', token);
  storeToken(null);
  if (pushSupport() === 'web') {
    const reg = await navigator.serviceWorker.getRegistration(SW_URL);
    const sub = await reg?.pushManager.getSubscription();
    await sub?.unsubscribe().catch(() => {});
  } else if (pushSupport() === 'native') {
    const { PushNotifications } = await import('@capacitor/push-notifications');
    await PushNotifications.unregister().catch(() => {});
  }
}

export async function loadPushPreferences(userId: string): Promise<PushPreferences> {
  const { data } = await supabase
    .from('push_preferences')
    .select('dms, friends, games, events')
    .eq('user_id', userId)
    .maybeSingle();
  return data ? { ...DEFAULT_PUSH_PREFERENCES, ...(data as Partial<PushPreferences>) } : DEFAULT_PUSH_PREFERENCES;
}

export async function savePushPreferences(userId: string, prefs: PushPreferences): Promise<boolean> {
  const { error } = await supabase
    .from('push_preferences')
    .upsert({ user_id: userId, ...prefs, updated_at: new Date().toISOString() }, { onConflict: 'user_id' });
  return !error;
}

/**
 * Asks the server to notify the other person about something the signed-in
 * user just did. Fire and forget: a failed push never blocks the action.
 */
export function pushNotify(kind: PushKind, id: string): void {
  if (typeof window === 'undefined') return;
  void (async () => {
    try {
      const { data } = await supabase.auth.getSession();
      const token = data.session?.access_token;
      if (!token) return;
      await fetch('/api/push/notify', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${token}` },
        body: JSON.stringify({ kind, id }),
        keepalive: true,
      });
    } catch {
      // Offline or server down: the in-app notification still works.
    }
  })();
}

/**
 * Native only: opens the page a tapped notification points to. Returns a
 * cleanup function. Safe to call when native push is off (does nothing).
 */
export function listenForNotificationTaps(open: (url: string) => void): () => void {
  if (pushSupport() !== 'native') return () => {};
  let removed = false;
  let remove: (() => void) | null = null;
  import('@capacitor/push-notifications')
    .then(({ PushNotifications }) =>
      PushNotifications.addListener('pushNotificationActionPerformed', (action) => {
        const url = (action.notification.data as { url?: unknown } | undefined)?.url;
        if (typeof url === 'string' && url.startsWith('/') && !url.startsWith('//')) open(url);
      })
    )
    .then((handle) => {
      if (removed) handle.remove().catch(() => {});
      else remove = () => void handle.remove().catch(() => {});
    })
    .catch(() => {});
  return () => {
    removed = true;
    remove?.();
  };
}
