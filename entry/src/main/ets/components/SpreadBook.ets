import { ReaderZoomPage, ImageLoadedEvent } from './ReaderZoomPage';

/**
 * 平板横屏的"双页跨页"静止版式。
 *
 * ┌──────────────┬──────────────┐
 * │              │              │
 * │ 2s+1 (后半页) │   2s (静止侧) │   ← 右开本（RTL / 日漫）
 * │              │              │
 * └──────────────┴──────────────┘
 *   ┌──────────────┬──────────────┐
 *   │              │              │
 *   │  2s (前半页)  │ 2s+1 (后半页) │   ← 左开本（LTR）
 *   │              │              │
 *   └──────────────┴──────────────┘
 *
 * **这里只画静止状态**。翻页交给外层 `Swiper` 的原生平移 —— 一整跨页作为一个
 * 视图整体滑走，两页始终保持贴合，不会出现半页单独移动的情况。
 *
 * 中缝的渐变留在这一层：它就是书脊的阴影，与底色、留白一起决定静止观感。
 */
const SPINE_W: number = 22;

/**
 * "空白占位页"的数据下标。
 *
 * 跨页里两个槽位的参数本来是"数据页下标"（`>= 0`）或 `-1`（没有这一页）。
 * 插入空白页时需要一个**与"没有页"不同**的值：空白页是真正的白纸（要占位、
 * 要参与书脊对称），"没有页"只是半屏空着（本话最后一页是奇数时的另一半）。
 * 所以约定：`-2` = 空白纸，`-1` = 没有页。
 */
export const SPREAD_BLANK: number = -2;

/** 空白页的纸色（比阅读器底色亮一点，才看得出"这是一张纸"） */
const BLANK_PAPER: string = '#FFFCFCFA';

@Component
export struct SpreadBook {
  @Prop winW: number = 800;
  @Prop winH: number = 640;
  /**
   * 两个槽位各自的显示宽度（vp）。
   *
   * ★ 不能再用"窗口宽 / 2"：那会让每张图在自己的半屏里 `Contain` 居中，
   *   竖向的漫画页左右都空出一块 —— 中间那一块正好骑在中缝上，看起来就是
   *   "两页之间多了一条黑缝"。这里改成由父级按**每页真实宽高比**算出
   *   满高时的宽度（再夹到半屏），两页就能真正贴在一起，多出来的空间留在屏幕两侧。
   */
  @Prop wStatic: number = 400;
  @Prop wSecond: number = 400;
  @Prop spineRight: boolean = false;
  /** 静止侧那页（本跨页的前半页 2s）；-1 = 没有，-2 = 空白占位页 */
  @Prop staticPage: number = -1;
  /** 另一页（本跨页的后半页 2s+1）；-1 = 本跨页只有一页 */
  @Prop secondPage: number = -1;
  @Prop resetToken: number = 0;
  /** 中缝的拟真书脊阴影（阅读页「眼睛」按钮控制显隐） */
  @Prop spineShadow: boolean = false;

  urlOf: (d: number) => string = (d: number) => '';
  isLoading: (d: number) => boolean = (d: number) => false;
  isFailed: (d: number) => boolean = (d: number) => false;
  /** 本地文件还没到位、后台正在补抓（此时 onError 应保持转圈，不显示重试） */
  isPending: (d: number) => boolean = (d: number) => false;
  onShownAt: (d: number) => void = (d: number) => {};
  onLoadedAt: (d: number, e?: ImageLoadedEvent) => void = (d: number, e?: ImageLoadedEvent) => {};
  onFailedAt: (d: number, e: ImageError) => void = (d: number, e: ImageError) => {};
  onRetryAt: (d: number) => void = (d: number) => {};
  onZoom: (z: boolean) => void = (z: boolean) => {};
  onTapPage: () => void = () => {};

  @Builder
  slot(d: number, w: number) {
    Column() {
      if (d >= 0) {
        ReaderZoomPage({
          url: this.urlOf(d),
          w: w,
          h: this.winH,
          gap: 0,
          filled: true,
          loading: this.isLoading(d),
          failed: this.isFailed(d),
          pending: this.isPending(d),
          resetToken: this.resetToken,
          onZoomChange: (z: boolean) => {
            this.onZoom(z);
          },
          onTap: () => {
            this.onTapPage();
          },
          onShown: () => {
            this.onShownAt(d);
          },
          onLoaded: (e?: ImageLoadedEvent) => {
            this.onLoadedAt(d, e);
          },
          onFailed: (e: ImageError) => {
            this.onFailedAt(d, e);
          },
          onRetry: () => {
            this.onRetryAt(d);
          }
        })
      } else if (d === SPREAD_BLANK) {
        // 空白占位页：一张白纸（点击同样切工具栏，否则"点空白没反应"）
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor(BLANK_PAPER)
          .hitTestBehavior(HitTestMode.None)
      }
    }
    .width(w)
    .height('100%')
    .backgroundColor(d === SPREAD_BLANK ? BLANK_PAPER : $r('app.color.reader_background'))
    .justifyContent(FlexAlign.Center)
    .onClick(() => {
      if (d < 0) {
        this.onTapPage();
      }
    })
  }

  /** 本跨页是不是真的有两页（只有一页时不画中缝，否则阴影会横在单页中间） */
  private hasBoth(): boolean {
    const a: number = this.staticPage;
    const b: number = this.secondPage;
    const okA: boolean = a >= 0 || a === SPREAD_BLANK;
    const okB: boolean = b >= 0 || b === SPREAD_BLANK;
    return okA && okB;
  }

  /**
   * 书脊阴影。
   *
   * 三层叠加才"像纸被压进装订线"：外侧一圈很淡的漫反射 + 中间一条深折痕 +
   * 紧贴折痕两侧的窄高光（模拟纸张的轻微反光）。只画一层均匀渐变会像
   * "两条黑边"，这也是 1.3.x 把它做成可开关的原因 —— 有人就喜欢干净的双页。
   * ★ 默认关闭：一图跨两页的拼图，任何中缝阴影都会把画面从中间切开。
   */
  @Builder
  spine() {
    Stack({ alignContent: Alignment.Center }) {
      Column()
        .width(SPINE_W)
        .height('100%')
        .linearGradient({
          angle: 90,
          colors: [
            ['#00000000', 0],
            ['#08FFFFFF', 0.2],
            ['#14000000', 0.4],
            ['#24000000', 0.5],
            ['#14000000', 0.6],
            ['#08FFFFFF', 0.8],
            ['#00000000', 1]
          ]
        })
      // 折痕：比背景更深的一条细线，压强感全靠它
      Column()
        .width(1)
        .height('100%')
        .backgroundColor('#1F000000')
    }
    .width(SPINE_W)
    .height('100%')
    .hitTestBehavior(HitTestMode.None)
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      Row() {
        // 右开本：后半页在左；左开本：后半页在右
        this.slot(this.spineRight ? this.secondPage : this.staticPage,
          this.spineRight ? this.wSecond : this.wStatic)
        this.slot(this.spineRight ? this.staticPage : this.secondPage,
          this.spineRight ? this.wStatic : this.wSecond)
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.Center)

      if (this.spineShadow && this.hasBoth()) {
        this.spine()
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.reader_background'))
  }
}
