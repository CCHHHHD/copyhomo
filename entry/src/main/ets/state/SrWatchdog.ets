import { Logger } from '../common/Logger';
import { SrEngine } from '../common/SrEngine';

const TAG: string = 'SrWatchdog';

/**
 * 主线程看门狗（只诊断，不改流程）。
 *
 * 背景：用户反馈"超分一开始，应用内就卡到几乎什么都做不了，但系统其它地方正常"。
 * 光看每页总耗时看不出是哪一步在冻结主线程 —— 这里放一个 100ms 的定时器，
 * 主线程只要被谁占住超过阈值，定时器回调就会迟到，迟到多少就是"卡了多久"；
 * 同时读出 `SrEngine.stage`，于是日志能直接说出**卡在哪一步**：
 *
 *   主线程卡住约 1732ms（当时阶段：AI 推理，该阶段已持续 2100ms）
 *
 * 用定时器而不是性能采样，是因为它测的正是"用户能不能点动"这件事本身：
 * 主线程一旦不可用，计时器就停摆。
 *
 * ★ v9 归因修正：卡顿期间主线程根本跑不了代码，阶段标记（`SrEngine.mark`）往往是在**卡顿结束之后**
 * 才被执行的 ⇒ 直接读 `SrEngine.stage` 会把这段卡顿记到"刚被标记的新阶段"头上（旧日志里
 * `当时阶段：AI 推理，该阶段已持续 2ms` 全是这么来的）。现在改成：**当前阶段若是在这段卡顿
 * 时间窗内才标记的，就归因到上一个阶段**，并把两个阶段都打到日志里。
 */
export class SrWatchdog {
  /** 采样间隔（ms）：也当作"正常迟到"的基准值 */
  private static readonly TICK: number = 100;
  /** 轻卡阈值：超过就记一条，说明界面已经能感觉到顿 */
  private static readonly JANK: number = 300;
  /** 重卡阈值：超过就归入"界面基本不可用" */
  private static readonly STALL: number = 1000;

  private static timer: number = -1;
  private static last: number = 0;
  private static samples: number = 0;
  private static jankCount: number = 0;
  private static stallCount: number = 0;
  /** 累计卡住的时间（= 每次迟到量减去正常间隔） */
  private static lostMs: number = 0;
  private static worstMs: number = 0;
  private static worstStage: string = '';
  /** 按阶段汇总：阶段名与"该阶段卡住的总毫秒 / 次数"（阶段种类很少，线性查就够） */
  private static names: Array<string> = [];
  private static lostByStage: Array<number> = [];
  private static countByStage: Array<number> = [];
  /** 上一次采样时看到的阶段（用于把卡顿归因到"卡顿真正发生的那一段"，见 v9 归因修正） */
  private static prevStage: string = '空闲';
  private static prevStageAt: number = 0;
  /**
   * ★ v9.1 前后台分开统计：切到后台后系统会限流 CPU（真机实测：同一台机器上"自检"前台 0.36s、
   * 后台 1.15s，单次卡顿前台 0.5s、后台 1.7~2.1s）。混在一起会让人误判"前台也这么卡"。
   */
  private static fgJank: number = 0;
  private static fgLost: number = 0;
  private static bgJank: number = 0;
  private static bgLost: number = 0;

  /** 开始监听（超分批次开始时调一次；重复调用会被忽略） */
  static start(): void {
    if (SrWatchdog.timer !== -1) {
      return;
    }
    SrWatchdog.last = Date.now();
    SrWatchdog.samples = 0;
    SrWatchdog.jankCount = 0;
    SrWatchdog.stallCount = 0;
    SrWatchdog.lostMs = 0;
    SrWatchdog.worstMs = 0;
    SrWatchdog.worstStage = '';
    SrWatchdog.names = [];
    SrWatchdog.lostByStage = [];
    SrWatchdog.countByStage = [];
    SrWatchdog.prevStage = SrEngine.stage;
    SrWatchdog.prevStageAt = SrEngine.stageAt;
    SrWatchdog.fgJank = 0;
    SrWatchdog.fgLost = 0;
    SrWatchdog.bgJank = 0;
    SrWatchdog.bgLost = 0;
    SrWatchdog.timer = setInterval((): void => {
      SrWatchdog.tick();
    }, SrWatchdog.TICK);
    Logger.i(TAG, `主线程看门狗已启动（每 ${SrWatchdog.TICK}ms 采样，≥${SrWatchdog.JANK}ms 记卡顿）`);
  }

