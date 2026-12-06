'use strict';

/*
 * The dashboard's own script. It talks only to the server it was loaded from,
 * and writes everything it shows as text — nothing that comes back from the
 * server is ever treated as HTML.
 */

const $ = (id) => document.getElementById(id);
const HEADERS = { 'content-type': 'application/json', 'x-privio-manager': '1' };

async function get(path) {
  const response = await fetch(path, { cache: 'no-store' });
  const body = await response.json();
  if (!response.ok) throw new Error(body.error || 'Fehler');
  return body;
}

async function post(path, body = {}) {
  const response = await fetch(path, { method: 'POST', headers: HEADERS, body: JSON.stringify(body) });
  const answer = await response.json();
  if (!response.ok) throw new Error(answer.error || 'Fehler');
  return answer;
}

function bytes(value) {
  if (value === null || value === undefined) return '–';
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  let size = value;
  let unit = 0;
  while (size >= 1024 && unit < units.length - 1) {
    size /= 1024;
    unit += 1;
  }
  return `${size.toLocaleString('de-CH', { maximumFractionDigits: size < 10 && unit > 0 ? 1 : 0 })} ${units[unit]}`;
}

function since(iso) {
  if (!iso) return '–';
  let seconds = Math.max(0, Math.floor((Date.now() - new Date(iso).getTime()) / 1000));
  const days = Math.floor(seconds / 86400);
  seconds -= days * 86400;
  const hours = Math.floor(seconds / 3600);
  const minutes = Math.floor((seconds - hours * 3600) / 60);
  if (days > 0) return `${days} T ${hours} Std`;
  if (hours > 0) return `${hours} Std ${minutes} Min`;
  return `${minutes} Min`;
}

const when = (iso) =>
  iso ? new Date(iso).toLocaleString('de-CH', { dateStyle: 'medium', timeStyle: 'short' }) : '–';
const number = (value) => (value === null || value === undefined ? '–' : value.toLocaleString('de-CH'));
const short = (commit) => (commit && /^[0-9a-f]{40}$/.test(commit) ? commit.slice(0, 10) : 'lokal gebaut');

function fact(id, text, tone) {
  const node = $(id);
  node.textContent = text;
  node.className = tone || '';
}

const KINDS = { auto: 'Automatisch', manual: 'Von Hand', 'pre-restore': 'Vor Wiederherstellung', 'pre-update': 'Vor Update' };
const NAMES = { 'privio-server': 'Server', 'privio-db': 'Datenbank', 'privio-tunnel': 'Tunnel', 'privio-manager': 'Dashboard' };

let latestCommit = null;
let watching = null;

function confirmDialog({ title, text, type, action }) {
  return new Promise((resolve) => {
    const dialog = $('confirm');
    const input = $('c-input');
    $('c-title').textContent = title;
    $('c-text').textContent = text;
    $('c-ok').textContent = action;
    input.hidden = !type;
    input.value = '';
    input.placeholder = type || '';
    dialog.returnValue = '';
    dialog.showModal();
    dialog.addEventListener(
      'close',
      () => resolve(dialog.returnValue === 'ok' && (!type || input.value.trim() === type) ? input.value.trim() || true : false),
      { once: true },
    );
  });
}

function showJob(job) {
  const card = $('job');
  if (!job) {
    card.hidden = true;
    return;
  }
  const titles = {
    start: 'Server wird gestartet', stop: 'Server wird angehalten', restart: 'Server wird neu gestartet',
    backup: 'Backup', verify: 'Backup wird geprüft', restore: 'Wiederherstellung', update: 'Update', watchdog: 'Automatischer Neustart',
  };
  card.hidden = false;
  const done = job.state !== 'running';
  $('job-title').textContent = `${titles[job.kind] || job.kind}${done ? (job.state === 'succeeded' ? ' – fertig' : ' – fehlgeschlagen') : ' …'}`;
  $('job-spinner').hidden = done;
  const list = $('job-log');
  list.replaceChildren(
    ...job.log.map((entry) => {
      const item = document.createElement('li');
      const time = document.createElement('time');
      time.textContent = new Date(entry.at).toLocaleTimeString('de-CH');
      const line = document.createElement('span');
      line.textContent = entry.line;
      if (entry.line.startsWith('Fehlgeschlagen')) line.className = 'error';
      item.append(time, line);
      return item;
    }),
  );
  list.scrollTop = list.scrollHeight;
}

async function watch(job) {
  watching = job.id;
  showJob(job);
  for (;;) {
    await new Promise((resolve) => setTimeout(resolve, 1000));
    let current;
    try {
      current = await get(`/api/jobs/${job.id}`);
    } catch {
      continue; // the dashboard itself may be restarting; keep asking
    }
    showJob(current);
    if (current.state !== 'running') break;
  }
  watching = null;
  refresh();
  refreshBackups();
}

