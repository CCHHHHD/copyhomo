import { Ui } from '../common/Ui';

/**
 * `Image.onComplete` 的回调事件。
 *
 * ★ 为什么要自己声明一遍：ArkTS 有一条 `arkts-no-obj-literals-as-types`，
 *   **不允许把对象字面量当类型写**（`(e?: { width: number }) => …` 直接编译失败），
 *   而 SDK 里 `onComplete(callback: (event?: { width: number; … }) => void)`
 *   （`sdk/default/openharmony/ets/component/image.d.ts:1265`）恰好就是匿名字面量类型。
 *   这里按 SDK 的字段原样声明一个具名 interface，结构上完全一致。
 *
 * （原先定义在 `screens/ReaderPage.ets`，本组件化时挪到这里，
 *   阅读页从本文件 import —— 两处各写一份会在字段漂移时对不上。）
 */
export interface ImageLoadedEvent {
  width: number;
  height: number;
  componentWidth: number;
  componentHeight: number;
  loadingStatus: number;
  contentWidth: number;
  contentHeight: number;
  contentOffsetX: number;
  contentOffsetY: number;
}

/** 双击放大到的倍数 */
const ZOOM_DOUBLE: number = 2.4;
/** 捏合上限 */
const ZOOM_MAX: number = 5;
/** 捏合下限（等于"未缩放"） */
const ZOOM_MIN: number = 1;
/** 捏合松手时低于该值视为"回原状"，吸附回去 —— 留一点迟滞，免得 1.02 倍卡在半路 */
const ZOOM_SNAP: number = 1.06;
/** 判定"处于缩放态"的阈值（浮点比较留余量） */
const ZOOM_EPS: number = 1.001;
/** 双击 / 吸附回弹的动画时长（ms） */
const ZOOM_MS: number = 220;

/**
 * 阅读页的单页图片（可缩放）。
 *
 * ## 手势（全部只在"本组件区域内"生效）
 * - **双指捏合**：在 1x ~ 5x 之间连续缩放，以捏合中心为焦点（焦点下的画面不动）
 * - **双击**：1x ↔ 2.4x 切换；放大时以双击点为焦点
 * - **双指拖动**：缩放后平移查看（边界内，拖不出白边）
 * - **单击**：切换工具栏（回调给父级）
 *
 * ## ★ 为什么只挂"双指"手势，不注册单指拖动
 *
 * 父容器（竖排的 `List` / 横排的 `Swiper`）靠**单指拖动**翻页/滚动，
 * 而 ArkUI 的手势竞争规则是"子组件手势优先"：本能一旦在子项上注册了
 * 单指 `PanGesture`，非缩放状态下的普通滑动就会被它吃掉，父容器再也收不到 ——
 * 现象就是"漫画页拖不动"（本工程在工具栏命中测试上已经踩过一次同类坑，
 * 见 `ReaderPage.build()` 里 `HitTestMode` 的注释）。
 *
 * 所以这里注册的四个手势对"单指拖动"全部不可见：
 * `Tap`（要求位移极小）、`Pinch(2)`、`Pan(2)` 都要求两指或点击，
 * 父容器的翻页/滚动得以原样保留。代价是缩放后只能用**双指拖动**平移，
 * 这也正是需求描述的操作方式。
 *
 * ## ★ 为什么拆成三层（全 A/B/C）而不是在同层写 `.scale().translate()`
 *
 * ArkUI 里 `scale` 与 `translate` 作为两个独立属性，谁先应用没有稳定的公开约定；
 * 而缩放中心（默认组件中心）与平移量之间是耦合的 —— 一旦顺序理解错了，
 * "以某点为焦点缩放"的补偿公式就会整体偏移。
 * 拆成三层后每层只做一件事：
 *
 * ```
 * A: 裁剪层（尺寸恒定、手势宿主）        ← clip 只在缩放时开启
 *   B: 平移层（translate，屏幕空间位移） ← 不受 C 的缩放影响
 *     C: 缩放层（scale，以自身中心为锚）
 *       Image（100% x 100%，Contain）
 * ```
 *
 * 于是渲染位置有确定的模型：`屏幕位置 = 中心 + (p - 中心)·s + t`。
 * 以焦点 p0 缩放（焦点不动）的补偿公式：`t = t0 + p0·(s0 - s)`，
 * 双击放大、捏合缩放都直接套用这一个式子。
 *
 * ## 缩放态与父容器
 *
 * `s > 1` 期间父容器必须停止翻页/滚动（否则双指拖动会同时翻页），
 * 由父级通过 `onZoomChange` 计数控制。本组件只负责**如实上报**，
 * 并且在被销毁（滚出缓存/换章节）时归还计数 —— 漏掉这一步，
 * 父容器会永远停在"禁止翻页"上。
 *
 * ## 参数的更新语义（V1 状态管理）
 * - `w` / `h`：`@Prop`（窗口宽度变化时要能穿透到已存在的条目）+ 变化即重置缩放；
 * - `resetToken`：`@Prop @Watch`，父级翻页时 +1；
 * - `loading` / `failed` / `url`：普通成员。它们的变化一律伴随 `LazyForEach` 的
 *   **key 变化**（key 里带了比例/失败位/重试次数），条目会整体重建，
 *   普通成员会跟着新一次构建刷新 —— 不需要 `@Prop` 的逐帧同步开销。
 */
