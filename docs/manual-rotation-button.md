# manual-rotation-button

# 手动旋转按钮：实现规范（HarmonyOS / ArkTS）

本文档描述一套已在真机（含折叠屏）验证过的手动旋转方案，可直接移植到其他 HarmonyOS 应用。

系统开启旋转锁定时，页面不会跟随手机转动。这个方案在用户把手机横过来后短暂显示一个悬浮按钮，点击即把页面转到**用户实际握持的那一侧**（左横、右横都对），并在用户转回原来的方向类别后自动交还系统原本的旋转策略。

---

## 1. 最终行为（验收标准）

1. 系统旋转锁定开启，用户把手机从竖屏横过来：约 0.3 秒后右下角出现半透明玻璃按钮，带淡入，约 4 秒后自动淡出。
2. 点击按钮：页面转到用户握住的那一侧横屏。左手转、右手转都应正确，不会转到反方向。
3. 转好之后，把手机转回竖屏并保持：约 0.5 秒后应用恢复系统声明的方向策略（重新受旋转锁定约束）。
4. 同一姿势下按钮只出现一次；用户不点、等它消失后，必须真的再转动一次手机才会重新出现。
5. 旋转锁定关闭时按钮不出现（此时窗口本来就跟随重力，无需提示）。
6. 全屏视频播放期间不抢方向、不弹按钮。
7. 应用切到后台，重力监听必须注销。

---

## 2. 关键结论：不要用 display.rotation，也不要用 USER\_ROTATION\_\*

这两点是本方案能"转对方向"的核心，绕开它们就会重新踩坑。

**不要用 **`display.getDefaultDisplaySync().rotation`** 判断左右横屏。**
在折叠屏（如 Pura X，内屏 2584×1828 天然横向）上，`rotation` 的索引与"哪条边朝上"是镜像关系。用它做自校准会得到相反结论，表现为"点了往反方向转"甚至"转两下"。该值只表示显示缓冲区的旋转，不等于握持方向。

**判断竖/横只用重力：**
`|gravity.x| > |gravity.y|` 即横屏类别。至于左右哪一侧，交给系统，不要自己算。

**点击时用 **`AUTO_ROTATION_LANDSCAPE`** / **`AUTO_ROTATION_PORTRAIT`**，不要用 **`USER_ROTATION_*`**。**
`USER_ROTATION_*` 是"请求一个固定方向"，会受控制中心旋转开关约束，而且无法表达"用户握的是哪一侧"。`AUTO_ROTATION_*` 交给系统按重力决定具体方向——视频类应用正是靠它在旋转锁定开启时仍能自由横屏，这是系统允许的行为。

**只在兜底里用 **`USER_ROTATION_*`，且必须先确认窗口尺寸完全没有变化，否则会转第二次。

---

## 3. 依赖

```ts
import { window } from '@kit.ArkUI';
import { sensor } from '@kit.SensorServiceKit';
```

- 重力传感器 `sensor.SensorId.GRAVITY` 通常无需在 `module.json5` 声明权限；若你的 SDK 版本报权限错误，再补 `ohos.permission.ACCELEROMETER`。
- 需要一个"应用声明的方向策略"函数。本项目是折叠屏返回 `AUTO_ROTATION_RESTRICTED`，其余 `FOLLOW_DESKTOP`；其他项目按自身启动时 `setPreferredOrientation` 的设置保持一致即可。
- 需要当前视口宽度/高度和底部导航条高度（用于按钮定位），从你自己的窗口监听里取。

---

## 4. 代码

### 4.1 声明的方向策略

```ts
// utils/AppWindowOrientation.ets
import { display, window } from '@kit.ArkUI';

// 与应用启动时设置的方向保持一致：恢复时就是恢复"系统原本会说该怎么转"。
export function appWindowOrientation(): window.Orientation {
  try {
    if (display.isFoldable()) {
      return window.Orientation.AUTO_ROTATION_RESTRICTED;
    }
  } catch (error) {
  }
  return window.Orientation.FOLLOW_DESKTOP;
}
```

### 4.2 控制器（可直接粘贴）

自包含，不依赖任何 UI。通过回调通知页面显示/隐藏按钮。

```ts
// utils/ManualRotationController.ets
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

  // 只在"竖/横"两个类别之间判断；左右哪一侧交给系统。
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
  // 只有视口宽高与点击瞬间完全一致才补一次，否则会"转两下"。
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
```

### 4.3 页面集成

