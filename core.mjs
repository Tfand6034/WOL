// WOL servisinin çekirdeği: hesap kodu + cihaz kaydı + PIN doğrulama + UDP gönderimi.
// Depolama dışarıdan verilir (Netlify Blobs), böylece test edilebilir.

import crypto from 'node:crypto';
import dgram from 'node:dgram';
import dns from 'node:dns/promises';
import net from 'node:net';

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
  'Access-Control-Allow-Headers': 'Content-Type',
};

const MAX_DEVICES = 10;          // hesap başına cihaz sınırı
const MAX_FAILS = 5;             // üst üste yanlış PIN sayısı
const LOCK_MS = 15 * 60 * 1000;  // kilit süresi
const WAKE_GAP_MS = 5000;        // aynı cihaza iki uyandırma arası en az süre
const CODE_ALPHABET = 'abcdefghjkmnpqrstuvwxyz23456789';

class HttpError extends Error {
  constructor(status, message) { super(message); this.status = status; }
}

const json = (status, obj) =>
  new Response(JSON.stringify(obj), {
    status,
    headers: { 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store', ...CORS },
  });

const sha256hex = (s) => crypto.createHash('sha256').update(String(s)).digest('hex');
const nkey = (s) => String(s || '').trim().toLowerCase();

// ---------- PIN ----------
const hashPin = (pin, saltHex) =>
  crypto.scryptSync(String(pin), Buffer.from(saltHex, 'hex'), 32).toString('hex');

function checkPin(pin, dev) {
  const a = Buffer.from(hashPin(pin, dev.salt), 'hex');
  const b = Buffer.from(dev.pinHash, 'hex');
  return a.length === b.length && crypto.timingSafeEqual(a, b);
}

// ---------- Doğrulama ----------
function normMac(m) {
  const hex = String(m || '').replace(/[^0-9a-fA-F]/g, '').toUpperCase();
  return hex.length === 12 ? hex : null;
}

function isPrivateV4(ip) {
  const [a, b] = ip.split('.').map(Number);
  return (
    a === 0 || a === 10 || a === 127 || a >= 224 ||
    (a === 100 && b >= 64 && b <= 127) ||
    (a === 169 && b === 254) ||
    (a === 172 && b >= 16 && b <= 31) ||
    (a === 192 && b === 168) ||
    (a === 198 && (b === 18 || b === 19))
  );
}

const PUBLIC_ONLY = 'Ev adresi internetten erişilebilir (public IP veya DDNS) olmalı';

function parseDevice(input, existing, allowPrivate) {
  input = input || {};
  const name = String(input.name || '').trim();
  if (!name || name.length > 60) throw new HttpError(400, 'Ad 1-60 karakter olmalı');

  const mac = normMac(input.mac);
  if (!mac) throw new HttpError(400, 'Geçersiz MAC adresi');

  const host = String(input.host || '').trim();
  if (!/^[A-Za-z0-9._-]{1,253}$/.test(host)) throw new HttpError(400, 'Geçersiz ev adresi (DDNS veya IP)');
  if (!allowPrivate && net.isIPv4(host) && isPrivateV4(host)) throw new HttpError(400, PUBLIC_ONLY);

  const port = parseInt(input.port || 9, 10);
  if (!(port >= 1 && port <= 65535)) throw new HttpError(400, 'Geçersiz port');

  const pin = String(input.pin || '');
  let salt, pinHash;
  if (pin) {
    if (pin.length < 4 || pin.length > 64) throw new HttpError(400, 'PIN 4-64 karakter olmalı');
    salt = crypto.randomBytes(16).toString('hex');
    pinHash = hashPin(pin, salt);
  } else if (existing) {
    salt = existing.salt;
    pinHash = existing.pinHash;
  } else {
    throw new HttpError(400, 'PIN gerekli');
  }
  return { name, mac, host, port, salt, pinHash };
}

const publicDevice = (d) => ({ name: d.name, mac: d.mac.match(/../g).join(':'), host: d.host, port: d.port });

// ---------- UDP ----------
async function resolveV4(host, allowPrivate) {
  let address;
  try { address = (await dns.lookup(host, { family: 4 })).address; }
  catch { throw new HttpError(502, 'Ev adresi çözümlenemedi: ' + host); }
  if (!allowPrivate && isPrivateV4(address)) throw new HttpError(400, PUBLIC_ONLY);
  return address;
}

function sendPacket(mac, host, port) {
  const macBytes = Buffer.from(mac, 'hex');
  const packet = Buffer.concat([Buffer.alloc(6, 0xff), ...Array(16).fill(macBytes)]);
  return new Promise((resolve, reject) => {
    const sock = dgram.createSocket('udp4');
    sock.on('error', (e) => { try { sock.close(); } catch {} reject(e); });
    let n = 0;
    const once = () => {
      sock.send(packet, port, host, (err) => {
        if (err) { try { sock.close(); } catch {} return reject(err); }
        if (++n < 3) setTimeout(once, 150);
        else { sock.close(); resolve(); }
      });
    };
    once();
  });
}

// ---------- Hesap ----------
const accKey = (code) => 'acct:' + sha256hex(code);

async function loadAccount(accounts, code) {
  if (!/^[A-Za-z0-9]{20,64}$/.test(String(code || ''))) return null;
  const acct = await accounts.get(accKey(code), { type: 'json' });
  if (!acct) return null;
  if (!Array.isArray(acct.devices)) acct.devices = [];
  return acct;
}

function newCode() {
  let s = '';
  for (let i = 0; i < 24; i++) s += CODE_ALPHABET[crypto.randomInt(CODE_ALPHABET.length)];
  return s;
}

// ---------- İstek işleyici ----------
// getStore(ad) -> Netlify Blobs store (get(key,{type:'json'}), setJSON, delete)
export async function handle(req, getStore, opts = {}) {
  const now = opts.now || Date.now;
  const sleep = opts.sleep || ((ms) => new Promise((r) => setTimeout(r, ms)));
  const allowPrivate = !!opts.allowPrivate; // yalnızca testlerde

  if (req.method === 'OPTIONS') return new Response(null, { status: 204, headers: CORS });
  if (req.method !== 'POST') return json(405, { error: 'Sadece POST' });

  let body;
  try { body = await req.json(); } catch { return json(400, { error: 'Geçersiz istek' }); }

  const accounts = getStore('wol-accounts');
  const rate = getStore('wol-rate');

  try {
    if (body.action === 'register') {
      const code = newCode();
      await accounts.setJSON(accKey(code), { created: now(), devices: [] });
      return json(200, { code });
    }

    const acct = await loadAccount(accounts, body.code);
    if (!acct) throw new HttpError(404, 'Hesap bulunamadı (kod yanlış)');

    switch (body.action) {
      case 'list':
        return json(200, { devices: acct.devices.map(publicDevice) });

      case 'save': {
        const lookup = nkey((body.device && body.oldName) || (body.device && body.device.name));
        const idx = acct.devices.findIndex((d) => nkey(d.name) === lookup);
        const dev = parseDevice(body.device, idx >= 0 ? acct.devices[idx] : null, allowPrivate);

        const clash = acct.devices.findIndex((d, i) => i !== idx && nkey(d.name) === nkey(dev.name));
        if (clash >= 0) throw new HttpError(400, 'Bu adda başka bir cihaz var');

        if (idx >= 0) acct.devices[idx] = dev;
        else {
          if (acct.devices.length >= MAX_DEVICES) throw new HttpError(400, `En fazla ${MAX_DEVICES} cihaz eklenebilir`);
          acct.devices.push(dev);
        }
        await accounts.setJSON(accKey(body.code), acct);
        return json(200, { devices: acct.devices.map(publicDevice) });
      }

      case 'delete': {
        const before = acct.devices.length;
        acct.devices = acct.devices.filter((d) => nkey(d.name) !== nkey(body.name));
        if (acct.devices.length === before) throw new HttpError(404, 'Cihaz bulunamadı');
        await accounts.setJSON(accKey(body.code), acct);
        try { await rate.delete(`r:${sha256hex(body.code)}:${nkey(body.name)}`); } catch {}
        return json(200, { devices: acct.devices.map(publicDevice) });
      }

      case 'wake': {
        const dev = acct.devices.find((d) => nkey(d.name) === nkey(body.name));
        if (!dev) throw new HttpError(404, 'Cihaz bulunamadı');

        const rk = `r:${sha256hex(body.code)}:${nkey(dev.name)}`;
        const st = (await rate.get(rk, { type: 'json' })) || {};
        const t = now();

        if (st.lockedUntil && t < st.lockedUntil) {
          const mins = Math.ceil((st.lockedUntil - t) / 60000);
          throw new HttpError(429, `Çok fazla yanlış deneme. ${mins} dk sonra tekrar dene`);
        }

        if (!checkPin(body.pin, dev)) {
          st.fails = (st.fails || 0) + 1;
          if (st.fails >= MAX_FAILS) { st.lockedUntil = t + LOCK_MS; st.fails = 0; }
          await rate.setJSON(rk, st);
          await sleep(500);
          throw new HttpError(401, 'PIN yanlış');
        }

        if (st.lastWake && t - st.lastWake < WAKE_GAP_MS) {
          throw new HttpError(429, 'Biraz bekle, az önce gönderildi');
        }

        const ip = await resolveV4(dev.host, allowPrivate);
        try { await sendPacket(dev.mac, ip, dev.port); }
        catch (e) { throw new HttpError(502, 'Paket gönderilemedi: ' + e.message); }

        st.fails = 0; st.lockedUntil = 0; st.lastWake = t;
        await rate.setJSON(rk, st);
        return json(200, { ok: true });
      }

      default:
        throw new HttpError(400, 'Bilinmeyen işlem');
    }
  } catch (e) {
    if (e instanceof HttpError) return json(e.status, { error: e.message });
    console.error(e);
    return json(500, { error: 'Sunucu hatası' });
  }
}
