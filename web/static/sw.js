// Keeps the phone version working offline. Everything is stored on install;
// afterwards the stored copy is used at once, and a fresh one is fetched in the
// background for next time. web/test_server.py checks this list against the files.
const CACHE = 'quiz-v1';
const FILES = [
  './', 'index.html', 'app.js', 'text.js', 'local.js', 'style.css', 'manifest.webmanifest',
  'icon-180.png', 'icon-192.png', 'icon-512.png',
  'vendor/katex/katex.min.css', 'vendor/katex/katex.min.js', 'vendor/katex/contrib/mhchem.min.js',
  ...['AMS-Regular', 'Caligraphic-Bold', 'Caligraphic-Regular', 'Fraktur-Bold', 'Fraktur-Regular',
    'Main-Bold', 'Main-BoldItalic', 'Main-Italic', 'Main-Regular', 'Math-BoldItalic', 'Math-Italic',
    'SansSerif-Bold', 'SansSerif-Italic', 'SansSerif-Regular', 'Script-Regular', 'Size1-Regular',
    'Size2-Regular', 'Size3-Regular', 'Size4-Regular', 'Typewriter-Regular']
    .map(f => `vendor/katex/fonts/KaTeX_${f}.woff2`),
  'vendor/sqljs/sql-wasm.js', 'vendor/sqljs/sql-wasm.wasm',
];

self.addEventListener('install', e => {
  e.waitUntil(caches.open(CACHE)
    .then(c => c.addAll(FILES.map(f => new Request(f, { cache: 'no-cache' }))))
    .then(() => self.skipWaiting()));
});

self.addEventListener('activate', e => {
  e.waitUntil(caches.keys()
    .then(keys => Promise.all(keys.filter(k => k !== CACHE).map(k => caches.delete(k))))
    .then(() => self.clients.claim()));
});

self.addEventListener('fetch', e => {
  const url = new URL(e.request.url);
  if (e.request.method !== 'GET' || url.origin !== location.origin) return;
  e.respondWith(caches.open(CACHE).then(async cache => {
    const stored = await cache.match(e.request, { ignoreSearch: true });
    // no-cache: ask the server, so an update isn't hidden by the browser's own cache
    const fresh = fetch(e.request, { cache: 'no-cache' }).then(res => {
      if (res.ok) cache.put(e.request, res.clone());
      return res;
    });
    if (stored) {
      e.waitUntil(fresh.catch(() => {}));
      return stored;
    }
    return fresh;
  }));
});
