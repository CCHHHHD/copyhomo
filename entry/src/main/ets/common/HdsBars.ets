import {
  HdsTabsFloatingStyle, HdsTabsBackgroundStyle, HdsNavigationTitleBarOptions,
  ScrollEffectType, BlurStrategy, HdsNavigationTitleBarStyle, HdsNavigationBackgroundStyle,
  TitleBarStyleOptions, ScrollEffectOptions, TitleBarContentOptions, HdsNavigationTitle,
  HdsTabsAttribute, SystemMaterialParams
} from '@kit.UIDesignKit';
import { SystemMaterial, MaterialTier } from './SystemMaterial';
import { Ui } from './Ui';

/**
 * HDS 栏（顶栏 / 悬浮页签条）的统一构造。
 *
 * ## 沉浸光感的两条分支必须都写
 *
 * - HDS 支持的设备（本机模拟器 / API ≥ 23 的华为设备）：给 `systemMaterialEffect`，
 *   由系统按 `MaterialLevel` 出玻璃 —— **这是"API 26 美学"真正生效的地方**，
 *   它能拿到系统级的实时背景采样与温控调光，是任何自绘模糊做不到的。
 * - 不支持的设备：`systemMaterialEffect` 会被**静默忽略**，而 HDS 悬浮页签条的
 *   底色默认"由材质给" —— 此时可能什么都不画，图标直接浮在内容上，
 *   看起来像"页签条消失"。所以必须补一层经典模糊兜底（见 `TabsGlassFallback`）。
 *
 * ## 为什么到处显式声明中间变量
 *
 * ArkTS 禁止"无类型对象字面量"（`arkts-no-untyped-obj-literals`）：
 * 嵌套的对象字面量即使外层已经 `as` 成某接口，内层仍会被判为无类型。
 * 所以每一层都先声明成具名接口类型的局部变量再赋值。
 */
export class HdsBars {
  /**
   * 悬浮页签条样式。浮起的三条件在调用处缺一不可：
   * `.vertical(false)` + `.barPosition(BarPosition.End)` + `.barOverlap(true)`。
   */
  static tabsFloating(bottomInset: number, tier: MaterialTier): HdsTabsFloatingStyle {
    const mask: HdsTabsBackgroundStyle = {
      maskColor: '#00000000',
      maskHeight: Ui.TAB_BAR_H + 36
    };
    const style: HdsTabsFloatingStyle = {
      barSideMargin: Ui.PAGE_PAD,
      // 让到系统导航条之上，再留一点呼吸
      barBottomMargin: bottomInset + Ui.TAB_BOTTOM_GAP,
      // 内容滚到页签条下面时，底部一条渐变把内容"收"进去，避免硬切
      gradientMask: mask,
      // 交给系统温控调节（屏幕发热时系统会自己降材质强度，比我们自己猜可靠）
      thermoCtrl: true
    };
    const eff: SystemMaterialParams | undefined = SystemMaterial.hdsEffect(tier);
    if (eff !== undefined) {
      style.systemMaterialEffect = eff;
    }
    return style;
  }

  /**
   * 顶栏样式。
   *
   * `avoidLayoutSafeArea: true` 是**全局唯一**的让位点：
   * 顶栏浮在内容之上不占布局，内容自己用占位 item 让位。
   * 根容器**不要再加 padding** —— 否则让位两次，首屏内容会被推下去（表现为"搜索框消失"）。
   */
  static titleBar(title: ResourceStr, tier: MaterialTier, withScrollEffect: boolean = true): HdsNavigationTitleBarOptions {
    const titleInner: HdsNavigationTitle = { mainTitle: title };
    const content: TitleBarContentOptions = { title: titleInner };

    const transparentBg: HdsNavigationBackgroundStyle = { backgroundColor: '#00000000' };
    const scrolledBg: HdsNavigationBackgroundStyle = {
      backgroundColor: $r('app.color.hds_title_bar_scrolled_bg')
    };
    const originalStyle: HdsNavigationTitleBarStyle = { backgroundStyle: transparentBg };
    const scrollEffectStyle: HdsNavigationTitleBarStyle = { backgroundStyle: scrolledBg };

    const scrollOn: ScrollEffectOptions = {
      enableScrollEffect: true,
      scrollEffectType: ScrollEffectType.GRADIENT_BLUR,
      enableRefreshOffsetChange: true
    };
    const scrollOff: ScrollEffectOptions = { enableScrollEffect: false };

    const stylePart: TitleBarStyleOptions = withScrollEffect
      ? {
        // 滚动时由"全透明"渐变到"模糊+底色"，这是 HDS 顶栏的标准手感
        scrollEffectOpts: scrollOn,
        originalStyle: originalStyle,
        scrollEffectStyle: scrollEffectStyle,
        blurStrategy: BlurStrategy.ADAPTIVE,
        thermoCtrl: true
      }
      : {
        scrollEffectOpts: scrollOff,
        originalStyle: { backgroundStyle: scrolledBg },
        thermoCtrl: true
      };

    const eff: SystemMaterialParams | undefined = SystemMaterial.hdsEffect(tier);
    if (eff !== undefined) {
      stylePart.systemMaterialEffect = eff;
    }

    const opts: HdsNavigationTitleBarOptions = {
      avoidLayoutSafeArea: true,
      content: content,
      style: stylePart
    };
    return opts;
  }
}

/**
 * 经典模糊兜底。
 *
 * 用 `AttributeModifier` 而不是"写两套 HdsTabs 分支"：属性链没法条件分支，
 * 复制两份组件树以后一定会漂移（改了一处忘了另一处）。
 */
export class TabsGlassFallback implements AttributeModifier<HdsTabsAttribute> {
  applyNormalAttribute(instance: HdsTabsAttribute): void {
    if (!SystemMaterial.isHdsSupported()) {
      instance.barBackgroundColor($r('app.color.tab_bar_fallback_bg'));
      instance.barBackgroundBlurStyle(BlurStyle.COMPONENT_THICK);
    }
  }
}