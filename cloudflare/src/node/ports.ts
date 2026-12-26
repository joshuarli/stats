import type { Clock, Scheduler } from "../core/ports.ts";

export const systemClock: Clock = { now: () => Date.now() };

const MAX_TIMER_MS = 2 ** 31 - 1;

export class TimerScheduler implements Scheduler {
  private readonly clock: Clock;
  private readonly fire: () => Promise<void>;
  private readonly failed: (error: unknown) => void;
  private timer: NodeJS.Timeout | null = null;
  private dueMs: number | null = null;
  /** When the timer is due by the monotonic clock, so that a wall clock set back does not hold it for as long as the step. */
  private deadlineMs = 0;
  private stopped = false;
  private readonly running = new Set<Promise<void>>();
  private readonly late: ((ms: number) => void) | undefined;

  constructor(clock: Clock, fire: () => Promise<void>, failed: (error: unknown) => void, late?: (ms: number) => void) {
    this.clock = clock;
    this.fire = fire;
    this.failed = failed;
    this.late = late;
  }

  pending(): Promise<number | null> {
    return Promise.resolve(this.dueMs);
  }

  at(atMs: number): Promise<void> {
    if (this.stopped) return Promise.resolve();
    this.dueMs = atMs;
    this.deadlineMs = performance.now() + Math.max(0, atMs - this.clock.now());
    this.arm();
    return Promise.resolve();
  }

  stop(): void {
    this.stopped = true;
    if (this.timer !== null) clearTimeout(this.timer);
    this.timer = null;
    this.dueMs = null;
  }

  async drain(): Promise<void> { await Promise.all(this.running); }

  private arm(): void {
    if (this.timer !== null) clearTimeout(this.timer);
    if (this.dueMs === null) return;
    const wait = Math.min(Math.max(0, Math.ceil(this.deadlineMs - performance.now())), MAX_TIMER_MS);
    this.timer = setTimeout(() => this.elapse(), wait);
    this.timer.unref();
  }

  private elapse(): void {
    this.timer = null;
    if (this.dueMs !== null && this.clock.now() < this.dueMs && performance.now() < this.deadlineMs) {
      this.arm();
      return;
    }
    if (this.dueMs !== null) this.late?.(Math.max(0, this.clock.now() - this.dueMs));
    this.dueMs = null;
    const task = this.fire().catch(this.failed);
    this.running.add(task);
    void task.then(() => { this.running.delete(task); }, () => { this.running.delete(task); });
  }
}
