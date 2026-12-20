// ============================================================
//  CONTROLE FINANCEIRO — função "avisos" (Supabase Edge Function)
//  Manda para o celular (Web Push), mesmo com o app fechado, o resumo do dia:
//  tarefas com data (hoje e atrasadas) e contas pendentes (hoje, próximos dias e atrasadas).
//  Cole este arquivo inteiro no Supabase: Edge Functions → Deploy a new function → Via Editor,
//  com o nome  avisos  e desligue "Verify JWT" (o passo a passo está no LEIA-ME).
//  Não precisa de chave nenhuma: as chaves dos avisos são criadas sozinhas e ficam no banco.
// ============================================================

const NOME = 'avisos';
const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};

// ---------- ambiente ----------
const URL_BANCO = (Deno.env.get('SUPABASE_URL') || '').replace(/\/+$/, '');
function chaveServidor(): string {
  try {
    const j = JSON.parse(Deno.env.get('SUPABASE_SECRET_KEYS') || 'null');
    if (j && typeof j === 'object') { const v = j.default || Object.values(j)[0]; if (v) return String(v); }
  } catch (_) { /* segue */ }
  return Deno.env.get('SUPABASE_SECRET_KEY') || Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') || '';
}
const CHAVE = chaveServidor();

function cabecalhos(extra: Record<string, string> = {}): Record<string, string> {
  const h: Record<string, string> = { apikey: CHAVE, 'Content-Type': 'application/json', ...extra };
  if (CHAVE.startsWith('eyJ')) h.Authorization = 'Bearer ' + CHAVE;   // chave antiga (service_role)
  return h;
}
async function banco(metodo: string, caminho: string, corpo?: unknown, extra: Record<string, string> = {}) {
  const r = await fetch(URL_BANCO + '/rest/v1/' + caminho, {
    method: metodo, headers: cabecalhos(extra), body: corpo === undefined ? undefined : JSON.stringify(corpo),
  });
  const t = await r.text();
  if (!r.ok) throw new Error('banco ' + r.status + ': ' + t.slice(0, 300));
  return t ? JSON.parse(t) : null;
}

// ---------- base64url ----------
function b64u(b: ArrayBuffer | Uint8Array): string {
  const u = b instanceof Uint8Array ? b : new Uint8Array(b);
  let s = ''; for (const x of u) s += String.fromCharCode(x);
  return btoa(s).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}
function deB64u(s: string) {
  s = s.replace(/-/g, '+').replace(/_/g, '/'); while (s.length % 4) s += '=';
  const b = atob(s), u = new Uint8Array(new ArrayBuffer(b.length));
  for (let i = 0; i < b.length; i++) u[i] = b.charCodeAt(i);
  return u;
}
function juntar(...partes: Uint8Array[]) {
  const out = new Uint8Array(new ArrayBuffer(partes.reduce((n, p) => n + p.length, 0)));
  let i = 0; for (const p of partes) { out.set(p, i); i += p.length; }
  return out;
}
const TXT = new TextEncoder();

// ---------- chaves VAPID (criadas uma vez, guardadas no banco) ----------
type Config = { segredo: string; url: string | null; vapid_publica: string | null; vapid_privada: JsonWebKey | null };
async function lerConfig(): Promise<Config> {
  const l = await banco('GET', 'avisos_config?id=eq.1&select=segredo,url,vapid_publica,vapid_privada');
  if (!l || !l.length) throw new Error('Rode o arquivo avisos.sql no SQL Editor do Supabase.');
  return l[0];
}
async function garantirChaves(c: Config): Promise<Config> {
  const patch: Record<string, unknown> = {};
  const url = URL_BANCO + '/functions/v1/' + NOME;
  if (c.url !== url) patch.url = url;
  if (!c.vapid_publica || !c.vapid_privada) {
    const par = await crypto.subtle.generateKey({ name: 'ECDSA', namedCurve: 'P-256' }, true, ['sign', 'verify']) as CryptoKeyPair;
    patch.vapid_publica = b64u(await crypto.subtle.exportKey('raw', par.publicKey));
    patch.vapid_privada = await crypto.subtle.exportKey('jwk', par.privateKey);
  }
  if (!Object.keys(patch).length) return c;
  // só grava as chaves se ainda não existirem (duas chamadas ao mesmo tempo não brigam)
  if (patch.vapid_publica) {
    const r = await banco('PATCH', 'avisos_config?id=eq.1&vapid_publica=is.null', patch, { Prefer: 'return=representation' });
    if (!r.length) { delete patch.vapid_publica; delete patch.vapid_privada; if (patch.url) await banco('PATCH', 'avisos_config?id=eq.1', patch); }
  } else {
    await banco('PATCH', 'avisos_config?id=eq.1', patch);
  }
  return await lerConfig();
}

