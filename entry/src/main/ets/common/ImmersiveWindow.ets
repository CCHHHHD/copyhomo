import { window, display } from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';
import { Logger } from './Logger';

const TAG: string = 'ImmersiveWin';

/**
 * 常驻全屏沉浸窗口管理器。
 *
 * 三条铁律：
 * - 安全区只在 EntryAbility 单点写进 AppStorage，UI 只读，避免多处让位导致双层 padding；
 * - px→vp 换算必须钳制，否则 density 异常时算出 Infinity 会把内容顶出屏幕（= 全白）；
 * - 顶部 0 值防清零：主题切换/分屏瞬间 avoidArea 可能短暂为 0，
 *   此时若直接写入会把标题栏顶到刘海下面。
 *
 * ★ 禁止使用 `win.setWindowBackgroundColor()`：本机 SDK 上它的
 *   `@syscap` 对 phone/tablet/2in1 均不可用。冷启动底色走声明式的
 *   `module.json5` → `startWindowBackground` → `resources/{base,dark}/element/color.json`
 *   的 `start_window_background`。
 */
export class ImmersiveWindow {
  private static win: window.Window | undefined = undefined;
  private static lastDark: boolean = false;
  private static suppress: boolean = false;
  private static inited: boolean = false;

  /** AppStorage key：顶部系统避让区高度（vp） */
  static readonly KEY_TOP: string = 'sysTopInsetVp';
  /** AppStorage key：底部导航条避让区高度（vp） */
  static readonly KEY_BOTTOM: string = 'sysBottomInsetVp';
  /** AppStorage key：窗口宽/高（vp）—— 网格列数、全屏阅读器要用 */
  static readonly KEY_W: string = 'sysWinWidthVp';
  static readonly KEY_H: string = 'sysWinHeightVp';

  static init(win: window.Window): void {
    ImmersiveWindow.win = win;
    win.setWindowLayoutFullScreen(true).catch((err: Error) => {
      // 纯装饰性，失败不影响功能
    });
    ImmersiveWindow.applyBarContentColor(ImmersiveWindow.lastDark);
    ImmersiveWindow.syncInsets(win);
    ImmersiveWindow.syncSizeFromDisplay();
    if (ImmersiveWindow.inited) {
      return;
    }
    ImmersiveWindow.inited = true;
    try {
      win.on('avoidAreaChange', (data: window.AvoidAreaOptions) => {
        if (data.type === window.AvoidAreaType.TYPE_SYSTEM
          || data.type === window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR) {
          ImmersiveWindow.syncInsets(win);
          ImmersiveWindow.syncSizeFromDisplay();
        }
      });
    } catch (err) {
      Logger.w(TAG, `avoidAreaChange 监听注册失败：${Logger.errText(err as ESObject)}`);
    }
    try {
      win.on('windowSizeChange', (size: window.Size) => {
        ImmersiveWindow.syncSize(size.width, size.height);
      });
    } catch (err) {
      Logger.w(TAG, `windowSizeChange 监听注册失败：${Logger.errText(err as ESObject)}`);
    }
  }

  /** 全屏阅读器等场景隐藏系统栏前调用，避免 insets 归零引起布局跳动 */
  static setSuppressInsetSync(on: boolean): void {
    ImmersiveWindow.suppress = on;
  }

  /** 顶栏图标/文字随明暗主题反色 */
  static applyBarContentColor(dark: boolean): void {
    ImmersiveWindow.lastDark = dark;
    ImmersiveWindow.setSystemBar({
      statusBarContentColor: dark ? '#FFFFFF' : '#000000',
      navigationBarContentColor: dark ? '#FFFFFF' : '#000000'
    } as window.SystemBarProperties);
  }

  /** 状态栏/导航条底色透明 —— 沉浸光感的前提 */
  static setTransparentBars(): void {
    ImmersiveWindow.setSystemBar({
      statusBarColor: '#00000000',
      navigationBarColor: '#00000000'
    } as window.SystemBarProperties);
  }

  /** 阅读器全屏：隐藏系统栏 */
  static setBarsHidden(hidden: boolean): void {
    if (hidden) {
      ImmersiveWindow.setSystemBar({
        statusBarColor: '#00000000',
        navigationBarColor: '#00000000'
      } as window.SystemBarProperties);
    }
  }

  private static systemBarSupported(): boolean {
    try {
      // 系统栏 API 在 2in1 上不生效，且编译期会给 "unavailable to 2in1" 告警
      return deviceInfo.deviceType !== '2in1';
    } catch (err) {
      return true;
    }
  }

  private static setSystemBar(props: window.SystemBarProperties): void {
    const w: window.Window | undefined = ImmersiveWindow.win;
    if (w === undefined || !ImmersiveWindow.systemBarSupported()) {
      return;
    }
    try {
      // ★ 只写 .catch() 挡不住同步抛出的场景（"This API is unavailable to 2in1."），
      //   外层必须再加一层 try/catch。
      w.setWindowSystemBarProperties(props).catch((err: Error) => {
        // 忽略
      });
    } catch (err) {
      // 忽略
    }
  }

  private static syncSizeFromDisplay(): void {
    try {
      const d: display.Display = display.getDefaultDisplaySync();
      ImmersiveWindow.syncSize(d.width, d.height);
    } catch (err) {
      Logger.w(TAG, `读取屏幕尺寸失败：${Logger.errText(err as ESObject)}`);
    }
  }

  private static syncSize(widthPx: number, heightPx: number): void {
    try {
      const density: number = display.getDefaultDisplaySync().densityPixels;
      if (!isFinite(widthPx) || !isFinite(heightPx) || !isFinite(density) || density <= 0) {
        return;
      }
      const w: number = Math.round(widthPx / density);
      const h: number = Math.round(heightPx / density);
      if (w > 0) {
        AppStorage.setOrCreate<number>(ImmersiveWindow.KEY_W, w);
      }
      if (h > 0) {
        AppStorage.setOrCreate<number>(ImmersiveWindow.KEY_H, h);
      }
    } catch (err) {
      Logger.w(TAG, `写入窗口尺寸失败：${Logger.errText(err as ESObject)}`);
    }
  }

  private static syncInsets(win: window.Window): void {
    if (ImmersiveWindow.suppress) {
      return;
    }
    try {
      const sys: window.AvoidArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
      const indicator: window.AvoidArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
      const density: number = display.getDefaultDisplaySync().densityPixels;
      const topVp: number = ImmersiveWindow.px2vpSafe(sys.topRect.height, density);
      const bottomVp: number = ImmersiveWindow.px2vpSafe(indicator.bottomRect.height, density);
      const curTop: number = AppStorage.get<number>(ImmersiveWindow.KEY_TOP) ?? 0;
      if (!(topVp === 0 && curTop > 0)) {
        AppStorage.setOrCreate<number>(ImmersiveWindow.KEY_TOP, topVp);
      }
      AppStorage.setOrCreate<number>(ImmersiveWindow.KEY_BOTTOM, bottomVp);
    } catch (err) {
      Logger.w(TAG, `syncInsets 失败：${Logger.errText(err as ESObject)}`);
    }
  }

  /** px→vp：钳制非有限值与零/负 density（否则 Infinity 直接白屏） */
  private static px2vpSafe(px: number, density: number): number {
    if (!isFinite(px) || !isFinite(density) || density <= 0) {
      return 0;
    }
    const vp: number = px / density;
    if (!isFinite(vp) || vp < 0) {
      return 0;
    }
    return vp > 200 ? 200 : vp;
  }
}