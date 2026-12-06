import assert from 'node:assert/strict';
import { describe, it } from 'node:test';
import { checkPublic, countConnections, readServerLog, readTunnelLog } from '../src/status.mjs';

describe('reading the tunnel', () => {
  it('finds the temporary address a quick tunnel was given, and the newest one', () => {
    const { quickUrl, connected } = readTunnelLog([
      '2026-12-06T02:00:00Z INF |  https://old-words-here-first.trycloudflare.com  |',
      '2026-12-06T02:00:01Z INF Registered tunnel connection connIndex=0',
      '2026-12-06T03:00:00Z INF |  https://calm-river-blue-stone.trycloudflare.com  |',
    ]);
    assert.equal(quickUrl, 'https://calm-river-blue-stone.trycloudflare.com');
    assert.equal(connected, true);
  });

  it('says not connected once the connection is lost, until it is back', () => {
    const lost = ['INF Registered tunnel connection connIndex=0', 'ERR Lost connection with the edge'];
    assert.equal(readTunnelLog(lost).connected, false);
    assert.equal(readTunnelLog([...lost, 'INF Registered tunnel connection connIndex=1']).connected, true);
    assert.equal(readTunnelLog([]).connected, false);
  });

  it('takes an address only from Cloudflare\'s own domain', () => {
    assert.equal(readTunnelLog(['visit https://evil.example/trycloudflare.com now']).quickUrl, null);
  });
});

describe('counting connections', () => {
  const header = '  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode';
  const row = (local, remote, state) => `   0: ${local} ${remote} ${state} 00000000:00000000 00:00000000 00000000  1000        0 1 1`;

  it('counts established connections to the API port, and nothing else', () => {
    const table = [
      header,
      row('00000000:1F90', '00000000:0000', '0A'), // the listening socket
      row('0A0012AC:1F90', '030012AC:A1B2', '01'), // from the tunnel
      row('0A0012AC:1F90', '030012AC:A1B3', '01'), // from the tunnel
      row('0100007F:1F90', '0100007F:C000', '01'), // the health check, talking to itself
      row('0A0012AC:9C40', '050012AC:1538', '01'), // the server's own connection to Postgres
      row('0A0012AC:1F90', '030012AC:A1B4', '06'), // closing
    ].join('\n');
    assert.equal(countConnections(table), 2);
    assert.equal(countConnections(''), 0);
  });
});

describe('the error log', () => {
  const line = (fields) => JSON.stringify({ time: 1796523303028, pid: 1, hostname: 'x', ...fields });

  it('keeps warnings and errors, newest first, and drops everything quieter', () => {
    const entries = readServerLog([
      line({ level: 30, msg: 'request completed' }),
      line({ level: 40, msg: 'TOTP_SECRET_KEY is unset' }),
      line({ level: 50, msg: 'health check failed', err: { message: 'connect ECONNREFUSED', stack: 'secret stack' } }),
      'not json at all',
    ]);
    assert.deepEqual(entries.map((entry) => [entry.level, entry.message, entry.error]), [
      ['error', 'health check failed', 'connect ECONNREFUSED'],
      ['warning', 'TOTP_SECRET_KEY is unset', null],
    ]);
  });

  it('passes on four fields and no others, whatever a log line carries', () => {
    const [entry] = readServerLog([
      line({ level: 50, msg: 'x', accountId: 'acc-1', username: 'ann', req: { url: '/v1/messages' }, token: 't' }),
    ]);
    assert.deepEqual(Object.keys(entry).sort(), ['at', 'error', 'level', 'message']);
    assert.ok(!JSON.stringify(entry).includes('ann'));
  });
});

describe('asking the public address', () => {
  const answering = (status, body) => async () => ({ ok: status >= 200 && status < 300, status, json: async () => body });

  it('is reachable only when the server itself says it is well', async () => {
    assert.equal((await checkPublic('https://api.example.org', { fetchImpl: answering(200, { status: 'ok' }) })).ok, true);
    // Cloudflare answering for a server that is down.
    assert.equal((await checkPublic('https://api.example.org', { fetchImpl: answering(502, null) })).ok, false);
    // Something else entirely answering 200 at that address.
    assert.equal((await checkPublic('https://api.example.org', { fetchImpl: answering(200, { hello: 'world' }) })).ok, false);
  });

  it('asks the health route of exactly that address, and gives up on silence', async () => {
    let asked;
    await checkPublic('https://api.example.org/', {
      fetchImpl: async (url) => {
        asked = url;
        throw Object.assign(new Error('timed out'), { name: 'TimeoutError' });
      },
    });
    assert.equal(asked, 'https://api.example.org/health');
    assert.equal(await checkPublic(''), null);
  });
});
