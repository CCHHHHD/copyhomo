import { Ui } from '../common/Ui';
import { SegChip } from './FilterChip';

/** 悬浮分段栏本体高度（3 内边距 + 36 胶囊 + 3） */
export const SHELF_SEG_BAR_H: number = 42;
/** 悬浮分段栏的上下留白 */
export const SHELF_SEG_BAR_GAP: number = 8;
/** 悬浮分段栏占用的总高（含上下留白）—— 页面滚动内容让位用这个值 */
export const SHELF_SEG_TOTAL_H: number = SHELF_SEG_BAR_H + SHELF_SEG_BAR_GAP * 2;

/**
 * 书架页的「订阅 / 历史 / 下载」分段栏 —— **不跟随页面滚动的独立悬浮控件**。
 *
 * ## 为什么它要"悬浮"
 *
 * 它原来躺在滚动内容的第二个 item 里，会跟着内容滚走。悬浮之后：
 * 无论列表滚到哪，切换视角的入口始终在手边；滚动时内容从它底下穿过，
 * 玻璃才有素材可模糊。
 *
 * ## 为什么是自绘玻璃（而不是 `systemMaterialEffect`）
 *
 * API 26 起沉浸光感收窄了生效范围（官方《开启沉浸光感》原文）：
 * 除弹窗类组件/接口与 Slider/Toggle/Select 外，**"其他组件仅在
 * Navigation/NavDestination 标题栏或横向 Tabs 中 barPosition 为 BarPosition.End
 * 的底部 TabBar 中生效。在其他区域中设置沉浸光感效果不生效"**（静默失效）。
 * 这条栏悬浮在页面中部，系统材质拿不到 —— 按官方问答给的绕过方案自绘：
 * `backgroundEffect`（API 11 起可用，模糊组件背后的内容，**不受范围约束**）
 * + 半透明蒙层 + 高光描边 + 柔和阴影。
 *
 * ## 命中测试
 *
 * `HitTestMode.Transparent`：自己与子节点（胶囊）响应点击，但**不阻塞**下层
 * 列表 —— 从这条栏上起手的滑动照样能把列表滚起来。
 */
@Component
export struct ShelfSegBar {
  /** 距屏幕顶的距离（= 状态栏让位 + 系统标题栏高 + 留白） */
  @Prop topMargin: number = 0;
  /** 当前选中：0 订阅 / 1 历史 / 2 下载 */
  @Prop tab: number = 0;
  /** 选中回调（由页面负责切 tab 与刷新数据） */
  onSelect: (t: number) => void = (t: number) => {};

  /**
   * 玻璃四件套的第 1 层（背景采样）。
   *
   * ★ 向底部 Tab 栏那种"沉浸光感强档"看齐的关键是**透明度**：
   *   蒙层越淡，背后的内容越"透"得出来 —— 之前用 70% 不透明的
   *   `glass_fallback` 做底色，等于把模糊结果又盖了一层白，只剩"厚毛玻璃"。
   *   现在的组合：
   *   - `radius: 36`（大半径 → 强档那种"糊得很深"的质感）；
   *   - `saturation: 1.6`（饱和增艳 —— 系统材质最标志性的观感，背后色块会"亮"出来）；
   *   - `brightness: 1.12`（轻微提亮）；
   *   - `color: glass_tint`（12% 白，只做极轻的调色）。
   */
  private glassOptions(): BackgroundEffectOptions {
    return {
      radius: 36,
      saturation: 1.6,
      brightness: 1.12,
      color: $r('app.color.glass_tint'),
      adaptiveColor: AdaptiveColor.AVERAGE
    } as BackgroundEffectOptions;
  }

  build() {
    Column() {
      Row() {
        SegChip({
          label: $r('app.string.library_tab_collect'),
          active: this.tab === 0,
          onTap: () => {
            this.onSelect(0);
          }
        })
        SegChip({
          label: $r('app.string.library_tab_history'),
          active: this.tab === 1,
          onTap: () => {
            this.onSelect(1);
          }
        })
        SegChip({
          label: $r('app.string.library_tab_download'),
          active: this.tab === 2,
          onTap: () => {
            this.onSelect(2);
          }
        })
        SegChip({
          label: $r('app.string.library_tab_bookmark'),
          active: this.tab === 3,
          onTap: () => {
            this.onSelect(3);
          }
        })
      }
      .width('100%')
      .height(SHELF_SEG_BAR_H)
      .padding(3)
      .borderRadius(SHELF_SEG_BAR_H / 2)
      // 玻璃四件套：背景采样 → 材质蒙层 → 边缘高光 → 阴影
      // （蒙层走 `glass_tint` 极淡色 —— 见 glassOptions 的说明）
      .backgroundEffect(this.glassOptions())
      .backgroundColor($r('app.color.glass_tint'))
      .border({ width: 1, color: $r('app.color.glass_border') })
      .shadow({ radius: 16, color: $r('app.color.glass_shadow'), offsetY: 4 })
      .clip(true)
    }
    .width('100%')
    .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD })
    .margin({ top: this.topMargin, bottom: SHELF_SEG_BAR_GAP })
    // 点击响应、不阻塞下层列表滚动
    .hitTestBehavior(HitTestMode.Transparent)
  }
}
