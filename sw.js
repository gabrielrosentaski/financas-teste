// Guarda a "casca" do app de TESTE para abrir sem internet.
// Usa só caches com o nome "bd-teste-…", para não mexer nos do app de sempre (mesmo endereço do GitHub).
// Ao publicar uma versão nova, troque o número abaixo (v2 -> v3).
// Também mostra os avisos no celular (Web Push): resumo do dia com contas e tarefas, mesmo com o app fechado.
const CACHE = 'bd-teste-v13';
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

// ---------- avisos no celular ----------
self.addEventListener('push', e => {
  let d = {};
  try { d = e.data ? e.data.json() : {}; } catch (er) { d = { corpo: e.data ? e.data.text() : '' }; }
  e.waitUntil(self.registration.showNotification(d.titulo || 'AdFinance', {
    body: d.corpo || '', tag: d.tag || undefined, icon: 'icon-192.png', badge: 'icon-192.png',
    data: { url: new URL(d.url || './', self.registration.scope).href }
  }));
});
self.addEventListener('notificationclick', e => {
  e.notification.close();
  const url = (e.notification.data && e.notification.data.url) || self.registration.scope;
  const abrir = (/[?&]abrir=([a-z]+)/.exec(url) || [])[1] || 'inicio';
  e.waitUntil(self.clients.matchAll({ type: 'window', includeUncontrolled: true }).then(cs => {
    for (const c of cs) { if ('focus' in c) { c.postMessage({ abrir }); return c.focus(); } }
    return self.clients.openWindow(url);
  }));
});
