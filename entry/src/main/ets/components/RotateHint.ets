import { window } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { ImmersiveWindow } from '../common/ImmersiveWindow';
import { appWindowOrientation } from '../utils/AppWindowOrientation';
import { ManualRotationController } from '../utils/ManualRotationController';

/** AppStorage 键：按钮可见 / 目标横竖 / 图标角度（主页与阅读页共用同一份状态） */
export const ROTATE_HINT_VISIBLE: string = 'rotateHintVisible';
export const ROTATE_HINT_LANDSCAPE: string = 'rotateHintLandscape';
export const ROTATE_HINT_ANGLE: string = 'rotateHintAngle';

/**
 * 手动旋转按钮的应用级宿主。
 *
 * 为什么不在页面里 new controller：
 * - 主页 `Index` 是 @Entry、阅读页是 NavDestination（没有可靠的 onHidden），
 *   两处各建一套会同时跑两份重力采样、互相抢方向；
 * - 这里做成单例，由 `EntryAbility.onForeground/onBackground` 启停 ——
 *   「应用切后台必须注销传感器」这条硬要求由应用生命周期保证，比页面更稳；
 * - 状态写 AppStorage，主页和阅读页各挂一个 `RotateHintButton()`，
 *   同一时刻只有可见页那份在屏幕上，无需页面持有 controller 字段。
 */
export class RotateHintController {
  private static instance: ManualRotationController | null = null;

  static init(): void {
    if (RotateHintController.instance !== null) {
      return;
    }
    RotateHintController.instance = new ManualRotationController(
      (): number => AppStorage.get<number>(ImmersiveWindow.KEY_W) ?? 360,
      (): number => AppStorage.get<number>(ImmersiveWindow.KEY_H) ?? 800,
      (): window.Orientation => appWindowOrientation(),
      (orientation: window.Orientation): void => {
        RotateHintController.applyOrientation(orientation);
      },
      (visible: boolean, landscape: boolean, angle: number): void => {
        AppStorage.setOrCreate<boolean>(ROTATE_HINT_VISIBLE, visible);
        AppStorage.setOrCreate<boolean>(ROTATE_HINT_LANDSCAPE, landscape);
        AppStorage.setOrCreate<number>(ROTATE_HINT_ANGLE, angle);
      },
      (): void => {
        // 本项目没有触感反馈接口，留空即可（文档：留空也可）
      }
    );
  }

  static start(): void {
    RotateHintController.init();
    if (RotateHintController.instance !== null) {
      RotateHintController.instance.start();
    }
  }

  static stop(): void {
    if (RotateHintController.instance !== null) {
      RotateHintController.instance.stop();
    }
  }

  static rotateNow(): void {
    if (RotateHintController.instance !== null) {
      RotateHintController.instance.rotateNow();
    }
  }

  private static applyOrientation(orientation: window.Orientation): void {
    const ctx: common.UIAbilityContext | undefined =
      AppStorage.get<common.UIAbilityContext>('cmhAbilityContext');
    if (ctx === undefined) {
      return;
    }
    window.getLastWindow(ctx).then((win: window.Window): void => {
      win.setPreferredOrientation(orientation).catch((): void => {
        // 个别设备/窗口状态不支持时忽略：主路径已尝试，兜底由 controller 接管
      });
    }).catch((): void => {
    });
  }
}

/**
 * 右下角半透明玻璃旋转按钮。
 *
 * ★ 状态全部在组件内部直接读 `this.xxx`（@StorageProp），
 *   不要写成 `RotateHintButton({ visible: ... })` 的按值传参 ——
 *   那样布尔值会冻结在首次渲染，按钮永远不出现或不消失。
 */
@Component
export struct RotateHintButton {
  @StorageProp('rotateHintVisible') visible: boolean = false;
  @StorageProp('rotateHintAngle') iconAngle: number = 0;
  @StorageProp(ImmersiveWindow.KEY_W) winWidth: number = 360;
  @StorageProp(ImmersiveWindow.KEY_H) winHeight: number = 800;
  @StorageProp(ImmersiveWindow.KEY_BOTTOM) bottomInset: number = 0;

  build() {
    if (this.visible) {
      Stack({ alignContent: Alignment.Center }) {
        SymbolGlyph($r('sys.symbol.rectangle_portrait_rotate'))
          .fontSize(24)
          .fontColor([Color.White])
          .rotate({ angle: this.iconAngle })
          .animation({ duration: 180, curve: Curve.EaseOut })
      }
      .width(56)
      .height(56)
      .borderRadius(28)
      .backgroundColor('rgba(255,255,255,0.14)')
      .backgroundBlurStyle(BlurStyle.COMPONENT_THICK)
      .border({ width: 0.5, color: 'rgba(255,255,255,0.28)' })
      .accessibilityText($r('app.string.rotate_screen'))
      .onClick((): void => {
        RotateHintController.rotateNow();
      })
      // 距右 18、距导航条上沿 18：x = 宽 - 74，y = 高 - 导航条高 - 74
      .position({
        x: Math.max(0, (this.winWidth > 0 ? this.winWidth : 390) - 74),
        y: Math.max(0, (this.winHeight > 0 ? this.winHeight : 844) - this.bottomInset - 74)
      })
      .zIndex(60)
      .transition(TransitionEffect.OPACITY.animation({ duration: 200, curve: Curve.EaseOut }))
    }
  }
}
