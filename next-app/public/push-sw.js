/* TeemChat push service worker. Only handles push notifications: no caching,
 * no fetch handler, so it never changes how the site loads. */

self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', (event) => event.waitUntil(self.clients.claim()));

function safeUrl(url) {
  return typeof url === 'string' && url.startsWith('/') && !url.startsWith('//') ? url : '/dashboard';
}

self.addEventListener('push', (event) => {
  let data = {};
  try {
    data = event.data ? event.data.json() : {};
  } catch {
    data = { title: 'TeemChat', body: event.data ? event.data.text() : '' };
  }
  const title = String(data.title || 'TeemChat').slice(0, 80);
  const options = {
    body: String(data.body || '').slice(0, 180),
    tag: String(data.tag || 'teemchat').slice(0, 64),
    renotify: true,
    icon: '/icon.png',
    badge: '/favicon-96x96.png',
    data: { url: safeUrl(data.url) },
  };

  event.waitUntil(
    self.clients.matchAll({ type: 'window', includeUncontrolled: true }).then((list) => {
      // The person is looking at TeemChat right now: the app already shows it.
      const watching = list.some((c) => c.visibilityState === 'visible' && c.focused);
      if (watching) return undefined;
      return self.registration.showNotification(title, options);
    })
  );
});

self.addEventListener('notificationclick', (event) => {
  event.notification.close();
  const target = new URL(safeUrl(event.notification.data && event.notification.data.url), self.location.origin).href;
  event.waitUntil(
    self.clients.matchAll({ type: 'window', includeUncontrolled: true }).then((list) => {
      for (const client of list) {
        if (new URL(client.url).origin === self.location.origin && 'focus' in client) {
          return client.navigate(target).then((c) => (c || client).focus()).catch(() => client.focus());
        }
      }
      return self.clients.openWindow(target);
    })
  );
});
