// Guarda a "casca" do app de TESTE para abrir sem internet.
// Usa só caches com o nome "bd-teste-…", para não mexer nos do app de sempre (mesmo endereço do GitHub).
// Ao publicar uma versão nova, troque o número abaixo (v2 -> v3).
const CACHE = 'bd-teste-v5';
const ARQUIVOS = ['./', './index.html', './manifest.webmanifest', './icon-192.png', './icon-512.png', './icon-maskable-512.png', './apple-touch-icon.png'];

self.addEventListener('install', e => {
  e.waitUntil(caches.open(CACHE).then(c => c.addAll(ARQUIVOS)).then(() => self.skipWaiting()));
});
self.addEventListener('activate', e => {
  e.waitUntil(caches.keys().then(ks => Promise.all(ks.filter(k => k.startsWith('bd-teste-') && k !== CACHE).map(k => caches.delete(k)))).then(() => self.clients.claim()));
});
self.addEventListener('fetch', e => {
  const req = e.request;
  if (req.method !== 'GET' || new URL(req.url).origin !== location.origin) return;   // o banco (Supabase) nunca passa pelo cache
  if (req.mode === 'navigate') {
    e.respondWith(fetch(req).then(r => { const c = r.clone(); caches.open(CACHE).then(x => x.put('./index.html', c)); return r; })
      .catch(() => caches.open(CACHE).then(x => x.match('./index.html'))));
    return;
  }
  e.respondWith(caches.open(CACHE).then(x => x.match(req)).then(r => r || fetch(req)));
});