@Component
export struct ReaderZoomPage {
  /** 图片地址（含重试参数，由父级拼好） */
  url: string = '';
  /** 页面宽（vp）—— 缩放边界与焦点补偿用；变化即重置缩放 */
  @Prop @Watch('onViewportChanged') w: number = 360;
  /** 页面高（vp）—— 同时是组件高度；变化 = 视口/图片尺寸变了，重置缩放 */
  @Prop @Watch('onViewportChanged') h: number = 640;
  /** 底部间隔（竖排模式两页之间的空白） */
  gap: number = 0;
  /** 是否用阅读底色铺底（横向翻页模式）；竖排用骨架色 */
  filled: boolean = false;
  /** 图片未就绪（显示转圈；此期间忽略缩放手势） */
  loading: boolean = false;
  /** 加载失败（显示重试；此期间忽略缩放手势） */
  failed: boolean = false;
  /**
   * 这一页的本地文件还没落盘、后台正在补抓（其他图源的 `file://` 页常见）。
   *
   * ★ 这种页的 `Image.onError` 是"文件此刻还不存在"，**不是真失败** ——
   *   若照常显示"点击重试"，用户会看到一整屏还没轮到下载的页全挂着重试按钮。
   *   pending 时 onError 只维持转圈，把判定交给后台补抓 / 25 秒兜底自查。
   */
  pending: boolean = false;
  /** 翻页计数：变化即把缩放清回原状（父级每次翻页 +1） */
  @Prop @Watch('onReset') resetToken: number = 0;
  /**
   * 是否启用**页内**缩放手势。
   *
   * ★ 竖排连续模式是"整表缩放"（所有页一起放大、由外层列表接管手势）——
   *   那种模式下本组件必须**完全不挂手势**：否则 item 的 Tap2/Pinch/Pan
   *   （内层优先）会先把双击/捏合吃掉，外层永远收不到。
   *   置 false 时这里挂一个**空的手势组**（`GestureGroup` 的变参允许为空），
   *   等于"本层不参与任何手势竞争"。
   */
  zoomEnabled: boolean = true;

  /** 缩放态变化上报（父级据此暂停翻页/滚动） */
  onZoomChange: (zoomed: boolean) => void = (zoomed: boolean) => {};
  /** 单击回调（父级切换工具栏） */
  onTap: () => void = () => {};
  /** 组件进屏（父级布防"图片 25 秒未完成"的超时兜底） */
  onShown: () => void = () => {};
  /** 图片加载成功 */
  onLoaded: (e?: ImageLoadedEvent) => void = (e?: ImageLoadedEvent) => {};
  /** 图片加载失败 */
  onFailed: (e: ImageError) => void = (e: ImageError) => {};
  /** 点击"重试" */
  onRetry: () => void = () => {};

  /** 渲染用的变换状态：缩放倍数 s、平移 (tx, ty)（屏幕空间，vp） */
  @State private s: number = 1;
  @State private tx: number = 0;
  @State private ty: number = 0;
  /**
   * 内部加载态（★ 图片自身的 onComplete / onError 驱动）。
   *
   * 为什么不直接用父级传进来的 `loading`：
   * 横排翻页模式下条目 key 是稳定的（不重建），父级的 `loading` 传进来后不会再更新 ——
   * 依赖"重建刷新"会出现**图已经出来了、转圈还在**。改成内部状态后，图片一完成
   * 自己就把转圈收掉；父级的 `loading` 只作为**初值**（重建/重试时用）。
   * 竖排仍是"key 带状态 → 重建"的路径，初值来自父级，行为不变。
   */
  @State private innerLoading: boolean = false;
  @State private innerFailed: boolean = false;

