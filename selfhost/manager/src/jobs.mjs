/**
 * One long task at a time — a backup, a restore, an update — with a log
 * somebody can watch.
 *
 * One at a time because every one of them stops, replaces or reads the whole
 * server: a restore that starts while a backup is being written would be
 * reading and overwriting the same database at once.
 */
export class Jobs {
  constructor() {
    this.current = null;
    this.history = [];
    this.nextId = 1;
  }

  get busy() {
    return this.current !== null;
  }

  /** Starts [work] unless something is already running. Returns the job. */
  start(kind, work) {
    if (this.current) {
      const error = new Error(`Es läuft bereits ein Vorgang: ${this.current.kind}`);
      error.code = 'busy';
      throw error;
    }
    const job = {
      id: String(this.nextId++),
      kind,
      state: 'running',
      startedAt: new Date().toISOString(),
      finishedAt: null,
      log: [],
      result: null,
      error: null,
    };
    const say = (line) => {
      job.log.push({ at: new Date().toISOString(), line: String(line) });
      if (job.log.length > 500) job.log.shift();
    };
    this.current = job;
    job.done = (async () => {
      try {
        job.result = (await work(say)) ?? null;
        job.state = 'succeeded';
      } catch (error) {
        job.error = String(error?.message ?? error);
        say(`Fehlgeschlagen: ${job.error}`);
        job.state = 'failed';
      } finally {
        job.finishedAt = new Date().toISOString();
        this.current = null;
        this.history.unshift(job);
        this.history.length = Math.min(this.history.length, 20);
      }
      return job;
    })();
    return job;
  }

  find(id) {
    if (this.current?.id === id) return this.current;
    return this.history.find((job) => job.id === id) ?? null;
  }

  /** What the dashboard shows: no promise, no internals. */
  static view(job) {
    if (!job) return null;
    const { id, kind, state, startedAt, finishedAt, log, result, error } = job;
    return { id, kind, state, startedAt, finishedAt, log, result, error };
  }
}