  /** 停止并打汇总（超分批次结束时调；只打一条，便于日志检索） */
  static stop(): void {
    if (SrWatchdog.timer === -1) {
      return;
    }
    clearInterval(SrWatchdog.timer);
    SrWatchdog.timer = -1;
    const avg: number = SrWatchdog.jankCount > 0 ? Math.round(SrWatchdog.lostMs / SrWatchdog.jankCount) : 0;
    Logger.i(TAG, `主线程看门狗小结：采样 ${SrWatchdog.samples} 次，卡顿 ${SrWatchdog.jankCount} 次`
      + `（其中 ≥${SrWatchdog.STALL}ms 的 ${SrWatchdog.stallCount} 次），累计卡住 ${SrWatchdog.lostMs}ms，`
      + `平均每次 ${avg}ms，最长 ${SrWatchdog.worstMs}ms（阶段：${SrWatchdog.worstStage}）`
      + `｜按阶段：${SrWatchdog.summaryText()}`
      + `｜前后台：前台 ${SrWatchdog.fgJank} 次/${SrWatchdog.fgLost}ms`
      + `、后台 ${SrWatchdog.bgJank} 次/${SrWatchdog.bgLost}ms（后台被系统限流，数字偏大）`);
  }

  /** 当前是否在监听（排查用） */
  static isRunning(): boolean {
    return SrWatchdog.timer !== -1;
  }

  private static tick(): void {
    const now: number = Date.now();
    const startAt: number = SrWatchdog.last;
    const gap: number = now - startAt;
    SrWatchdog.last = now;
    SrWatchdog.samples++;
    const cur: string = SrEngine.stage;
    const curAt: number = SrEngine.stageAt;
    if (gap < SrWatchdog.JANK) {
      SrWatchdog.prevStage = cur;
      SrWatchdog.prevStageAt = curAt;
      return;
    }
    // 迟到量减去正常间隔 = 真正被占住的时间（定时器本身有调度误差，不追求精确）
    const lost: number = gap - SrWatchdog.TICK;
    // ★ 归因：卡顿发生在 [startAt, now] 这段窗口里。若当前阶段是在窗口**之内**才被标记的
    // （curAt >= startAt），说明本 tick 是等阶段切完才被调度到的，卡顿其实属于**上一个阶段**。
    const stage: string = curAt >= startAt ? SrWatchdog.prevStage : cur;
    SrWatchdog.jankCount++;
    SrWatchdog.lostMs += lost;
    if (SrEngine.foreground) {
      SrWatchdog.fgJank++;
      SrWatchdog.fgLost += lost;
    } else {
      SrWatchdog.bgJank++;
      SrWatchdog.bgLost += lost;
    }
    if (gap >= SrWatchdog.STALL) {
      SrWatchdog.stallCount++;
    }
    if (lost > SrWatchdog.worstMs) {
      SrWatchdog.worstMs = lost;
      SrWatchdog.worstStage = stage;
    }
    SrWatchdog.add(stage, lost);
    const tail: string = stage !== cur
      ? `→ 采样时已切到：${cur}（已持续 ${now - curAt}ms）`
      : `（该阶段已持续 ${now - curAt}ms）`;
    Logger.w(TAG, `主线程卡住约 ${lost}ms（发生在阶段：${stage}${tail}）${SrEngine.foreground ? '' : '【当时在后台：系统限流，数字偏大】'}`);
    SrWatchdog.prevStage = cur;
    SrWatchdog.prevStageAt = curAt;
  }

  private static add(stage: string, lost: number): void {
    for (let i = 0; i < SrWatchdog.names.length; i++) {
      if (SrWatchdog.names[i] === stage) {
        SrWatchdog.lostByStage[i] = SrWatchdog.lostByStage[i] + lost;
        SrWatchdog.countByStage[i] = SrWatchdog.countByStage[i] + 1;
        return;
      }
    }
    SrWatchdog.names.push(stage);
    SrWatchdog.lostByStage.push(lost);
    SrWatchdog.countByStage.push(1);
  }

  /** 按"卡得最久"排序（阶段种类 ≤ 十来个，选择排序够用） */
  private static summaryText(): string {
    const n: number = SrWatchdog.names.length;
    if (n === 0) {
      return '无';
    }
    const idx: Array<number> = [];
    for (let i = 0; i < n; i++) {
      idx.push(i);
    }
    const parts: Array<string> = [];
    for (let k = 0; k < n; k++) {
      let best: number = k;
      for (let j = k + 1; j < n; j++) {
        if (SrWatchdog.lostByStage[idx[j]] > SrWatchdog.lostByStage[idx[best]]) {
          best = j;
        }
      }
      const tmp: number = idx[k];
      idx[k] = idx[best];
      idx[best] = tmp;
      const i: number = idx[k];
      parts.push(`${SrWatchdog.names[i]} ${SrWatchdog.countByStage[i]} 次/${SrWatchdog.lostByStage[i]}ms`);
    }
    return parts.join('、');
  }
}
