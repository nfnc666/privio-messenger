import { spawn } from 'node:child_process';

/**
 * The Docker CLI, as functions.
 *
 * The CLI rather than the Engine API on purpose: it is what the documentation
 * shows and what somebody debugging this will type, so every action the
 * dashboard takes can be repeated by hand, word for word. Nothing here goes
 * through a shell — arguments are passed as a list, so a name or a value
 * can never become a command.
 */

export const CONTAINERS = {
  server: 'privio-server',
  db: 'privio-db',
  tunnel: 'privio-tunnel',
  manager: 'privio-manager',
};

/** What a test replaces to stand in for Docker. */
export const runtime = { docker: process.env.DOCKER_BIN || 'docker' };

/**
 * Runs `docker <args>` and resolves with what it said. Never rejects for a
 * non-zero exit: the caller decides what an exit code means.
 */
export function docker(args, { input, timeoutMs = 60_000, onStdout, stdoutTo } = {}) {
  return new Promise((resolve) => {
    const child = spawn(runtime.docker, args, { stdio: ['pipe', 'pipe', 'pipe'] });
    let stdout = '';
    let stderr = '';
    const timer = setTimeout(() => child.kill('SIGKILL'), timeoutMs);
    if (stdoutTo) {
      child.stdout.pipe(stdoutTo);
    } else {
      child.stdout.on('data', (chunk) => {
        if (onStdout) onStdout(chunk);
        else stdout += chunk;
      });
    }
    child.stderr.on('data', (chunk) => {
      stderr += chunk;
      if (stderr.length > 64_000) stderr = stderr.slice(-32_000);
    });
    child.on('error', (error) => {
      clearTimeout(timer);
      resolve({ code: 127, stdout, stderr: String(error.message) });
    });
    child.on('close', (code) => {
      clearTimeout(timer);
      resolve({ code: code ?? 1, stdout, stderr });
    });
    if (input && typeof input.pipe === 'function') input.pipe(child.stdin);
    else child.stdin.end(input ?? undefined);
  });
}

/** State of one container, or null when there is none by that name. */
export async function inspect(name) {
  const result = await docker(['inspect', '--type', 'container', name], { timeoutMs: 15_000 });
  if (result.code !== 0) return null;
  try {
    const [info] = JSON.parse(result.stdout);
    return {
      name,
      running: info.State?.Running === true,
      status: info.State?.Status ?? 'unknown',
      health: info.State?.Health?.Status ?? null,
      startedAt: info.State?.StartedAt ?? null,
      restartPolicy: info.HostConfig?.RestartPolicy?.Name ?? '',
      image: info.Config?.Image ?? '',
      commit: info.Config?.Labels?.['privio.commit'] ?? null,
    };
  } catch {
    return null;
  }
}

export const start = (name) => docker(['start', name], { timeoutMs: 60_000 });
export const stop = (name) => docker(['stop', '--time', '20', name], { timeoutMs: 60_000 });
export const restart = (name) => docker(['restart', '--time', '20', name], { timeoutMs: 90_000 });

export const setRestartPolicy = (name, policy) =>
  docker(['update', '--restart', policy, name], { timeoutMs: 15_000 });

/** The last lines a container wrote, both streams, oldest first. */
export async function logs(name, { tail = 200 } = {}) {
  const result = await docker(['logs', '--tail', String(tail), name], { timeoutMs: 20_000 });
  if (result.code !== 0) return [];
  return `${result.stdout}\n${result.stderr}`.split('\n').filter((line) => line.trim().length > 0);
}

/** Runs a command inside a running container. */
export const exec = (name, command, options = {}) =>
  docker(['exec', ...(options.input ? ['-i'] : []), name, ...command], options);

/** Waits until a container reports healthy, or the time is up. */
export async function waitHealthy(name, { timeoutMs = 120_000, pollMs = 2_000 } = {}) {
  const deadline = Date.now() + timeoutMs;
  for (;;) {
    const info = await inspect(name);
    if (info?.running && (info.health === 'healthy' || info.health === null)) return true;
    if (Date.now() >= deadline) return false;
    await new Promise((resolve) => setTimeout(resolve, pollMs));
  }
}

/** CPU and memory of the named containers, as Docker measures them. */
export async function stats(names) {
  const result = await docker(['stats', '--no-stream', '--format', '{{json .}}', ...names], {
    timeoutMs: 20_000,
  });
  if (result.code !== 0) return [];
  const rows = [];
  for (const line of result.stdout.split('\n')) {
    if (!line.trim()) continue;
    try {
      const row = JSON.parse(line);
      rows.push({
        name: row.Name,
        cpuPercent: Number.parseFloat(String(row.CPUPerc).replace('%', '')) || 0,
        memoryPercent: Number.parseFloat(String(row.MemPerc).replace('%', '')) || 0,
        memory: String(row.MemUsage ?? ''),
      });
    } catch {
      // A line that is not JSON is Docker saying something else; not a row.
    }
  }
  return rows;
}
