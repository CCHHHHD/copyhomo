/**
 * 设备形态（界面模式）判定。
 *
 * ## 为什么只按"窗口宽度"判
 *
 * 需求里的六种情形其实是**同一把尺子**：
 * 手机 / 折叠屏合上 / 窄直板竖持 —— 窗口窄 → 手机界面；
 * 平板 / 折叠屏展开 / 宽屏横持 —— 窗口宽 → 平板界面。
 * 所以自动档的判据只有一个：**窗口宽度是否达到断点**（平板/桌面生态通行的
 * 600vp，与系统 sm/md 断点一致）。设备类型（deviceInfo.deviceType）只写日志、
 * 不参与判定 —— 折叠屏展开/合上、手机横竖的"形态"都如实反映在窗口尺寸上，
 * 而 deviceType 一个都不变。
 *
 * ## 实时性
 *
 * 判定只读 `ImmersiveWindow.KEY_W / KEY_H`（vp）——这两个值由
 * `windowSizeChange` / `avoidAreaChange` 实时维护，设备一转、窗口一改，
 * 所有用 `@StorageProp` 订阅它的页面就会重排（旋转动画由系统负责）。
 * 因此**不要在静态函数里直接读 AppStorage**：那不会建立 UI 依赖，
 * 窗口变化时界面不会刷新。调用方把 `this.winW` 当参数传进来（见各页面）。
 */
export class DisplayMode {
  /** 自动（按窗口宽度判定） */
  static readonly AUTO: number = 0;
  /** 强制手机界面 */
  static readonly PHONE: number = 1;
  /** 强制平板界面 */
  static readonly PAD: number = 2;
}

export class DeviceForm {
  /** 宽屏断点（vp）：窗口宽 ≥ 它 → 平板界面 */
  static readonly PAD_BREAKPOINT: number = 600;

  /** 平板界面是否生效（把用户选择的模式收口成一句话） */
  static isPad(winW: number, mode: number): boolean {
    if (mode === DisplayMode.PHONE) {
      return false;
    }
    if (mode === DisplayMode.PAD) {
      return true;
    }
    // 自动：窗口尚未测量（=0）时按窄屏处理，测到宽窗自然切过去
    return winW >= DeviceForm.PAD_BREAKPOINT;
  }

  /** 横屏（宽 > 高）；只在平板界面下有多栏横屏布局的意义 */
  static isLandscape(w: number, h: number): boolean {
    return w > 0 && h > 0 && w > h;
  }

  /**
   * 平板界面的内容放大系数（1 ~ 1.4），手机/窄窗恒为 1。
   *
   * 竖屏平板上"同排版"的列表（排行行、书架行）拿它放大封面与字号：
   * 800vp 宽的屏上还按手机的 56vp 封面排，内容会显得又小又空；
   * 但线性放到 2 倍又会"过大"——所以随屏宽缓涨并封顶 1.4。
   */
  static contentScale(winW: number, mode: number): number {
    if (!DeviceForm.isPad(winW, mode)) {
      return 1;
    }
    const s: number = winW / DeviceForm.PAD_BREAKPOINT;
    if (!isFinite(s) || s < 1) {
      return 1;
    }
    return s > 1.4 ? 1.4 : s;
  }

  /**
   * 网格列数：找**最少**的列数使单列宽 ≤ `maxCover`（手机 360vp 下结果恒为 3，
   * 与历史版式完全一致；屏越宽列越多，封面在合理区间内小幅放大）。
   */
  static gridCols(availW: number, gap: number, maxCover: number, minCols: number, maxCols: number): number {
    if (!isFinite(availW) || availW <= 0 || !isFinite(gap) || gap < 0) {
      return minCols;
    }
    for (let n = minCols; n <= maxCols; n++) {
      const w: number = (availW - (n - 1) * gap) / n;
      if (w <= maxCover) {
        return n;
      }
    }
    return maxCols;
  }

  /** 由列数生成网格模板串：`'1fr 1fr …'` */
  static colTemplate(cols: number): string {
    let t: string = '1fr';
    for (let i = 1; i < cols; i++) {
      t += ' 1fr';
    }
    return t;
  }

  /**
   * 平板横屏双栏布局的侧栏宽度（首页左轮播 / 搜索左栏），
   * 约占屏宽 36%，钳制在 [300, 460]。
   */
  static sideWidth(winW: number): number {
    const w: number = winW * 0.36;
    if (!isFinite(w) || w < 300) {
      return 300;
    }
    return w > 460 ? 460 : w;
  }
}
