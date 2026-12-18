'use client';

import { useEffect } from 'react';
import { useRouter } from 'next/navigation';
import { listenForNotificationTaps } from '@/lib/push/client';

/** In the native app, opens the page a tapped push notification points to. */
export function NativePushTaps() {
  const router = useRouter();
  useEffect(() => listenForNotificationTaps((url) => router.push(url)), [router]);
  return null;
}