// ---------- Web Push (RFC 8291 aes128gcm + VAPID RFC 8292), só com WebCrypto ----------
async function hmac(chave: BufferSource, dados: BufferSource) {
  const k = await crypto.subtle.importKey('raw', chave, { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  return new Uint8Array(await crypto.subtle.sign('HMAC', k, dados));
}
async function cifrar(texto: string, p256dh: string, auth: string) {
  const uaPub = deB64u(p256dh), segredoAuth = deB64u(auth);
  const par = await crypto.subtle.generateKey({ name: 'ECDH', namedCurve: 'P-256' }, true, ['deriveBits']) as CryptoKeyPair;
  const asPub = new Uint8Array(await crypto.subtle.exportKey('raw', par.publicKey));
  const chaveUa = await crypto.subtle.importKey('raw', uaPub, { name: 'ECDH', namedCurve: 'P-256' }, false, []);
  const compartilhado = new Uint8Array(await crypto.subtle.deriveBits({ name: 'ECDH', public: chaveUa }, par.privateKey, 256));
  const prkKey = await hmac(segredoAuth, compartilhado);
  const ikm = (await hmac(prkKey, juntar(TXT.encode('WebPush: info\0'), uaPub, asPub, new Uint8Array([1])))).slice(0, 32);
  const salt = crypto.getRandomValues(new Uint8Array(new ArrayBuffer(16)));
  const prk = await hmac(salt, ikm);
  const cek = (await hmac(prk, juntar(TXT.encode('Content-Encoding: aes128gcm\0'), new Uint8Array([1])))).slice(0, 16);
  const nonce = (await hmac(prk, juntar(TXT.encode('Content-Encoding: nonce\0'), new Uint8Array([1])))).slice(0, 12);
  const k = await crypto.subtle.importKey('raw', cek, { name: 'AES-GCM' }, false, ['encrypt']);
  const claro = juntar(TXT.encode(texto), new Uint8Array([2]));             // 2 = último (e único) bloco
  const cifrado = new Uint8Array(await crypto.subtle.encrypt({ name: 'AES-GCM', iv: nonce }, k, claro));
  const cab = new Uint8Array(new ArrayBuffer(16 + 4 + 1 + asPub.length));
  cab.set(salt, 0); new DataView(cab.buffer).setUint32(16, 4096); cab[20] = asPub.length; cab.set(asPub, 21);
  return juntar(cab, cifrado);
}
async function jwtVapid(endpoint: string, c: Config): Promise<string> {
  const aud = new URL(endpoint).origin;
  const cab = b64u(TXT.encode(JSON.stringify({ typ: 'JWT', alg: 'ES256' })));
  const corpo = b64u(TXT.encode(JSON.stringify({ aud, exp: Math.floor(Date.now() / 1000) + 12 * 3600, sub: URL_BANCO.startsWith('https://') ? URL_BANCO : 'mailto:avisos@example.com' })));
  const k = await crypto.subtle.importKey('jwk', c.vapid_privada as JsonWebKey, { name: 'ECDSA', namedCurve: 'P-256' }, false, ['sign']);
  const ass = await crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, k, TXT.encode(cab + '.' + corpo));
  return cab + '.' + corpo + '.' + b64u(ass);
}
type Aparelho = { id: string; endpoint: string; p256dh: string; auth: string };
async function enviarPush(ap: Aparelho, msg: unknown, c: Config): Promise<{ ok: boolean; status: number; sumiu: boolean; texto: string }> {
  try {
    const corpo = await cifrar(JSON.stringify(msg), ap.p256dh, ap.auth);
    const r = await fetch(ap.endpoint, {
      method: 'POST',
      headers: {
        Authorization: 'vapid t=' + await jwtVapid(ap.endpoint, c) + ', k=' + c.vapid_publica,
        'Content-Encoding': 'aes128gcm', 'Content-Type': 'application/octet-stream', TTL: '86400', Urgency: 'high',
      },
      body: corpo,
    });
    const texto = (await r.text()).slice(0, 200);
    return { ok: r.ok, status: r.status, sumiu: r.status === 404 || r.status === 410, texto };
  } catch (e) {
    return { ok: false, status: 0, sumiu: false, texto: String(e && (e as Error).message || e) };
  }
}

// ---------- quem está chamando (o app, com o login da pessoa) ----------
async function usuario(req: Request): Promise<{ id: string } | null> {
  const at = (req.headers.get('authorization') || '').replace(/^Bearer\s+/i, '');
  if (!at) return null;
  const r = await fetch(URL_BANCO + '/auth/v1/user', { headers: { apikey: req.headers.get('apikey') || CHAVE, Authorization: 'Bearer ' + at } });
  if (!r.ok) return null;
  const j = await r.json();
  return j && j.id ? { id: j.id } : null;
}

function resposta(j: unknown, status = 200) {
  return new Response(JSON.stringify(j), { status, headers: { ...CORS, 'Content-Type': 'application/json' } });
}

// ---------- o trabalho ----------
type Resumo = { vazio: boolean; titulo: string; corpo: string; abrir: string };
function mensagem(r: Resumo, tag: string) {
  return { titulo: r.titulo, corpo: r.corpo, tag, url: './?abrir=' + encodeURIComponent(r.abrir || 'inicio') };
}
async function mandarPara(aps: Aparelho[], msg: unknown, c: Config) {
  const rs = await Promise.all(aps.map((ap) => enviarPush(ap, msg, c)));
  const usados = aps.filter((_, i) => rs[i].ok).map((a) => a.id);
  const sumiram = aps.filter((_, i) => rs[i].sumiu).map((a) => a.id);
  rs.forEach((r) => { if (!r.ok) console.log('falha', r.status, r.texto); });
  return { rs, usados, sumiram };
}
async function arrumarAparelhos(usados: string[], sumiram: string[]) {
  if (sumiram.length) await banco('DELETE', 'avisos_aparelhos?id=in.(' + sumiram.join(',') + ')');
  if (usados.length) await banco('PATCH', 'avisos_aparelhos?id=in.(' + usados.join(',') + ')', { usado_em: new Date().toISOString() });
}

// o relógio do banco: manda o resumo de quem está na hora
async function enviarResumos(c: Config) {
  const itens = await banco('POST', 'rpc/avisos_para_enviar', {}) as Array<{ user_id: string; atrasado: boolean; resumo: Resumo; aparelhos: Aparelho[] }>;
  let enviados = 0, falhas = 0, vazios = 0;
  const usados: string[] = [], sumiram: string[] = [];
  const hoje = new Date().toISOString().slice(0, 10);
  for (const it of itens) {
    if (it.atrasado) continue;                                    // mais de 3 horas atrasado (projeto pausado): só agenda o de amanhã
    if (!it.resumo || it.resumo.vazio) { vazios++; continue; }   // nada para hoje: não incomoda
    const r = await mandarPara(it.aparelhos, mensagem(it.resumo, 'resumo-' + hoje), c);
    enviados += r.usados.length; falhas += r.rs.length - r.usados.length;
    usados.push(...r.usados); sumiram.push(...r.sumiram);
  }
  if (itens.length) await banco('POST', 'rpc/avisos_marcar', { p_users: itens.map((i) => i.user_id) });
  await arrumarAparelhos(usados, sumiram);
  return { ok: true, pessoas: itens.length, enviados, falhas, vazios, removidos: sumiram.length };
}

// o app: "Mandar um teste" e "Mandar o resumo de hoje agora"
async function mandarAgora(uid: string, c: Config, qual: string) {
  const aps = await banco('GET', 'avisos_aparelhos?user_id=eq.' + uid + '&select=id,endpoint,p256dh,auth') as Aparelho[];
  if (!aps.length) return { ok: false, msg: 'Nenhum aparelho com avisos ligados nesta conta.' };
  let msg: unknown;
  if (qual === 'resumo') {
    const r = await banco('POST', 'rpc/avisos_resumo', { p_user: uid, p_tudo: false }) as Resumo;
    msg = mensagem(r, 'resumo-agora');
  } else {
    const hora = new Intl.DateTimeFormat('pt-BR', { timeZone: 'America/Sao_Paulo', hour: '2-digit', minute: '2-digit' }).format(new Date());
    msg = { titulo: '🔔 Teste dos avisos', corpo: 'Se você está lendo isto, os avisos funcionam! (' + hora + ')', tag: 'avisos-teste', url: './?abrir=inicio' };
  }
  const r = await mandarPara(aps, msg, c);
  await arrumarAparelhos(r.usados, r.sumiram);
  return { ok: r.usados.length > 0, aparelhos: aps.length, enviados: r.usados.length, removidos: r.sumiram.length,
           erros: r.rs.filter((x) => !x.ok).map((x) => x.status + ' ' + x.texto) };
}

async function atender(req: Request): Promise<Response> {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  if (req.method !== 'POST') return resposta({ ok: true, nome: NOME });
  try {
    if (!URL_BANCO || !CHAVE) return resposta({ ok: false, msg: 'A função não encontrou as chaves do projeto (SUPABASE_URL / chave secreta).' }, 500);
    let corpo: { acao?: string } = {};
    try { corpo = await req.json(); } catch (_) { /* vazio */ }
    const acao = corpo.acao || 'enviar';
    let c = await lerConfig();

    if (acao === 'enviar') {                                        // o relógio do banco (pg_cron) chamando
      if (!c.segredo || req.headers.get('x-segredo') !== c.segredo) return resposta({ ok: false, msg: 'não autorizado' }, 401);
      if (!c.vapid_publica) c = await garantirChaves(c);
      return resposta(await enviarResumos(c));
    }
    const u = await usuario(req);                                   // o app chamando, com o login da pessoa
    if (!u) return resposta({ ok: false, msg: 'Entre de novo no app.' }, 401);
    c = await garantirChaves(c);
    if (acao === 'preparar') return resposta({ ok: true, chave: c.vapid_publica });
    if (acao === 'testar' || acao === 'resumo') return resposta(await mandarAgora(u.id, c, acao));
    return resposta({ ok: false, msg: 'ação desconhecida' }, 400);
  } catch (e) {
    console.error(e);
    return resposta({ ok: false, msg: String((e as Error).message || e) }, 500);
  }
}

Deno.serve(atender);