  /** 手势会话基线（手势开始时快照） */
  private s0: number = 1;
  private tx0: number = 0;
  private ty0: number = 0;
  /** 捏合基线：识别成功那一刻的 `e.scale`（识别阈值期间比例已经动过，不清零就有首帧跳变） */
  private pinchBase: number = 1;
  /** 双指拖动起点偏移（同理，消除识别阈值的首帧跳变） */
  private panBaseX: number = 0;
  private panBaseY: number = 0;
  /** 捏合焦点（相对页面中心，vp） */
  private focusX: number = 0;
  private focusY: number = 0;
  /** 捏合进行中：这段时间双指拖动不参与（两套补偿公式会互相覆盖） */
  private pinching: boolean = false;
  /** 已经向父级上报过"缩放态"（去重，避免反复加减父级计数） */
  private zoomReported: boolean = false;

  aboutToAppear(): void {
    // 父级的 loading/failed 只作初值（重建时生效）；之后由图片自身回调维护
    this.innerLoading = this.loading;
    this.innerFailed = this.failed;
    this.onShown();
  }

  aboutToDisappear(): void {
    // ★ 带着缩放态被销毁（滚出缓存 / 换章节）也要归还父级的"暂停"计数，
    //   否则父容器会永远停在"禁止翻页"上。
    if (this.zoomReported) {
      this.zoomReported = false;
      this.onZoomChange(false);
    }
  }

  /** 视口/版面尺寸变化（窗口宽度变化、图片量出真实高度）→ 清回原状 */
  onViewportChanged(): void {
    this.resetZoom();
  }

  /** 父级翻页 → 清回原状（只清缩放；加载态跟着图片回调走，翻页不应把转圈重新点亮） */
  onReset(): void {
    this.resetZoom();
  }

  private resetZoom(): void {
    this.s = 1;
    this.tx = 0;
    this.ty = 0;
    this.reportZoom();
  }

  /** 把"是否处于缩放态"的变化上报给父级（状态没变就不打扰） */
  private reportZoom(): void {
    const z: boolean = this.s > ZOOM_EPS;
    if (z === this.zoomReported) {
      return;
    }
    this.zoomReported = z;
    this.onZoomChange(z);
  }

  // ---------------------------------------------------------------- 手势

  /** 双击：处于缩放态则还原，否则以双击点为焦点放大到 ZOOM_DOUBLE */
  private onDoubleTap(e: GestureEvent): void {
    if (this.innerLoading || this.innerFailed) {
      return;
    }
    if (this.s > ZOOM_EPS) {
      this.animateZoom(1, 0, 0);
    } else {
      const px: number = this.eventLocalX(e) - this.w / 2;
      const py: number = this.eventLocalY(e) - this.h / 2;
      const ns: number = ZOOM_DOUBLE;
      // 焦点不动：t = p0·(1 - s)（此刻 s0 = 1、t0 = 0）
      this.animateZoom(ns, this.clampX(px * (1 - ns), ns), this.clampY(py * (1 - ns), ns));
    }
    this.reportZoom();
  }

  private pinchStart(e: GestureEvent): void {
    if (this.innerLoading || this.innerFailed) {
      return;
    }
    this.pinching = true;
    this.s0 = this.s;
    this.tx0 = this.tx;
    this.ty0 = this.ty;
    this.pinchBase = e.scale > 0 ? e.scale : 1;
    this.focusX = e.pinchCenterX - this.w / 2;
    this.focusY = e.pinchCenterY - this.h / 2;
  }

  private pinchUpdate(e: GestureEvent): void {
    if (!this.pinching) {
      return;
    }
    const base: number = this.pinchBase > 0 ? this.pinchBase : 1;
    let ns: number = this.s0 * (e.scale / base);
    if (ns > ZOOM_MAX) {
      ns = ZOOM_MAX;
    }
    if (ns < ZOOM_MIN) {
      ns = ZOOM_MIN;
    }
    // 焦点不动：t = t0 + p0·(s0 - s)
    const ntx: number = this.clampX(this.tx0 + this.focusX * (this.s0 - ns), ns);
    const nty: number = this.clampY(this.ty0 + this.focusY * (this.s0 - ns), ns);
    this.s = ns;
    this.tx = ntx;
    this.ty = nty;
    this.reportZoom();
  }