```ts
import { window } from '@kit.ArkUI';
import { appWindowOrientation } from '../utils/AppWindowOrientation';
import { ManualRotationController } from '../utils/ManualRotationController';

@Entry
@Component
struct MyPage {
  @StorageProp('my.window_width') windowWidth: number = 0;
  @StorageProp('my.window_height') windowHeight: number = 0;
  @StorageProp('my.nav_indicator_height') navigationIndicatorHeight: number = 0;

  @State private rotateHintVisible: boolean = false;
  @State private rotateTargetLandscape: boolean = false;
  @State private rotateIconAngle: number = 0;
  private rotation: ManualRotationController | null = null;

  aboutToAppear(): void {
    this.rotation = new ManualRotationController(
      (): number => this.windowWidth,
      (): number => this.windowHeight,
      (): window.Orientation => appWindowOrientation(),
      (orientation: window.Orientation): void => {
        this.applyPreferredOrientation(orientation);
      },
      (visible: boolean, targetLandscape: boolean, iconAngle: number): void => {
        this.rotateHintVisible = visible;
        this.rotateTargetLandscape = targetLandscape;
        this.rotateIconAngle = iconAngle;
      },
      (): void => {
        // 换成项目自己的触感反馈（如 vibration 短振），留空也可
      });
  }

  // 页面可见时才监听；后台不跑传感器。
  onPageShow(): void {
    if (this.rotation !== null) {
      this.rotation.start();
    }
  }

  onPageHide(): void {
    if (this.rotation !== null) {
      this.rotation.stop();
    }
  }

  aboutToDisappear(): void {
    if (this.rotation !== null) {
      this.rotation.stop();
    }
  }

  private async applyPreferredOrientation(orientation: window.Orientation): Promise<void> {
    try {
      const mainWindow: window.Window = await window.getLastWindow(getContext(this));
      await mainWindow.setPreferredOrientation(orientation);
    } catch (error) {
    }
  }
}
```

> 若页面在 `Navigation` / `NavDestination` 里，`onPageShow` / `onPageHide` 不会触发，改用 `onShown` / `onHidden`，并在 `aboutToDisappear` 兜底注销。

### 4.4 按钮 UI

作为页面根 `Stack` 的直接子节点挂载（不要塞进自定义组件的内部布局里，否则 `.position` 会以该组件为参照系）：

```ts
  @Builder
  private RotateHint(): void {
    if (this.rotateHintVisible) {
      Stack({ alignContent: Alignment.Center }) {
        SymbolGlyph($r('sys.symbol.rectangle_portrait_rotate'))
          .fontSize(24)
          .fontColor([Color.White])
          .rotate({ angle: this.rotateIconAngle })
          .animation({ duration: 180, curve: Curve.EaseOut })
      }
      .width(56)
      .height(56)
      .borderRadius(28)
      .backgroundColor('rgba(255,255,255,0.14)')
      .backgroundBlurStyle(BlurStyle.COMPONENT_THICK)
      .border({ width: 0.5, color: 'rgba(255,255,255,0.28)' })
      .onClick((): void => {
        if (this.rotation !== null) {
          this.rotation.rotateNow();
        }
      })
      .position({
        x: Math.max(0, (this.windowWidth > 0 ? this.windowWidth : 390) - 74),
        y: Math.max(0, (this.windowHeight > 0 ? this.windowHeight : 844)
          - this.navigationIndicatorHeight - 74)
      })
      .zIndex(60)
      .transition(TransitionEffect.OPACITY.animation({ duration: 200, curve: Curve.EaseOut }))
    }
  }
```

定位公式：按钮直径 56，圆半径 28；距离屏幕右边 18、距离导航条上沿 18，于是 `x = 宽 - (56 + 18)`、`y = 高 - 导航条高 - 74`。圆角半径取 28 使圆形与屏幕 R 角同心内切，不会顶到圆角外。

如果项目里已有系统材质按钮组件（本项目的 `MaterialButton`，`materialLevel: 2` + 回退模糊），优先用它替换上面的 `backgroundColor` + `backgroundBlurStyle` 组合，材质观感更接近系统：

```ts
MaterialButton({
  buttonWidth: 56, buttonHeight: 56, buttonRadius: 28,
  surfaceColor: Color.Transparent, materialLevel: 2, applyShadow: true,
  enableFallbackBlur: true, buttonMonopolizeEvents: true,
  accessibilityLabel: '旋转屏幕',
  onButtonClick: (): void => { /* rotateNow() */ }
}) {
  SymbolGlyph($r('sys.symbol.rectangle_portrait_rotate'))
    .fontSize(24).fontColor([Color.White])
    .rotate({ angle: this.rotateIconAngle })
}
```

---

## 5. 参数表

| 参数 | 值 | 作用 |
| --- | --- | --- |
| 采样间隔 | 200 ms | 精度与功耗的平衡点 |
| 平放阈值 | \\\|x\\\|,\\\|y\\\| \< 3 | 手机平放桌面时不弹按钮 |
| 姿态稳定 | 320 ms | 转动过程中不闪过按钮 |
| 按钮停留 | 4200 ms | 显示约 4 秒后淡出 |
| 点击后保护 | 700 ms | 点击瞬间的采样不参与恢复判定 |
| 恢复判定 | 回到原类别并稳定 500 ms | 避免经过竖屏时误交还 |
| 重新武装 | 点击后 1400 ms | 刚转完不立刻再弹 |
| 兜底延迟 / 条件 | 1600 ms / 视口宽高与点击时完全一致 | 防止转两下 |

