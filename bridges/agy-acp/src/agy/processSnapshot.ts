const PS_CACHE_TTL_MS = 300;

export interface SystemProcess {
  pid: number;
  args: string;
}

export class ProcessSnapshotCache {
  private cached: { sequence: number; completedAt: number; processes: readonly SystemProcess[] } | undefined;
  private pending: Promise<readonly SystemProcess[]> | undefined;
  private sequence = 0;

  constructor(
    private readonly scan: () => Promise<readonly SystemProcess[]>,
    private readonly now: () => number = Date.now,
  ) {}

  read(bypassCache = false): Promise<readonly SystemProcess[]> {
    if (bypassCache) return this.refresh();
    if (this.cached && this.now() - this.cached.completedAt < PS_CACHE_TTL_MS) {
      return Promise.resolve(this.cached.processes);
    }
    this.pending ??= this.refresh().finally(() => {
      this.pending = undefined;
    });
    return this.pending;
  }

  private async refresh(): Promise<readonly SystemProcess[]> {
    const sequence = ++this.sequence;
    try {
      const processes = await this.scan();
      // A fresh ownership check can finish before an earlier list scan.
      if (this.cached === undefined || this.cached.sequence < sequence) {
        this.cached = { sequence, completedAt: this.now(), processes };
      }
      return processes;
    } catch {
      return [];
    }
  }
}