  private pinchEnd(): void {
    if (!this.pinching) {
      return;
    }
    this.pinching = false;
    if (this.s < ZOOM_SNAP) {
      // 捏到位又松手：吸附回原状（比卡在 1.02 倍清爽）
      this.animateZoom(1, 0, 0);
    }
    this.reportZoom();
  }

  private panStart(e: GestureEvent): void {
    this.tx0 = this.tx;
    this.ty0 = this.ty;
    this.panBaseX = e.offsetX;
    this.panBaseY = e.offsetY;
  }

  private panUpdate(e: GestureEvent): void {
    // 只在缩放态平移；捏合过程中不插手（两套公式会互相覆盖）
    if (this.s <= ZOOM_EPS || this.pinching || this.innerLoading || this.innerFailed) {
      return;
    }
    const ntx: number = this.clampX(this.tx0 + (e.offsetX - this.panBaseX), this.s);
    const nty: number = this.clampY(this.ty0 + (e.offsetY - this.panBaseY), this.s);
    this.tx = ntx;
    this.ty = nty;
  }

  /** 平移量钳制：放大 s 倍后，可平移范围 = 页面尺寸·(s-1)/2（拖不出白边） */
  private clampX(x: number, s: number): number {
    const m: number = this.w * (s - 1) / 2;
    if (m <= 0) {
      return 0;
    }
    return x < -m ? -m : (x > m ? m : x);
  }

  private clampY(y: number, s: number): number {
    const m: number = this.h * (s - 1) / 2;
    if (m <= 0) {
      return 0;
    }
    return y < -m ? -m : (y > m ? m : y);
  }

  /**
   * 显式属性动画（`UIContext.animateTo`；全局 `animateTo` 自 API 18 起已废弃）。
   * 状态在闭包内**同步赋成目标值**，后续渲染由动画接管 —— 因此调用方的
   * `reportZoom()` 在动画发起后立即读 `this.s` 就是目标值，判断是准的。
   */
  private animateZoom(ns: number, ntx: number, nty: number): void {
    this.getUIContext().animateTo({ duration: ZOOM_MS, curve: Curve.EaseInOut }, () => {
      this.s = ns;
      this.tx = ntx;
      this.ty = nty;
    });
  }

  /** 双击点在本组件内的局部坐标 x（vp） */
  private eventLocalX(e: GestureEvent): number {
    const list: Array<FingerInfo> = e.fingerList;
    if (list !== undefined && list.length > 0) {
      return list[0].localX;
    }
    const loc: EventLocationInfo | undefined = e.tapLocation;
    if (loc !== undefined) {
      return loc.x;
    }
    return this.w / 2;
  }

  private eventLocalY(e: GestureEvent): number {
    const list: Array<FingerInfo> = e.fingerList;
    if (list !== undefined && list.length > 0) {
      return list[0].localY;
    }
    const loc: EventLocationInfo | undefined = e.tapLocation;
    if (loc !== undefined) {
      return loc.y;
    }
    return this.h / 2;
  }

  // ---------------------------------------------------------------- 渲染

