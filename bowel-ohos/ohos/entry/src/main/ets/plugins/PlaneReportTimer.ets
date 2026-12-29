/** 仅对控制面缺报做迟滞。收到有效心跳（包括明确故障）立即重置。 */
const REPORT_MS = 2000;
const MISS_LIMIT = 3;
export const REPORT_MAX_AGE_MS = 2 * REPORT_MS;
export const REPORT_DEGRADE_MS = REPORT_MAX_AGE_MS + (MISS_LIMIT - 1) * REPORT_MS;

export class PlaneReportTimer {
  private timer: number = -1;

  clear(): void {
    if (this.timer >= 0) clearTimeout(this.timer);
    this.timer = -1;
  }

  expect(age: number, onMiss: (count: number, expired: boolean) => void): void {
    this.clear();
    // 首次超时仍是报告时间 + 4001ms。每个后续心跳周期只计一次，不在唤醒时补计。
    let misses = 0;
    const schedule = (delay: number): void => {
      const id = setTimeout((): void => {
        if (id !== this.timer) return;
        this.timer = -1;
        ++misses;
        if (misses < MISS_LIMIT) schedule(REPORT_MS);
        onMiss(misses, misses === MISS_LIMIT);
      }, delay);
      this.timer = id;
    };
    schedule(REPORT_MAX_AGE_MS + 1 - age);
  }
}
