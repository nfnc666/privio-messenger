#!/usr/bin/env node
// A stand-in for the `docker` command, for the tests.
//
// It keeps what it is told in a folder (FAKE_DOCKER_DIR): every call is
// appended to calls.log, and a container's state lives in <name>.json. The
// few commands the dashboard uses answer the way Docker does.
import { appendFileSync, existsSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';

const dir = process.env.FAKE_DOCKER_DIR;
const args = process.argv.slice(2);
appendFileSync(join(dir, 'calls.log'), `${JSON.stringify(args)}\n`);

const stateFile = (name) => join(dir, `${name}.json`);
const read = (name) => (existsSync(stateFile(name)) ? JSON.parse(readFileSync(stateFile(name), 'utf8')) : null);
const write = (name, state) => writeFileSync(stateFile(name), JSON.stringify(state));
const stdin = () =>
  new Promise((resolve) => {
    const chunks = [];
    process.stdin.on('data', (chunk) => chunks.push(chunk));
    process.stdin.on('end', () => resolve(Buffer.concat(chunks)));
  });

const [command, ...rest] = args;

if (command === 'inspect') {
  const state = read(rest[rest.length - 1]);
  if (!state) process.exit(1);
  process.stdout.write(
    JSON.stringify([
      {
        State: { Running: state.running, Status: state.running ? 'running' : 'exited', StartedAt: state.startedAt ?? '2026-01-01T00:00:00Z', ...(state.health ? { Health: { Status: state.health } } : {}) },
        HostConfig: { RestartPolicy: { Name: state.restart ?? 'unless-stopped' } },
        Config: { Image: 'privio-server:local', Labels: state.commit ? { 'privio.commit': state.commit } : {} },
      },
    ]),
  );
} else if (command === 'start' || command === 'restart') {
  const name = rest[rest.length - 1];
  const state = read(name);
  if (!state) process.exit(1);
  write(name, { ...state, running: true, health: state.health ? (state.staysUnhealthy ? 'unhealthy' : 'healthy') : undefined });
} else if (command === 'stop') {
  const name = rest[rest.length - 1];
  const state = read(name);
  if (!state) process.exit(1);
  write(name, { ...state, running: false });
} else if (command === 'update') {
  const name = rest[rest.length - 1];
  write(name, { ...read(name), restart: rest[rest.indexOf('--restart') + 1] });
} else if (command === 'logs') {
  const file = join(dir, `${rest[rest.length - 1]}.log`);
  if (existsSync(file)) process.stdout.write(readFileSync(file));
} else if (command === 'stats') {
  // Like Docker: one unknown name and the whole command fails.
  const names = rest.filter((word) => word.startsWith('privio-'));
  if (names.some((name) => !read(name))) {
    process.stderr.write(`Error response from daemon: No such container: ${names.find((name) => !read(name))}\n`);
    process.exit(1);
  }
  for (const name of names) {
    process.stdout.write(`${JSON.stringify({ Name: name, CPUPerc: '1.50%', MemPerc: '4.20%', MemUsage: '43MiB / 1GiB' })}\n`);
  }
} else if (command === 'exec') {
  const words = rest.filter((word) => word !== '-i');
  const [container, program, ...programArgs] = words;
  if (container === 'privio-db' && program === 'psql') {
    process.stdout.write(`${process.env.FAKE_COUNTS ?? '3,5,4,2,7340032'}\n`);
  } else if (container === 'privio-db' && program === 'pg_dump') {
    if (process.env.FAKE_DUMP_FAILS) process.exit(1);
    process.stdout.write(readFileSync(join(dir, 'database.bin')));
  } else if (container === 'privio-db' && program === 'pg_restore' && programArgs.includes('--list')) {
    const body = await stdin();
    process.exit(body.equals(readFileSync(join(dir, 'database.bin'))) ? 0 : 1);
  } else if (container === 'privio-db' && program === 'pg_restore') {
    if (process.env.FAKE_RESTORE_FAILS) {
      await stdin();
      process.stderr.write('pg_restore: error: could not execute query\n');
      process.exit(1);
    }
    writeFileSync(join(dir, 'restored.bin'), await stdin());
  } else if (container === 'privio-server') {
    // Like a kernel without IPv6: the first table is there, the second not,
    // and `cat` says so in its exit code.
    const script = programArgs[programArgs.length - 1] ?? '';
    process.stdout.write(process.env.FAKE_PROC_TCP ?? '');
    if (!/;\s*true\s*$/.test(script)) process.exit(1);
  }
} else if (command === 'build' || command === 'tag' || command === 'compose') {
  if (command === 'build' && process.env.FAKE_BUILD_FAILS) process.exit(1);
  if (command === 'compose' && rest.includes('up')) {
    const state = read('privio-server');
    write('privio-server', { ...state, running: true, health: process.env.FAKE_NEW_SERVER_UNHEALTHY && !existsSync(join(dir, 'rolled-back')) ? 'unhealthy' : 'healthy' });
  }
  if (command === 'tag' && rest[0] === 'privio-server:previous') writeFileSync(join(dir, 'rolled-back'), '1');
}