  build() {
    if (this.zoomEnabled) {
      // ── 页内缩放模式（横排）：挂全套手势 ──
      Stack({ alignContent: Alignment.Center }) {
        this.pageBody()
      }
      .width('100%')
      .height(this.h)
      .backgroundColor(this.filled ? $r('app.color.reader_background') : $r('app.color.skeleton'))
      // 只在缩放时裁剪：放大后的画面不越出本页边界（不漏到相邻页/工具栏），
      // 而未缩放（绝大多数时间）时不付出离屏合成的开销。
      .clip(this.s > ZOOM_EPS)
      .margin({ bottom: this.gap })
      .gesture(
        GestureGroup(GestureMode.Parallel,
          // 点击类：单击/双击互斥（挂双击后，单击会等 300ms 双击判定超时再触发——
          // 这是"双击缩放"的固有代价，与系统相册一致）。
          GestureGroup(GestureMode.Exclusive,
            // ★ distanceThreshold：手指位移超过阈值就不再算"点击" ——
            //   没有它时，放大后的两次快速拖动会被判成双击（触发缩小），非常影响手感。
            TapGesture({ count: 2, fingers: 1, distanceThreshold: 24 })
              .onAction((event: GestureEvent) => {
                this.onDoubleTap(event);
              }),
            TapGesture({ count: 1, fingers: 1, distanceThreshold: 24 })
              .onAction(() => {
                this.onTap();
              })
          ),
          // 双指类：捏合与拖动并行识别，各管各的（捏合期间拖动不参与）
          GestureGroup(GestureMode.Parallel,
            PinchGesture({ fingers: 2 })
              .onActionStart((event: GestureEvent) => {
                this.pinchStart(event);
              })
              .onActionUpdate((event: GestureEvent) => {
                this.pinchUpdate(event);
              })
              .onActionEnd(() => {
                this.pinchEnd();
              }),
            // ★ 单指平移（原来是双指）：放大后单指拖拽看细节是阅读器的标准交互 ——
            //   横排模式下放大时 Swiper 已被 `disableSwipe` 禁用，单指 Pan 独占；
            //   未放大时 Swiper 的内置滑动阈值更低会先赢得竞争，翻页不受影响。
            PanGesture({ fingers: 1, distance: 12 })
              .onActionStart((event: GestureEvent) => {
                this.panStart(event);
              })
              .onActionUpdate((event: GestureEvent) => {
                this.panUpdate(event);
              })
          )
        )
      )
    } else {
      // ── 整表缩放模式（竖排连续）：本层不挂任何手势 ──
      // 否则 item 的 Tap2/Pinch（内层优先）会先把双击/捏合吃掉，外层列表收不到。
      //
      // ★ 这里必须是 if/else 两条分支，**不能**写成 `.gesture(条件 ? A : B)`：
      //   实测三元表达式包出来的手势组不会被识别（横排模式下双击/单击全部失效），
      //   手势必须出现在"无条件的属性位置"上。
      Stack({ alignContent: Alignment.Center }) {
        this.pageBody()
      }
      .width('100%')
      .height(this.h)
      .backgroundColor(this.filled ? $r('app.color.reader_background') : $r('app.color.skeleton'))
      .clip(this.s > ZOOM_EPS)
      .margin({ bottom: this.gap })
    }
  }

  /** 页面主体（图片层 + 加载中/失败提示）—— 由 build 的两条分支共用 */
  @Builder
  pageBody() {
      // —— 图片层：B（平移）套 C（缩放）套 Image ——
      Stack({ alignContent: Alignment.Center }) {
        Stack({ alignContent: Alignment.Center }) {
          Image(this.url)
            .width('100%')
            .height('100%')
            .objectFit(ImageFit.Contain)
            .onComplete((e?: ImageLoadedEvent) => {
              // 图片确实出来了：内部收起转圈/失败态（不依赖父级重建）
              this.innerLoading = false;
              this.innerFailed = false;
              this.onLoaded(e);
            })
            .onError((e: ImageError) => {
              if (this.pending) {
                // 文件还没到位、后台在补：维持转圈，不要显示"重试"
                this.innerLoading = true;
                this.innerFailed = false;
              } else {
                this.innerLoading = false;
                this.innerFailed = true;
              }
              this.onFailed(e);
            })
        }
        .scale({ x: this.s, y: this.s })
        .width('100%')
        .height('100%')
      }
      .translate({ x: this.tx, y: this.ty })
      .width('100%')
      .height('100%')

      // 比例未知 = 还在下载。给个明确的"加载中"，别让用户对着灰块猜。
      // ★ 用 `.visibility()` 而不是 `if`：`LazyForEach` 的条目被数据源通知后走的是
      //   ArkUI 的**局部更新**路径 —— 属性会被重新求值，但 `if` 分支不会重判
      //   （原始实现里踩过这个坑，见 git 历史/ReaderPage 注释）。
      Column({ space: Ui.SPACE_SM }) {
        LoadingProgress()
          .width(40)
          .height(40)
          .color($r('app.color.brand_primary'))
        Text($r('app.string.reader_loading_images'))
          .fontSize(Ui.FONT_CAPTION)
          .fontColor($r('app.color.text_tertiary'))
      }
      .visibility(this.innerLoading ? Visibility.Visible : Visibility.None)

      // 失败态：可点重试。转圈和失败不能同时出现，否则用户不知道该点哪里。
      Column({ space: Ui.SPACE_SM }) {
        SymbolGlyph($r('sys.symbol.arrow_clockwise'))
          .fontSize(26)
          .fontColor([$r('app.color.text_secondary')])
        Text($r('app.string.reader_retry_image'))
          .fontSize(Ui.FONT_CAPTION)
          .fontColor($r('app.color.brand_primary'))
      }
      .visibility(this.innerFailed ? Visibility.Visible : Visibility.None)
      .onClick(() => {
        this.onRetry();
      })
  }
}