---

## 6. 移植时的坑（都踩过）

1. **不要用 **`display.rotation`** 判断左右。** 折叠屏上它与握持方向镜像，会转反、转两次。判断竖横只读重力。
2. **不要自己算左右横屏。** 交给 `AUTO_ROTATION_*`，系统按重力选边。按钮图标只表现"竖↔横"（0°/90°），不画左右箭头——否则图标会与实际结果打架。
3. **兜底必须比较视口尺寸。** 不比较就会在主请求已经生效后再补一次 `USER_ROTATION_*`，表现为"转两下"。
4. **恢复要判定"类别"，不是"角度"。** 从左横直接翻到右横会经过竖屏，若一见到原类别就恢复，跟随会被中途打断。本方案要求回到原类别并连续稳定 500 ms。
5. `@Builder`** 不要在调用处按值传参。** `this.RotateHint(this.rotateHintVisible)` 这类写法会把布尔值冻结在首次渲染，按钮永远不出现或不消失。所有状态在 Builder 内部直接读 `this.xxx`。
6. **传感器生命周期。** 页面不可见就 `sensor.off`，否则后台持续采样耗电；页面销毁再兜底注销一次。NavDestination 场景用 `onShown/onHidden`。
7. **别和全屏视频抢方向。** 若项目里有全屏播放器通过 `USER_ROTATION_LANDSCAPE` 接管方向，用一个共享标志（如"当前方向 owner"）判断：被他人占用时不弹按钮、不响应点击，避免两套逻辑互相覆盖。
8. **旋转锁定关闭时不要弹。** 代码里 `landscape === windowLandscape` 会自然抑制，但如果你改动判断条件，务必保留这条，否则用户正常转屏也会被按钮打扰。

---

## 7. 移植步骤

1. 复制 `appWindowOrientation()` 到项目的 utils，改成与自身启动策略一致。
2. 复制 `ManualRotationController`，无需改动。
3. 页面加 3 个 `@State`（`visible` / `targetLandscape` / `iconAngle`）和 1 个 controller 字段。
4. `aboutToAppear` 构造 controller，把 `applyPreferredOrientation` 接到 `window.getLastWindow` + `setPreferredOrientation`。
5. `onPageShow/onPageHide/aboutToDisappear` 接 `start/stop`。
6. 在页面根 Stack 的直接子节点挂 `this.RotateHint()`，按钮文案加进字符串资源（如 `rotate_screen`）。
7. 真机验证：锁旋转后左右各横一次、点完转回竖屏、旋转锁关闭时确认不弹。

---

## 8. 给其他项目 AI 的移植指令（可直接粘贴）

> 请在当前 HarmonyOS ArkTS 项目中实现"手动旋转按钮"，严格按以下规则，不要自行发挥：
>
> 1. 新增 `utils/AppWindowOrientation.ets` 与 `utils/ManualRotationController.ets`，内容照搬本文档第 4.1、4.2 节，只把回调接到本项目的窗口方向接口。
> 2. 判断竖/横只用重力传感器 `sensor.SensorId.GRAVITY`（200ms，`|x| > |y|` 为横屏）。**禁止**使用 `display.rotation` 判断左右，**禁止**用 `USER_ROTATION_*` 作为主路径。
> 3. 点击按钮时调用 `AUTO_ROTATION_LANDSCAPE` / `AUTO_ROTATION_PORTRAIT`；仅在 1600ms 后视口宽高与点击瞬间完全一致时，才补一次 `USER_ROTATION_*`。
> 4. 页面回到原方向类别并连续稳定 500ms 后，调用项目原本声明的方向策略恢复（例如 `FOLLOW_DESKTOP`；折叠屏用 `AUTO_ROTATION_RESTRICTED`）。
> 5. 按钮：右下角 56vp 圆形，半透明 + 背景模糊 + 0.5vp 细边，`x = 宽 - 74`、`y = 高 - 导航条高度 - 74`，显示 4200ms 后淡出。用 `SymbolGlyph` 旋转图标（0°/90°），不要画左右方向箭头。
> 6. `@Builder` 内部直接读 `@State`，不要靠参数传入，否则状态会冻结。
> 7. 页面 `onPageShow` 注册、`onPageHide` 与 `aboutToDisappear` 注销传感器；若页面在 NavDestination 中，用 `onShown/onHidden`。
> 8. 若项目已有全屏视频通过 `USER_ROTATION_*` 接管方向，加共享标志互斥，视频全屏时不弹按钮。
> 9. 完成后在真机上验证：锁旋转左右横屏各一次、转回竖屏是否恢复锁定、旋转锁关闭时是否不弹按钮、快速连点是否只转一次。