async function act(path, body) {
  try {
    const answer = await post(path, body);
    if (answer.job) watch(answer.job);
    return answer;
  } catch (error) {
    showJob({ kind: 'Hinweis', state: 'failed', log: [{ at: new Date().toISOString(), line: `Fehlgeschlagen: ${error.message}` }] });
    return null;
  }
}

function render(status) {
  const server = status.server;
  const running = server && server.running;
  const busy = status.job && status.job.state === 'running';
  const pill = $('pill');
  let text = 'Angehalten';
  let tone = 'pill-off';
  if (!server) [text, tone] = ['Nicht eingerichtet', 'pill-bad'];
  else if (busy) [text, tone] = ['Vorgang läuft …', 'pill-wait'];
  else if (running && server.health === 'healthy') [text, tone] = ['Läuft', 'pill-on'];
  else if (running && server.health === 'starting') [text, tone] = ['Startet …', 'pill-wait'];
  else if (running) [text, tone] = ['Störung', 'pill-bad'];
  pill.className = `pill ${tone}`;
  $('pill-text').textContent = text;
  $('start').hidden = !server || running;
  $('stop').hidden = !running;
  $('restart').hidden = !running;
  for (const id of ['start', 'stop', 'restart', 'b-create', 'u-install']) $(id).disabled = busy || (id === 'u-install' && !latestCommit);

  const tunnel = status.tunnel;
  const url = tunnel.url;
  $('url').textContent = url || (tunnel.mode === 'none' ? 'Kein Tunnel eingerichtet' : 'Noch keine Adresse');
  $('copy').disabled = !url;
  const note = $('url-note');
  note.className = 'note';
  if (tunnel.mode === 'quick') {
    note.className = 'note warn';
    note.textContent = 'Temporäre Adresse: Sie ändert sich bei jedem Start des Tunnels. Für eine App, die du verteilst, brauchst du einen benannten Tunnel mit eigener Domain.';
  } else if (tunnel.mode === 'named') {
    note.textContent = 'Diese Adresse trägst du beim iOS-Build als „api_url“ ein.';
  } else {
    note.textContent = 'Ohne Tunnel ist der Server nur von diesem Computer aus erreichbar. INSTALL-PRIVIO.bat richtet einen ein.';
  }
  if (tunnel.mode === 'none') fact('tunnel', 'Nicht eingerichtet');
  else if (!tunnel.running) fact('tunnel', 'Angehalten', 'warnc');
  else fact('tunnel', tunnel.connected ? 'Verbunden' : 'Verbindet …', tunnel.connected ? 'good' : 'warnc');
  const check = status.publicCheck;
  if (!check) fact('reach', '–');
  else fact('reach', check.ok ? `Ja (${check.milliseconds} ms)` : 'Nein', check.ok ? 'good' : 'bad');
  const db = status.database;
  if (!db) fact('database', 'Nicht eingerichtet', 'bad');
  else fact('database', db.running ? (db.health === 'healthy' ? 'Läuft' : 'Startet …') : 'Angehalten', db.running && db.health === 'healthy' ? 'good' : 'warnc');
  fact('uptime', running ? since(server.startedAt) : '–');

  const counts = status.counts;
  $('n-accounts').textContent = number(counts && counts.accounts);
  $('n-devices').textContent = number(counts && counts.devices);
  $('n-sessions').textContent = number(counts && counts.sessions);
  $('n-queued').textContent = number(counts && counts.queued);
  $('n-connections').textContent = number(status.connections);

  $('usage').replaceChildren(
    ...status.usage.map((row) => {
      const meter = document.createElement('div');
      meter.className = 'meter';
      const head = document.createElement('div');
      head.className = 'meter-head';
      const name = document.createElement('span');
      name.textContent = NAMES[row.name] || row.name;
      const value = document.createElement('span');
      value.textContent = `CPU ${row.cpuPercent.toFixed(1)} % · RAM ${row.memory.split('/')[0].trim()}`;
      head.append(name, value);
      const bar = document.createElement('div');
      bar.className = 'bar';
      const fill = document.createElement('span');
      fill.style.width = `${Math.min(100, Math.max(row.cpuPercent, row.memoryPercent))}%`;
      bar.append(fill);
      meter.append(head, bar);
      return meter;
    }),
  );

  fact('d-db', bytes(status.disk.databaseBytes));
  fact('d-media', bytes(status.disk.mediaBytes));
  fact('d-backups', bytes(status.disk.backupBytes));
  fact('d-free', bytes(status.disk.freeBytes));

  $('autostart').checked = status.settings.autostart;
  fact('u-current', server ? short(server.commit) : '–');

  const last = status.backups.last;
  const summary = $('b-summary');
  summary.className = 'note';
  if (last && !last.ok) {
    summary.className = 'note warn';
    summary.textContent = `Das letzte Backup (${when(last.at)}) ist fehlgeschlagen: ${last.error}`;
  } else {
    summary.textContent = `Täglich um ${status.backups.hour} Uhr. Automatische Backups werden nach ${status.backups.keepDays} Tagen gelöscht, die drei neuesten bleiben immer.`;
  }
  if (status.job && status.job.state === 'running' && watching !== status.job.id) watch(status.job);
}

