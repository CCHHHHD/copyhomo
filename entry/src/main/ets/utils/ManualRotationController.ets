import { window } from '@kit.ArkUI';
import { sensor } from '@kit.SensorServiceKit';

const SAMPLE_NS: number = 200000000;   // 重力采样 200ms
const FLAT_THRESHOLD: number = 3;      // 平放桌面时两轴都很小
const SETTLE_MS: number = 320;         // 姿态稳定多久才出按钮
const HINT_MS: number = 4200;          // 按钮自动隐藏
const POST_TAP_GUARD_MS: number = 700; // 点击后不立即做恢复判定
const RESTORE_HOLD_MS: number = 500;   // 回到原类别并稳定多久才交还系统
const REARM_GUARD_MS: number = 1400;   // 点击后这段时间内不再弹按钮
const FALLBACK_MS: number = 1600;      // 兜底请求的延迟

export type RotateHintCallback = (visible: boolean, targetLandscape: boolean, iconAngle: number) => void;

/**
 * 手动旋转按钮的重力判定与方向请求（自包含，不依赖 UI）。
 *
 * 来源：资料库 `manual-rotation-button.md` §4.2，按本项目方向策略做了一处改动：
 * `declareOrientation` 由本项目启动策略提供（`AUTO_ROTATION_UNSPECIFIED`）。
 *
 * ★ 两条铁律（照搬，勿改）：
 * - 竖/横类别只由重力 `|x| > |y|` 决定，绝不用 `display.rotation` 判断左右；
 * - 主路径用 `AUTO_ROTATION_*` 交给系统按握持方向选边；`USER_ROTATION_*`
 *   只在兜底里用，且必须先确认视口宽高与点击瞬间完全一致，否则会「转两下」。
 */
export class ManualRotationController {
  private widthSource: () => number;
  private heightSource: () => number;
  private declareOrientation: () => window.Orientation;
  private applyOrientation: (orientation: window.Orientation) => void;
  private onHint: RotateHintCallback;
  private onTick: () => void;

  private listener: ((data: sensor.GravityResponse) => void) | null = null;
  private hintTimer: number = -1;
  private fallbackTimer: number = -1;
  private mismatchSince: number = 0;
  private appliedAt: number = 0;
  private lastDeviceLandscape: boolean = false;
  private hasDeviceLandscape: boolean = false;
  private following: boolean = false;
  private restoreLandscape: boolean = false;
  private restoreSince: number = 0;
  private probeWidth: number = 0;
  private probeHeight: number = 0;
  private suppressed: boolean = false;
  private visible: boolean = false;
  private targetLandscape: boolean = false;

  constructor(widthSource: () => number, heightSource: () => number,
    declareOrientation: () => window.Orientation,
    applyOrientation: (orientation: window.Orientation) => void,
    onHint: RotateHintCallback, onTick: () => void) {
    this.widthSource = widthSource;
    this.heightSource = heightSource;
    this.declareOrientation = declareOrientation;
    this.applyOrientation = applyOrientation;
    this.onHint = onHint;
    this.onTick = onTick;
  }

  start(): void {
    if (this.listener !== null) {
      return;
    }
    const listener: (data: sensor.GravityResponse) => void = (data: sensor.GravityResponse): void => {
      this.onSample(data.x, data.y);
    };
    try {
      sensor.on(sensor.SensorId.GRAVITY, listener, { interval: SAMPLE_NS });
      this.listener = listener;
    } catch (error) {
      this.listener = null;
    }
  }

  stop(): void {
    const listener: ((data: sensor.GravityResponse) => void) | null = this.listener;
    this.listener = null;
    this.hideHint();
    this.cancelFallback();
    this.mismatchSince = 0;
    this.restoreSince = 0;
    if (listener === null) {
      return;
    }
    try {
      sensor.off(sensor.SensorId.GRAVITY, listener);
    } catch (error) {
    }
  }

