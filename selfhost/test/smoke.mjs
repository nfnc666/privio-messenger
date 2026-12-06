// Ein Rundgang durch einen laufenden PRIVIO-Server, so wie eine App ihn macht:
// zwei Konten anlegen, anmelden, eine (versiegelte) Nachricht schicken, sie über
// den WebSocket ankommen sehen, abholen und bestätigen.
//
//   node selfhost/test/smoke.mjs https://deine-adresse        (über den Tunnel)
//   docker run --rm --network privio_edge -v "$PWD/selfhost/test:/t" node:22-slim \
//     node /t/smoke.mjs http://server:8080                      (im Docker-Netz)
//
// Legt zwei Testkonten mit zufälligen Namen an und löscht sie am Ende wieder.
// Der Inhalt der Nachricht sind Zufallsbytes: der Server sieht ohnehin nur
// Ciphertext, und ein Klartext hätte in einem Test für einen E2EE-Server
// nichts zu suchen.
import { randomBytes } from 'node:crypto';

const base = (process.argv[2] ?? '').replace(/\/+$/, '');
if (!/^https?:\/\//.test(base)) {
  console.error('Aufruf: node smoke.mjs <Serveradresse>');
  process.exit(2);
}

const b64 = (n) => randomBytes(n).toString('base64');
let step = 0;
const ok = (what) => console.log(`  ✓ ${++step}. ${what}`);
const fail = (what) => {
  console.error(`  ✗ ${what}`);
  process.exit(1);
};

async function api(method, path, { token, body } = {}) {
  const response = await fetch(`${base}${path}`, {
    method,
    headers: {
      ...(body ? { 'content-type': 'application/json' } : {}),
      ...(token ? { authorization: `Bearer ${token}` } : {}),
    },
    body: body ? JSON.stringify(body) : undefined,
  });
  const text = await response.text();
  let json = null;
  try {
    json = JSON.parse(text);
  } catch {}
  return { status: response.status, json };
}

let seq = 0;
function device() {
  seq += 1;
  return {
    name: `smoke ${seq}`,
    platform: 'ios',
    registrationId: 100 + seq,
    identityKey: b64(33),
    signedPreKey: { keyId: seq, publicKey: b64(33), signature: b64(64) },
    oneTimePreKeys: [{ keyId: seq * 10, publicKey: b64(33) }],
  };
}

const password = `smoke-${b64(12)}`;
const tag = randomBytes(4).toString('hex');

async function register(name) {
  const r = await api('POST', '/v1/accounts', { body: { username: name, password, device: device() } });
  if (r.status !== 201) fail(`Registrierung von ${name}: HTTP ${r.status} ${JSON.stringify(r.json)}`);
  return r.json;
}

const health = await api('GET', '/health');
if (health.status !== 200 || health.json?.database !== 'ok') fail(`/health: ${health.status}`);
ok('Server und Datenbank antworten (/health)');

const alice = await register(`smoke_a_${tag}`);
const bob = await register(`smoke_b_${tag}`);
ok('Registrierung von zwei Konten');

const login = await api('POST', '/v1/sessions', {
  body: { username: `smoke_b_${tag}`, password, device: device() },
});
if (login.status !== 200 && login.status !== 201) fail(`Anmeldung: HTTP ${login.status}`);
const bobPhone = login.json;
ok('Anmeldung mit Passwort (zweites Gerät)');

const wrong = await api('POST', '/v1/sessions', {
  body: { username: `smoke_b_${tag}`, password: 'falsch', device: device() },
});
if (wrong.status !== 401) fail(`Falsches Passwort wurde nicht abgelehnt: HTTP ${wrong.status}`);
ok('Falsches Passwort wird abgelehnt');

// Bobs Geräte, so wie Alices App sie abfragt.
const keys = await api('GET', `/v1/keys/smoke_b_${tag}`, { token: alice.token });
const bobDevices = keys.json?.devices?.map((d) => ({ deviceId: d.deviceId, registrationId: d.registrationId }));
if (!bobDevices?.length) fail(`Schlüssel von Bob nicht abrufbar: HTTP ${keys.status} ${JSON.stringify(keys.json)}`);
ok(`Schlüsselabruf (${bobDevices.length} Geräte)`);

// WebSocket von Bobs Telefon öffnen, bevor die Nachricht kommt.
const wsUrl = `${base.replace(/^http/, 'ws')}/v1/ws`;
const socket = new WebSocket(wsUrl, [`privio-auth.${bobPhone.token}`]);
const woke = new Promise((resolve, reject) => {
  const timer = setTimeout(() => reject(new Error('kein Weckruf über den WebSocket')), 15000);
  socket.addEventListener('message', () => {
    clearTimeout(timer);
    resolve();
  });
  socket.addEventListener('error', () => reject(new Error('WebSocket-Fehler')));
});
await new Promise((resolve, reject) => {
  socket.addEventListener('open', resolve, { once: true });
  socket.addEventListener('error', () => reject(new Error(`WebSocket ließ sich nicht öffnen: ${wsUrl}`)), { once: true });
});
ok('WebSocket verbunden');

const content = b64(200);
const sent = await api('POST', '/v1/messages', {
  token: alice.token,
  body: {
    username: `smoke_b_${tag}`,
    messages: bobDevices.map((d) => ({ ...d, type: 'ciphertext', content })),
  },
});
if (sent.status >= 300) fail(`Senden: HTTP ${sent.status} ${JSON.stringify(sent.json)}`);
ok('Nachricht gesendet (nur Ciphertext)');

await woke.catch((e) => fail(e.message));
ok('Empfänger wurde über den WebSocket geweckt');
socket.close();

const inbox = await api('GET', '/v1/messages', { token: bobPhone.token });
const envelope = inbox.json?.envelopes?.find((e) => e.content === content);
if (!envelope) fail(`Nachricht nicht abholbar: ${inbox.status}`);
ok('Nachricht abgeholt, unverändert');

const ack = await api('DELETE', `/v1/messages?upTo=${envelope.id}`, { token: bobPhone.token });
if (ack.status >= 300) fail(`Bestätigen: HTTP ${ack.status}`);
const again = await api('GET', '/v1/messages', { token: bobPhone.token });
if (again.json?.envelopes?.some((e) => e.id === envelope.id)) fail('Nachricht liegt nach dem Bestätigen noch auf dem Server');
ok('Nach dem Bestätigen ist sie vom Server gelöscht');

if (process.env.SMOKE_KEEP !== '1') {
  for (const user of [alice, bob]) {
    const gone = await api('DELETE', '/v1/accounts/me', { token: user.token, body: { currentPassword: password } });
    if (gone.status >= 300) fail(`Konto löschen: HTTP ${gone.status}`);
  }
  ok('Testkonten wieder gelöscht');
}
console.log(`\nAlle ${step} Schritte erfolgreich gegen ${base}`);