async function refresh() {
  try {
    render(await get('/api/status'));
  } catch {
    $('pill').className = 'pill pill-bad';
    $('pill-text').textContent = 'Dashboard nicht erreichbar';
  }
}

async function refreshBackups() {
  let list = [];
  try {
    list = (await get('/api/backups')).backups;
  } catch {
    return;
  }
  const body = $('b-list');
  if (list.length === 0) {
    const row = document.createElement('tr');
    const cell = document.createElement('td');
    cell.colSpan = 4;
    cell.className = 'note';
    cell.textContent = 'Noch kein Backup vorhanden.';
    row.append(cell);
    body.replaceChildren(row);
    return;
  }
  body.replaceChildren(
    ...list.map((backup) => {
      const row = document.createElement('tr');
      const date = document.createElement('td');
      date.textContent = when(backup.createdAt);
      const kind = document.createElement('td');
      const tag = document.createElement('span');
      tag.className = 'tag';
      tag.textContent = KINDS[backup.kind] || backup.kind;
      kind.append(tag);
      const size = document.createElement('td');
      size.textContent = bytes(backup.bytes);
      const actions = document.createElement('td');
      const verify = document.createElement('button');
      verify.className = 'btn btn-small';
      verify.textContent = 'Prüfen';
      verify.addEventListener('click', () => act('/api/backups/verify', { name: backup.name }));
      const restore = document.createElement('button');
      restore.className = 'btn btn-small btn-danger';
      restore.textContent = 'Wiederherstellen';
      restore.addEventListener('click', async () => {
        const typed = await confirmDialog({
          title: 'Dieses Backup wiederherstellen?',
          text: `Datenbank und Medien werden durch den Stand vom ${when(backup.createdAt)} ersetzt. Alles, was danach kam, geht auf diesem Server verloren. Der jetzige Stand wird vorher gesichert. Zur Bestätigung WIEDERHERSTELLEN eintippen.`,
          type: 'WIEDERHERSTELLEN',
          action: 'Wiederherstellen',
        });
        if (typed) act('/api/backups/restore', { name: backup.name, confirm: 'WIEDERHERSTELLEN' });
      });
      actions.append(verify, restore);
      row.append(date, kind, size, actions);
      return row;
    }),
  );
}

async function refreshLog() {
  const list = $('l-list');
  let entries = [];
  try {
    entries = (await get('/api/logs')).entries;
  } catch {
    return;
  }
  if (entries.length === 0) {
    const item = document.createElement('li');
    item.className = 'empty';
    item.textContent = 'Keine Warnungen oder Fehler.';
    list.replaceChildren(item);
    return;
  }
  list.replaceChildren(
    ...entries.map((entry) => {
      const item = document.createElement('li');
      const time = document.createElement('time');
      time.textContent = when(entry.at);
      const line = document.createElement('span');
      line.className = entry.level;
      line.textContent = entry.error ? `${entry.message} – ${entry.error}` : entry.message;
      item.append(time, line);
      return item;
    }),
  );
}

$('start').addEventListener('click', () => act('/api/server/start'));
$('restart').addEventListener('click', () => act('/api/server/restart'));
$('stop').addEventListener('click', async () => {
  const yes = await confirmDialog({
    title: 'Server stoppen?',
    text: 'Solange er angehalten ist, kommen keine Nachrichten an. Sie warten auf den Geräten der Absender und werden nachgeliefert.',
    action: 'Stoppen',
  });
  if (yes) act('/api/server/stop');
});
$('copy').addEventListener('click', async () => {
  await navigator.clipboard.writeText($('url').textContent);
  $('copy').textContent = 'Kopiert';
  setTimeout(() => ($('copy').textContent = 'Kopieren'), 1500);
});
$('autostart').addEventListener('change', (event) => act('/api/autostart', { enabled: event.target.checked }));
$('b-create').addEventListener('click', () => act('/api/backups/create'));
$('l-refresh').addEventListener('click', refreshLog);
$('u-check').addEventListener('click', async () => {
  fact('u-latest', 'Wird geprüft …');
  const answer = await act('/api/update/check');
  if (!answer) return fact('u-latest', 'Nicht erreichbar', 'bad');
  latestCommit = answer.latest;
  fact('u-latest', answer.available ? `${short(answer.latest)} – neu` : `${short(answer.latest)} – aktuell`, answer.available ? 'warnc' : 'good');
  $('u-install').disabled = !answer.available;
});
$('u-install').addEventListener('click', async () => {
  const yes = await confirmDialog({
    title: 'Server aktualisieren?',
    text: 'Der Server wird aus dem neuesten Stand gebaut und kurz neu gestartet. Vorher wird ein Backup erstellt.',
    action: 'Aktualisieren',
  });
  if (yes) act('/api/update/install');
});

refresh();
refreshBackups();
refreshLog();
setInterval(refresh, 5000);
setInterval(refreshLog, 30000);