  // 只在「竖/横」两个类别之间判断；左右哪一侧交给系统。
  private onSample(x: number, y: number): void {
    const horizontal: number = Math.abs(x);
    const vertical: number = Math.abs(y);
    if (horizontal < FLAT_THRESHOLD && vertical < FLAT_THRESHOLD) {
      return;
    }
    const landscape: boolean = horizontal > vertical;
    const turned: boolean = !this.hasDeviceLandscape || landscape !== this.lastDeviceLandscape;
    this.hasDeviceLandscape = true;
    this.lastDeviceLandscape = landscape;
    if (turned) {
      this.suppressed = false;
      this.mismatchSince = 0;
    }

    if (this.following) {
      this.hideHint();
      const now: number = Date.now();
      if (now - this.appliedAt < POST_TAP_GUARD_MS) {
        this.restoreSince = 0;
        return;
      }
      // 从左横转向右横会经过竖屏，不能因此结束跟随。
      if (landscape !== this.restoreLandscape) {
        this.restoreSince = 0;
        return;
      }
      if (this.restoreSince === 0) {
        this.restoreSince = now;
        return;
      }
      if (now - this.restoreSince < RESTORE_HOLD_MS) {
        return;
      }
      this.restoreDeclared();
      return;
    }

    const windowLandscape: boolean = this.widthSource() > this.heightSource();
    if (landscape === windowLandscape) {
      this.mismatchSince = 0;
      this.suppressed = false;
      this.hideHint();
      return;
    }
    const now: number = Date.now();
    if (turned || this.mismatchSince === 0) {
      this.mismatchSince = now;
      return;
    }
    if (now - this.mismatchSince < SETTLE_MS) {
      return;
    }
    if (now - this.appliedAt < REARM_GUARD_MS) {
      return;
    }
    this.showHint(landscape);
  }

  private showHint(landscape: boolean): void {
    this.targetLandscape = landscape;
    if (this.visible || this.suppressed) {
      return;
    }
    this.visible = true;
    this.onHint(true, landscape, landscape ? 90 : 0);
    if (this.hintTimer >= 0) {
      clearTimeout(this.hintTimer);
    }
    this.hintTimer = setTimeout((): void => {
      this.hintTimer = -1;
      this.suppressed = true;
      this.hideHint();
    }, HINT_MS);
  }

  private hideHint(): void {
    if (this.hintTimer >= 0) {
      clearTimeout(this.hintTimer);
      this.hintTimer = -1;
    }
    if (!this.visible) {
      return;
    }
    this.visible = false;
    this.onHint(false, this.targetLandscape, this.targetLandscape ? 90 : 0);
  }

  // 按钮点击入口。
  rotateNow(): void {
    const toLandscape: boolean = this.targetLandscape;
    // 记住系统原本锁定的是竖还是横，转回来后按这个类别交还。
    this.restoreLandscape = this.widthSource() > this.heightSource();
    this.following = true;
    this.appliedAt = Date.now();
    this.suppressed = true;
    this.onTick();
    this.hideHint();
    this.applyOrientation(toLandscape ?
      window.Orientation.AUTO_ROTATION_LANDSCAPE : window.Orientation.AUTO_ROTATION_PORTRAIT);
    this.scheduleFallback(toLandscape);
  }

  private cancelFallback(): void {
    if (this.fallbackTimer >= 0) {
      clearTimeout(this.fallbackTimer);
    }
    this.fallbackTimer = -1;
  }

  // 兜底：个别版本对 AUTO_ROTATION_* 仍受旋转开关约束，此时窗口不会动。
  // 只有视口宽高与点击瞬间完全一致才补一次，否则会「转两下」。
  private scheduleFallback(toLandscape: boolean): void {
    this.cancelFallback();
    this.probeWidth = this.widthSource();
    this.probeHeight = this.heightSource();
    this.fallbackTimer = setTimeout((): void => {
      this.fallbackTimer = -1;
      if (!this.following) {
        return;
      }
      if (this.widthSource() !== this.probeWidth || this.heightSource() !== this.probeHeight) {
        return;
      }
      if ((this.widthSource() > this.heightSource()) === toLandscape) {
        return;
      }
      this.applyOrientation(toLandscape ?
        window.Orientation.USER_ROTATION_LANDSCAPE : window.Orientation.USER_ROTATION_PORTRAIT);
    }, FALLBACK_MS);
  }

  private restoreDeclared(): void {
    this.following = false;
    this.restoreSince = 0;
    this.appliedAt = Date.now();
    this.applyOrientation(this.declareOrientation());
  }
}
