// منصة أولى ثانوي — service worker
const CACHE = 'first-secondary-platform-v13';
const SHELL = ['./', 'index.html', 'manifest.json', 'icon-192.png', 'icon-512.png'];

self.addEventListener('install', (event) => {
  // Do NOT skipWaiting here: the page shows «المنصة بتتحدث» first,
  // then asks us to activate via a SKIP_WAITING message.
  event.waitUntil(
    caches.open(CACHE).then((cache) => cache.addAll(SHELL))
  );
});

self.addEventListener('message', (event) => {
  if (event.data && event.data.type === 'SKIP_WAITING') self.skipWaiting();
});

self.addEventListener('activate', (event) => {
  event.waitUntil(
    caches.keys()
      .then((keys) => Promise.all(keys.filter((k) => k !== CACHE).map((k) => caches.delete(k))))
      .then(() => self.clients.claim())
  );
});

self.addEventListener('fetch', (event) => {
  const url = new URL(event.request.url);
  // Network-only for Supabase, YouTube and any cross-origin request
  if (url.origin !== self.location.origin || event.request.method !== 'GET') return;
  // Cache-first for the same-origin app shell, with network refresh in background
  event.respondWith(
    caches.match(event.request).then((cached) => {
      const network = fetch(event.request).then((res) => {
        if (res && res.ok) {
          const copy = res.clone();
          caches.open(CACHE).then((cache) => cache.put(event.request, copy));
        }
        return res;
      }).catch(() => cached);
      return cached || network;
    })
  );
});

self.addEventListener('notificationclick', (event) => {
  event.notification.close();
  event.waitUntil(
    clients.matchAll({type:'window',includeUncontrolled:true}).then((list)=>{
      for(const c of list){if('focus' in c)return c.focus()}
      if(clients.openWindow)return clients.openWindow('./');
    })
  );
});
