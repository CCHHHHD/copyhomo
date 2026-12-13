import { Api, One } from '../api/CopyApi';
import { Mhg } from '../api/MhgApi';
import { image } from '@kit.ImageKit';
import { common } from '@kit.AbilityKit';
import { promptAction } from '@kit.ArkUI';
import { Chapter, ChapterList, ChapterPages } from '../model/Models';
import { AppSettings, LocalLibrary, LocalRecord, SrProgress } from '../state/Store';
import { Downloads, DownloadRecord } from '../state/Downloads';
import { Bookmark, Bookmarks } from '../state/Bookmarks';
import { SrLibrary } from '../state/SrLibrary';
import { BaseSource } from '../state/Sources';
import { Ui, Icons } from '../common/Ui';
import { Logger } from '../common/Logger';
import { ImmersiveWindow } from '../common/ImmersiveWindow';
import { DeviceForm } from '../common/DeviceForm';
import { ReaderParam, Routes } from '../navigation/Routes';
import { LoadingView, ErrorView, EmptyView } from '../components/StateViews';
import { CommentList } from '../components/CommentList';
import { ReaderZoomPage, ImageLoadedEvent } from '../components/ReaderZoomPage';
import { SpreadBook, SPREAD_BLANK } from '../components/SpreadBook';
import { FilterChip } from '../components/FilterChip';
import { BookmarkSheet } from '../components/BookmarkDialog';
import { ContentFilter } from '../logic/ContentFilter';
import { Album, AlbumResult } from '../logic/Album';
import { Diagnostics } from '../common/Diagnostics';
import { RotateHintButton } from '../components/RotateHint';

const TAG: string = 'Reader';

/**
 * "回到前台"令牌的 AppStorage 键：`EntryAbility.onForeground` 写、阅读页 `@StorageProp` 读。
 * 阅读页没有 `onPageShow`/`onHidden` 之类可用的重入点（全工程只有 UIAbility 的
 * `onForeground`），"放后台再进 → 有页转圈、缩不动"只能靠这个令牌传进来（见 `onFgTick`）。
 */
const FG_TICK_KEY: string = 'cmhFgTick';

// ── 竖排"整表缩放"参数（与 `ReaderZoomPage` 的页内缩放取同值，保持手感一致）──
/** 双击放大到的倍数 */
const ZS_DOUBLE: number = 2.4;
/** 捏合上限 */
const ZS_MAX: number = 5;
/** 捏合松手时低于该值视为"回原状"，吸附回去 */
const ZS_SNAP: number = 1.06;
/** 判定"处于缩放态"的阈值（浮点比较留余量） */
const ZS_EPS: number = 1.001;
/** 双击 / 吸附回弹的动画时长（ms） */
const ZS_MS: number = 220;

/**
 * 往后预取多少页（用户要的"往后 5 次翻页"）。
 *
 * ★ 取 5 是有依据的：竖排一屏大致就是一页，横排一次翻一页 —— 5 页足够
 *   覆盖"手快连翻"的那一段，又不会一次抢十几张把带宽占满。
 *   用户明确点名了这个数（"预加载往后 5 次翻页的内容"），别随手改。
 */
const PRELOAD_AHEAD: number = 5;

// 注：`ImageLoadedEvent`（Image.onComplete 的匿名对象字面量类型）随
// "可缩放页面"一起挪到了 `components/ReaderZoomPage.ets`，从那里 import。

/** 图片 URL 数据源（LazyForEach 需要一个 IDataSource，不能直接喂数组） */
class UrlSource extends BaseSource<string> {
  /** 每页的 高/宽；0 = 还没量出来（用一屏占位） */
  private ratios: Array<number> = [];
  /** 每页是否已经成功量出过比例。`onComplete` 会对同一页重复回调（见 `markDone`），
   *  靠它去重，"已就绪 N/总页数"才不会虚高。 */
  private done: Array<boolean> = [];
  /** 每页是否加载失败。失败必须给出可点的重试 —— 否则图床抽风时用户只能对着转圈 */
  private failed: Array<boolean> = [];
  /** 每页的重试次数：变一次，URL 就变一次，图片框架才会真的重新发请求 */
  private tries: Array<number> = [];
  /** 每页当前这一轮是否已经布防过超时（防止重建时反复起计时器） */
  private armed: Array<boolean> = [];
  /**
   * 数据索引 → 渲染位置（视图序）的换算，由 ReaderPage 注入（默认恒等）。
   *
   * ★ 必须换算：`LazyForEach.onDataChange(index)` 的语义是"**位置** index 的数据变了"，
   *   而 mode 2（右滑）下渲染位置与数据索引是**反转**的 —— 直接传数据索引，通知会
   *   落在错误的条目上，真正该重建的那一条永远收不到通知。
   *   症状就是"图已显示、转圈还在"且**时好时坏**（大部分时候靠 `loaded` 的 @State
   *   变化触发整体 diff 兜住了，一旦某个完成事件没让 diff 命中该条，就卡住）。
   */
  private viewOf: (d: number) => number = (d: number) => {
    return d;
  };

  /** 注入换算函数（ReaderPage 在每个章节载入后调用；闭包动态读当前 mode） */
  setViewMapper(f: (d: number) => number): void {
    this.viewOf = f;
  }

  /**
   * 旁路监听：任何"某页状态变了"的通知都会额外回调这里（参数 = 数据索引）。
   * 双页跨页模式用它把更新转发给 `SpreadSource` —— 那张表的条目是两页合成的，
   * "视图位置"的语义不同，需要单独的换算（见 `SpreadSource.notifyPage`）。
   */
  private peer: ((d: number) => void) | undefined = undefined;

  setPeer(f: ((d: number) => void) | undefined): void {
    this.peer = f;
  }

  /** 以"渲染位置"语义发通知（见 `viewOf` 的说明） */
  private notifyView(d: number): void {
    let v: number = d;
    try {
      v = this.viewOf(d);
    } catch (e) {
      v = d;
    }
    this.notifyChange(v);
    if (this.peer !== undefined) {
      this.peer(d);
    }
  }

  reload(list: Array<string>): void {
    this.ratios = [];
    this.done = [];
    this.failed = [];
    this.tries = [];
    this.armed = [];
    for (let i = 0; i < list.length; i++) {
      this.ratios.push(0);
      this.done.push(false);
      this.failed.push(false);
      this.tries.push(0);
      this.armed.push(false);
    }
    super.reload(list);
  }

  /**
   * 换掉某一页的地址。
   *
   * ★ 其他图源的页是 `file://`，补抓成功后会落到**另一个文件名**（`N.f123.jpg`）：
   *   地址变了这一条才会重建、`Image` 才会真的重新读文件。
   *   同一个 `file://` 地址重试是无效的（系统加载器会记住"这个路径打不开"）。
   */
  setUrl(i: number, url: string): void {
    if (i < 0 || i >= this.items.length || this.items[i] === url) {
      return;
    }
    this.items[i] = url;
    this.notifyView(i);
  }

  /**
   * 布防超时兜底，每个 try 只布一次；返回 true 表示调用方需要起计时器。
   *
   * ★ 为什么不能只等 `onError`：真机实测（直连图床）图片框架会**长时间挂着**，
   *   95 秒既没有 `onComplete` 也没有 `onError`，页面就一直停在「正在加载图片…」。
   *   没有时间兜底，用户永远等不到重试按钮。
   */
  armWatch(i: number): boolean {
    if (i < 0 || i >= this.armed.length || this.armed[i]) {
      return false;
    }
    this.armed[i] = true;
    return true;
  }

  isFailed(i: number): boolean {
    if (i < 0 || i >= this.failed.length) {
      return false;
    }
    return this.failed[i];
  }

  tryOf(i: number): number {
    if (i < 0 || i >= this.tries.length) {
      return 0;
    }
    return this.tries[i];
  }

  /**
   * 记一次失败并让该条重画。
   * `failed[i]` 已经为真就直接返回：key 里带了失败位，重画会重建节点并**再发一次**请求，
   * 不设这道闸就会变成"失败 → 换 key → 重建 → 再失败"的空转。
   */
  markFailed(i: number): void {
    if (i < 0 || i >= this.failed.length || this.failed[i]) {
      return;
    }
    this.failed[i] = true;
    this.armed[i] = true;
    this.notifyView(i);
  }

  /** 手动重试：次数 +1（URL 随之变化）、清掉失败位并重新布防，再让该条重画 */
  retry(i: number): void {
    if (i < 0 || i >= this.tries.length) {
      return;
    }
    this.tries[i] = this.tries[i] + 1;
    this.failed[i] = false;
    this.armed[i] = false;
    this.notifyView(i);
  }

  /** 真正交给 `Image` 的地址；重试过的加一个查询参数，绕开失败结果的缓存 */
  urlOf(url: string, i: number): string {
    // ★ 本地文件（离线下载的图）不加任何参数：`file://…?r=1` 会被当成
    //   另一个路径，系统图片加载器直接失败
    if (url.startsWith('file://')) {
      return url;
    }
    const t: number = this.tryOf(i);
    if (t <= 0) {
      return url;
    }
    return url.indexOf('?') < 0 ? `${url}?r=${t}` : `${url}&r=${t}`;
  }

  ratioOf(i: number): number {
    if (i < 0 || i >= this.ratios.length) {
      return 0;
    }
    return this.ratios[i];
  }

  /**
   * 记住"这一页量成功过"，返回是否是**第一次**。
   *
   * 真机日志实测：同一页的 `onComplete` 会回调两次以上（首次完成后再隔 ~90ms 又来一次）——
   * 因为首次量出比例后 `setRatio()` 会 `notifyChange()` 建新节点、图从缓存里又走一遍
   * 加载-解码-完成。计数不去重的话"27/19"这种数字就会出现在日志里。
   */
  markDone(i: number): boolean {
    if (i < 0 || i >= this.done.length) {
      return false;
    }
    if (this.done[i]) {
      return false;
    }
    this.done[i] = true;
    // ★ 首次置位必须主动通知界面：「转圈」的判据已改为"完成位"（见 `vLoading`），
    //   而 dataSource 通知是条目重建 / 属性重判的唯一入口 —— 只置位不通知，
    //   界面会停在旧状态（图已显示、圈还在，就是这个断链）。
    this.notifyView(i);
    return true;
  }

  /**
   * 这一页是否已经**成功加载过**。
   * 与"比例是否量出"解耦：`onComplete` 的回调 event 是**可选**参数，
   * 部分时序下不带图片宽高 —— 加载完成的事实不能依赖比例（见 `vLoading`）。
   */
  isDone(i: number): boolean {
    if (i < 0 || i >= this.done.length) {
      return false;
    }
    return this.done[i];
  }

  /** 已经量出真实比例的页数（与显示无关，只用于日志/诊断） */
  doneCount(): number {
    let n: number = 0;
    for (let i = 0; i < this.done.length; i++) {
      if (this.done[i]) {
        n++;
      }
    }
    return n;
  }

  /**
   * 记住某一页的宽高比。
   *
   * ★ `LazyForEach` 只会按 key 缓存节点，`@State` 变化**不会**让已有条目重建，
   *   所以这里除了存值还要 `notifyChange(i)`，并且 key 里带上比例
   *   （见 `scrollMode()`）—— 两者缺一，图片都只会继续按一屏占位显示。
   *   `ratios[i] > 0` 时直接返回，避免"重建 → onComplete → 再重建"的死循环。
   */
  setRatio(i: number, r: number): void {
    if (i < 0 || i >= this.ratios.length || this.ratios[i] > 0 || r <= 0) {
      return;
    }
    this.ratios[i] = r;
    // 量出比例就说明这次是真的出来了，失败态要收回，否则重试按钮会盖在图上面
    this.failed[i] = false;
    this.notifyView(i);
  }
}

/**
 * 双页跨页数据源（平板横屏的横向阅读）。
 *
 * `totalCount` = 跨页数（ceil(页数 / 2)），每一条对应"一屏两页"；
 * 条目的渲染内容由 ReaderPage 从 `UrlSource` 现取，这里只负责两件事：
 * 1. 提供跨页数量与占位数据（`LazyForEach` 需要一个数据源）；
 * 2. 提供"数据页 → 跨页视图位置"的通知换算（mode 2 下视图整体反转，
 *    与单页版同一条约定——见 `ReaderPage.srcIndex` 的说明）。
 *
 * 页状态（完成/失败/重试）的变更是经 `UrlSource` 的 peer 旁路转发进来的。
 */
class SpreadSource extends BaseSource<string> {
  private n: number = 0;
  private mode: number = 1;
  /**
   * 虚拟页偏移（首页前插了空白占位页时为 1）。
   * 数据页 d 落在虚拟页 `d + pad` 上 → 所属跨页 `floor((d + pad) / 2)`。
   * 不带这一项时"某页加载完成"的通知会打到隔壁跨页上（转圈不消失）。
   */
  private pad: number = 0;

  /** 重建为 count 个跨页（list 仅为占位；渲染时由 ReaderPage 现取两页） */
  reloadSpreads(count: number, mode: number, pad: number = 0): void {
    this.n = count;
    this.mode = mode;
    this.pad = pad;
    const list: Array<string> = [];
    for (let i = 0; i < count; i++) {
      list.push(`${i}`);
    }
    super.reload(list);
  }

  setMode(mode: number): void {
    this.mode = mode;
  }

  /** 当前跨页表长度（横竖屏切换/插入空白页后据此判断要不要重建） */
  countOf(): number {
    return this.n;
  }

  /** 当前虚拟页偏移（与 `n` 一起用于判断"表是否还配得上现在的形态"） */
  padOf(): number {
    return this.pad;
  }

  /** 数据页 d 的状态变化 → 通知它所在的跨页条目（按视图位置换算） */
  notifyPage(d: number): void {
    const s: number = Math.floor((d + this.pad) / 2);
    if (s < 0 || s >= this.n) {
      return;
    }
    this.notifyChange(this.mode === 2 ? this.n - 1 - s : s);
  }

  /** 整体通知（模式切换 = 视图与跨页的对应关系整体变化 → 全表重建） */
  notifyAll(): void {
    for (let i = 0; i < this.listeners.length; i++) {
      this.listeners[i].onDataReloaded();
    }
  }
}

/**
 * 章节表的跨实例缓存。
 *
 * ★ 为什么需要：`goChapter()` 用 `stack.replacePath()` 换章节 —— 这是对的（连续翻章节
 *   不该把返回栈越堆越深），但代价是**阅读器组件会被重建**，`chapters` 随之清空。
 *   于是每翻一话都要重新拉一次 `limit=500` 的章节表（约 39 KB），连续阅读时
 *   网络请求直接翻倍。章节表在"同一部作品"内不会变，缓存一份就够。
 */
class ChapterCache {
  private static pathWord: string = '';
  private static list: Array<Chapter> = [];
  private static orderVer: number = -1;

  static get(pw: string): Array<Chapter> {
    // 排序设置改过 → 这份表作废：顺序变了，`list[i+1]`（下一话）会跳到隔壁话上
    if (pw !== ChapterCache.pathWord || ChapterCache.orderVer !== Mhg.orderVersion()) {
      return [];
    }
    return ChapterCache.list;
  }

  static put(pw: string, list: Array<Chapter>): void {
    ChapterCache.pathWord = pw;
    ChapterCache.list = list;
    ChapterCache.orderVer = Mhg.orderVersion();
  }
}

/**
 * 阅读器。
 *
 * ## 为什么章节顺序**直接照用** `contents` 数组
 *
 * fumiama 那套 `words` 页序置换属于**已下线的 COPY v2 布局**：
 * v1 的 `/api/v3/comic/{pw}/chapter/{uuid}` 响应里根本没有 `words` 字段，
 * 实测 61 个元素的文件名序号 `0001…0061` 严格连续递增 ——
 * 数组顺序就是显示顺序。**绝不能凭空造一个默认置换**，那会把顺序彻底打乱。
 *
 * ## 三种阅读模式（顶栏按钮三态循环，设置页同一份枚举）
 *
 * - 竖排连续（默认，0）：`List` + `LazyForEach`，图片**必须显式给高度**。
 *   ⚠️ 常见写法"只设 `width('100%')`、让高度按图片宽高比自适应"**在本工具链上不成立**：
 *   实测 `onComplete` 已经回调、图也解码成功，组件高度依然是 0，`Image` 节点
 *   甚至不出现在 `dumpLayout` 里 —— 整话塌成一串 8vp 的空 `ListItem`
 *   （现象：漫画页只有底色、还拖不动）。改为在 `onComplete` 里读出
 *   `height / width`，存进 `UrlSource.ratios`，再按窗口宽度算出像素高度。
 * - 左滑翻页（1）：`Swiper`，`loop(false)`，`index` 绑定到 `page`。
 * - 右滑翻页（2）：同一个 `Swiper`，但**视图顺序整体反转**（见 `srcIndex()`）——
 *   手指右滑（视图 index-1）等于"进入下一页"，即从右往左的阅读方向。
 *
 * ## 缩放（双指捏合 / 双击 / 缩放后双指拖动）
 *
 * 每页都是 `components/ReaderZoomPage`：手势与变换都封在那一层，
 * 本页只做三件事 ——
 * 1. 翻页时把 `resetToken` +1（所有页把缩放清回原状）；
 * 2. 汇总"是否有页面处于缩放态"（`zoomCount`），期间**暂停** `List` 滚动
 *    （`enableScrollInteraction`）与 `Swiper` 滑动（`disableSwipe`）——
 *    否则缩放后的双指拖动会连带翻页；
 * 3. 单击切工具栏的回调（原先挂在 `List`/`Swiper` 的 `onClick` 上，
 *    现在随手势一起挪进页面组件，双击缩放才不会被"点一下切一次工具栏"干扰）。
 */
@Component
export struct ReaderPage {
  param: ReaderParam = new ReaderParam();
  stack: NavPathStack = new NavPathStack();

  @StorageProp(ImmersiveWindow.KEY_TOP) topInset: number = 0;
  @StorageProp(ImmersiveWindow.KEY_BOTTOM) bottomInset: number = 0;
  @StorageProp(ImmersiveWindow.KEY_W) @Watch('onViewport') winWidth: number = 360;
  @StorageProp(ImmersiveWindow.KEY_H) @Watch('onViewport') winHeight: number = 640;
  /** 界面模式（0 自动 / 1 手机 / 2 平板）：决定横屏时是否启用双页跨页 */
  @StorageProp(AppSettings.KEY_DISPLAY_MODE) @Watch('onViewport') displayMode: number = 0;

  /** 1=loading 2=ok 3=error 4=empty 5=成人内容已屏蔽 */
  @State private state: number = 1;
  @State private blocked: boolean = false;
  @State private err: string = '';
  @State private pages: ChapterPages | undefined = undefined;
  @State private urls: UrlSource = new UrlSource();
  @State private page: number = 0;
  @State private total: number = 0;
  /** 工具栏显隐（点空白处切换） */
  @State private chrome: boolean = true;
  /**
   * 底部弹层是否显示。
   *
   * ★ 目录与吐槽**共用同一个 sheet**：一个组件上 `bindSheet` 只有一份
   *   （`common.d.ts:21649` 只有单个重载，属性是可覆盖的单值），挂两个只有后一个生效，
   *   所以这里用 `sheetKind` 切换内容，而不是挂两个 `bindSheet`。
   */
  @State private showSheet: boolean = false;
  /** 弹层内容：0=章节目录，1=本章吐槽，2=下载范围选择 */
  @State private sheetKind: number = 0;
  @State private chapters: Array<Chapter> = [];
  @State private loadingChapters: boolean = false;
  /** 0 竖排滚动 / 1 左滑翻页 / 2 右滑翻页（见 `AppSettings.KEY_READER_MODE`） */
  @State private mode: number = 0;
  /**
   * 横屏双页：「双书」插入的空白占位页（再点一次取消）。
   *
   * 只在 `isPadSpread()`（平板横屏 + 横向阅读）下参与映射 —— 竖排/单页没有
   * "跨页配对"这回事，插空白页毫无意义，所以 `padOff()` 在那些形态下恒为 0。
   */
  @State private blankHead: boolean = false;
  /** 横屏双页：「眼睛」控制的中缝书脊阴影显隐 */
  @State private spineShadow: boolean = true;
  @State private gap: number = 8;
  /** 正在保存到相册（防连点，也用来把按钮置灰） */
  @State private saving: boolean = false;
  /** 书签表版本：`Bookmarks` 一变就重绘（决定「书签」按钮是实心还是空心） */
  @StorageProp(Bookmarks.APP_KEY) bmVersion: number = 0;
  /** 书签面板（第二个 `bindSheet`，挂在内容层的 Stack 上） */
  @State private showBm: boolean = false;
  @State private bmPage: number = 1;
  @State private bmInitial: string = '';
  @State private bmEditing: boolean = false;
  /** 已成功/失败的图片数（图片加载是静默的，不打点就只能靠猜） */
  @State private loaded: number = 0;
  @State private failed: number = 0;
  /** 翻页计数：每次翻页 +1，驱动所有页面把缩放清回原状（`ReaderZoomPage.resetToken`） */
  @State private resetToken: number = 0;
  /**
   * 处于缩放态的页面数（>0 时暂停父容器的翻页/滚动）。
   *
   * ★ 用计数而不是布尔：页面被销毁（滚出 `cachedCount` / 换章节）时也会归还一次，
   *   漏加漏减表现为"翻页突然失灵"，计数 + 下限 0 兜底能把影响面压到最小。
   * ★ 仅**横排模式**在用（页内缩放）；竖排的整表缩放直接看 `zs`。
   */
  @State private zoomCount: number = 0;
  /** 竖排"整表缩放"：倍数（1 = 原始）—— 所有页一起放大，见 `scrollMode()` 的说明 */
  @State private zs: number = 1;
  /** 竖排"整表缩放"：水平平移（屏幕空间，vp） */
  @State private ztx: number = 0;
  /** 下载范围弹层（sheetKind=2）：起止章节在 `chapters` 里的下标 */
  @State private rangeFrom: number = 0;
  @State private rangeTo: number = 0;
  /** Select 的选项（章节表加载完构建一次，见 `ensureChapters`） */
  @State private chapterOptions: Array<SelectOption> = [];
  /**
   * 目录弹层里"已下载对勾"的刷新令牌。
   * 只有**目录开着**的时候才响应下载进度变化（平时不打扰阅读页主列表的渲染）——
   * 见 `onDownloads()`。
   */
  @State private dlTick: number = 0;
  /**
   * 跳页滑条正在拖到的页（数据序，-1 = 没在拖）。
   *
   * ★ 拖动过程中**只更新这个预览值**，一页都不加载；松手（`SliderChangeMode.End`）
   *   才真正跳一次（`scrollToIndex` / 改 `page`）。否则从第 1 页拖到第 200 页，
   *   中间经过的 199 页会被 `LazyForEach` 逐个建出来、逐个发图片请求 ——
   *   又卡又费流量（用户明确要求"只有松手了才开始加载"）。
   */
  /** 下载库版本（AppStorage）：下载/进度一变就 +1 */
  @StorageProp(Downloads.APP_KEY) @Watch('onDownloads') dlVersion: number = 0;
  /**
   * "回到前台"令牌（AppStorage）：`EntryAbility.onForeground` 每次 +1。
   * 阅读页没有自己的生命周期重入点，靠它来触发"本地页重新自查"（见 `onFgTick`）。
   */
  @StorageProp(FG_TICK_KEY) @Watch('onFgTick') fgTick: number = 0;
  /** 跳页滑条拖到的预览页（-1 = 没在拖；见 `jumpBar` / `jumpTo`） */
  @State private jumpAt: number = -1;
  /** 滑条是否正在被拖动（区分"用户拖动"与"程序化写 value"） */
  private sliding: boolean = false;

  private scroller: Scroller = new Scroller();
  /** 双页跨页数据源（平板横屏的横向阅读；见 `spreadMode()`） */
  private spreads: SpreadSource = new SpreadSource();
  private lastSave: number = 0;
  /** 已经加载过的话次。`goChapter()` 用的是 `replacePath`，同一个组件实例会被复用，
   *  `aboutToAppear` 不一定再触发 —— 靠这个字段 + `onShown` 判断"要不要重新拉图"。 */
  private loadedUuid: string = '';
  /** 本话计时起点（`load()` 里落值），用于打点"第 N 张图用了多久" */
  private loadT0: number = 0;
  /**
   * 本话是不是**从本地文件**读的（下载/超分产物）。
   * 章节表拿不到时，只有本地阅读才允许用"已下载章节"当目录兜底 ——
   * 见 `navList()`。在线读一话却跳到别的已下载话会很莫名。
   */
  private readingLocal: boolean = false;
  /** 竖排整表缩放：手势会话基线（手势开始时的快照） */
  private zs0: number = 1;
  private ztx0: number = 0;
  private zscroll0: number = 0;
  /** 捏合基线：识别成功那一刻的 e.scale（阈值期间比例已经动过，不清零就有首帧跳变） */
  private zpinchBase: number = 1;
  /** 拖动起点偏移（同理，消除识别阈值的首帧跳变） */
  private zpanBaseX: number = 0;
  private zpanBaseY: number = 0;
  /** 捏合进行中：这段时间拖动不参与（两套补偿公式会互相覆盖） */
  private zpinching: boolean = false;
  /** 组件已销毁（停止转圈巡检的 setTimeout 链） */
  private destroyed: boolean = false;
  /** 每页"连续处于转圈"的巡检拍数（数据序，×4 秒；见 `watchLoading`） */
  private stuckTicks: Array<number> = [];
  /**
   * 已构建过的页（数据序）。巡检只认这些页 —— 未构建的页 done=0 是**正常初始态**
   * （既没在加载、也没有转圈显示），首轮现场日志里"数据7卡 28 秒"就是这种噪声。
   */
  private built: Array<boolean> = [];
  /** 每页的自动救援次数（防无限重试；见 `watchLoading` 的救援分支） */
  private rescueCount: Array<number> = [];
  /**
   * 正在做"本地页自查"的页（数据序，防同一页并发开好几个 `ImageSource`）。
   * 见 `verifyLocal()`：超分/下载产物是 `file://`，换 URL 重载对它们无效，
   * 只能自己解码量一次来判定"这张图到底读不读得出来"。
   */
  private verifying: Array<boolean> = [];
  /** 正在补抓的页（数据序）：同一页连点重试只发一次请求（见 `fixLocal`） */
  private fixing: Array<boolean> = [];
  /** 已经自动补抓过一次的页（防"自动救援 → 补抓 → 又失败 → 再补"死循环） */
  private fixedOnce: Array<boolean> = [];
  /**
   * 上一次向数据层报过的页码（预取去重）。
   *
   * `-1` = 还没报过。巡检每 4 秒跑一轮，不记住就会每轮重排一次预取队列。
   */
  private warmAt: number = -1;

  aboutToAppear(): void {
    // ★ 进入阅读页即隐藏系统状态栏（时钟/电量/信号）与导航条：
    //   本工程全局走全屏布局 + 透明栏底色，光靠透明底色图标仍会压在漫画顶部。
    //   必须先冻结 insets 再隐藏，避免 avoidArea 归零引起工具栏布局跳动。
    ImmersiveWindow.setSuppressInsetSync(true);
    ImmersiveWindow.setBarsHidden(true);
    this.mode = AppSettings.readerMode();
    this.gap = AppSettings.readerGap();
    // 横屏双页的两个版式开关（落盘记住，见 AppSettings.KEY_BLANK_HEAD / KEY_SPINE_SHADOW）
    this.blankHead = AppSettings.blankHead();
    this.spineShadow = AppSettings.spineShadow();
    // 图片状态快照：纯诊断数据，只在「日志记录」开启时注册（关闭时零采集）
    if (Logger.isEnabled()) {
      Diagnostics.setReaderProbe(() => {
        return this.snapshotImages();
      });
    }
    // 转圈巡检：它是**救援功能**（当前页卡住 12 秒自动重试）的记账基础，与日志开关无关；
    // 其中"巡检日志"的输出由 Logger 总开关自动门卫（关着时只是一次函数调用+早退）。
    this.watchLoading();
    this.load();
  }

  aboutToDisappear(): void {
    this.destroyed = true;
    // ★ 离开阅读页恢复系统状态栏/导航条：否则回到书架、设置等页面顶部时钟电量没了，
    //   且那些页面的 topInset 还是靠 avoidArea 让位。先显示栏再解冻，重算一次 insets。
    ImmersiveWindow.setBarsHidden(false);
    ImmersiveWindow.setSuppressInsetSync(false);
    ImmersiveWindow.resyncInsets();
    // ★ 交存现场：用户"看到转圈 → 退出阅读页 → 去设置导出"是标准路径，
    //   关闭时若把快照抹掉，导出的报告永远是"未打开阅读页"。
    Diagnostics.keepReaderSnapshot(this.snapshotImages());
    Diagnostics.setReaderProbe(undefined);
    this.saveProgress(this.page, true);
  }

  /**
   * 转圈巡检（诊断用 + 自动救援）：每 4 秒检查一次当前页附近。
   *
   * 1. **诊断**：只报**已构建**（进过屏）的页 —— 未构建的页 done=0 是正常初始态，
   *    不是"转圈"（首轮现场日志里"数据7卡 28 秒"就是这种噪声）；
   * 2. **救援**：当前页附近已构建、却连续 ≥8/12 秒仍未完成 —— 真机现场抓到过
   *    `Image` 已渲染出帧、`onComplete` 却不回调的情况（图在转圈也在）。
   *    ★ 两条路必须分开（用户 m09385 的现场）：
   *    · **网络页**：`retry()` → tries+1 → URL 带 `?r=` → 强制重新加载（通常 1-2 秒出图）；
   *    · **本地页**（下载/超分产物，`file://`）：`UrlSource.urlOf()` 对 `file://` **不加任何参数**
   *      （加了会被系统加载器当成另一个路径直接失败），所以 `retry()` 换不掉 URL、重载打的还是
   *      同一份缓存 ⇒ 以前这条救援对超分页**完全是空操作**，"出图了还一直转圈、横排还被
   *      `loading` 挡住缩放、只能杀进程"就是这么来的。现在本地页改成 `verifyLocal()`
   *      自己量一次文件来定生死。
   */
  private watchLoading(): void {
    if (this.destroyed) {
      return;
    }
    if (this.state === 2 && this.total > 0) {
      const cur: number = this.page;
      const from: number = cur > 3 ? cur - 3 : 0;
      const to: number = Math.min(this.total - 1, cur + 3);
      const parts: Array<string> = [];
      for (let d = from; d <= to; d++) {
        const v: number = this.mode === 2 ? this.total - 1 - d : d;
        if (this.built[d] !== true) {
          this.stuckTicks[d] = 0;
          continue;
        }
        const prev: number = this.stuckTicks[d] === undefined ? 0 : this.stuckTicks[d];
        if (this.vLoading(v)) {
          this.stuckTicks[d] = prev + 1;
          parts.push(`数据${d + 1}页[${this.stuckTicks[d] * 4}s`
            + ` done=${this.urls.isDone(d) ? 1 : 0}`
            + ` failed=${this.urls.isFailed(d) ? 1 : 0}`
            + ` ratio=${this.urls.ratioOf(d).toFixed(2)}`
            + ` try=${this.urls.tryOf(d)}]`);
          // —— 救援：本地页 2 拍（8 秒）、网络页 3 拍（12 秒）还没完成 ——
          const url: string = this.vUrl(v);
          const local: boolean = url.startsWith('file://');
          const need: number = local ? 2 : 3;
          const rc: number = this.rescueCount[d] === undefined ? 0 : this.rescueCount[d];
          if (this.stuckTicks[d] >= need && rc < 3) {
            this.rescueCount[d] = rc + 1;
            this.stuckTicks[d] = 0;
            if (local) {
              Logger.w(TAG, `数据${d + 1}页 转圈 ${need * 4} 秒：本地文件换 URL 重载无效，改为自查文件`);
              this.verifyLocal(d, '转圈自查');
            } else {
              Logger.w(TAG, `数据${d + 1}页 转圈超过 ${need * 4} 秒，自动重试（第 ${rc + 1} 次）`);
              this.urls.retry(d);
            }
          }
        } else {
          this.stuckTicks[d] = 0;
        }
      }
      if (parts.length > 0) {
        Logger.w(TAG, `[巡检] 当前页${cur + 1} 附近转圈：${parts.join(' ')}`);
      }
      // 每拍都推进一次"往后 5 页"的预取窗口（内部自带去重，翻页停下后不会空转）
      this.warmAhead();
      this.healAhead();
    }
    setTimeout(() => {
      this.watchLoading();
    }, 4000);
  }

  /**
   * 告诉数据层"我看到第 p 页了，把后面 5 页备好"。
   *
   * ★ 这一步是"翻页不用等"的主力：浏览器按视口取图，我们按阅读进度取图。
   *   数据层会并发补窗口内的缺页，窗口内**失败过的页也会重试**（带退避）。
   *   同一页只喊一次 —— 巡检每 4 秒跑一轮，不去重就会变成每 4 秒重排一次队列。
   */
  private warmAhead(): void {
    if (this.destroyed || this.state !== 2 || this.total <= 0) {
      return;
    }
    if (!Mhg.isMhg(this.param.pathWord)) {
      return;
    }
    const p: number = this.page;
    if (this.warmAt === p) {
      return;
    }
    this.warmAt = p;
    Mhg.prefetch(this.param.pathWord, this.param.chapterUuid, p, PRELOAD_AHEAD);
  }

  /**
   * 窗口内"显示失败"的页自动救援（用户不用再按重试）。
   *
   * 两种情形分开处理：
   * 1. **后台已经补好了**（文件在）→ 换地址重载。这一步必须做：同一份
   *    `file://` 地址重载是无效的（系统加载器记住了"打不开"），只有地址变了
   *    那一条才会重建。文件是后台新落的，但路径没变，所以这里顺手加个
   *    "时间戳后缀"—— `urlOf()` 对 `file://` 会忽略参数，所以改用
   *    `fixPage` 的换名机制（见下）。
   * 2. **还没补好** → 走 `fixPage`（真去下，成功后给换过名的地址）。
   *
   * 两条都用页级退避，避免把同一页连着捶（那正是触发限流的原因）。
   */
  private healAhead(): void {
    if (this.destroyed || this.total <= 0 || !Mhg.isMhg(this.param.pathWord)) {
      return;
    }
    const from: number = this.page > 0 ? this.page - 1 : 0;
    let to: number = this.page + PRELOAD_AHEAD;
    if (to > this.total - 1) {
      to = this.total - 1;
    }
    for (let d = from; d <= to; d++) {
      if (this.urls.isDone(d) || this.fixing[d] === true) {
        continue;
      }
      // 失败态立刻救；"还在转圈"的页等它连续两拍（约 8 秒）没动静再救 ——
      // 图片框架自己跑得动的时候别去抢，抢了反而多下一次。
      const failed: boolean = this.urls.isFailed(d);
      const ticks: number = this.stuckTicks[d] === undefined ? 0 : this.stuckTicks[d];
      if (!failed && ticks < 2) {
        continue;
      }
      const rc: number = this.rescueCount[d] === undefined ? 0 : this.rescueCount[d];
      if (rc >= 6) {
        // 补过 6 次还不行：大概率是这一页的地址本身就取不到，别再空烧流量
        continue;
      }
      if (!Mhg.canRetry(this.param.pathWord, this.param.chapterUuid, d)) {
        continue;
      }
      this.rescueCount[d] = rc + 1;
      Mhg.markRetry(this.param.pathWord, this.param.chapterUuid, d, 6000 + rc * 4000);
      /*
       * ① 先看后台是不是**已经把它下好了**（只是文件名没变，Image 记住了失败）。
       *    这种情况本地复制一份换名就能显示，一张图都不用重下。
       */
      const adopted: string = Mhg.adoptPage(this.param.pathWord, this.param.chapterUuid, d);
      if (adopted.length > 0) {
        Logger.i(TAG, `窗口救援：第${d + 1}页（${failed ? '显示失败' : '迟迟没完成'}）本地已有，换地址重载`);
        this.urls.setUrl(d, adopted);
        this.urls.retry(d);
        continue;
      }
      /*
       * ② 本地确实没有（后台也还没补到）：真去补抓一次。退避递增，
       *    不会把同一页每 6 秒捶一遍。
       */
      Logger.i(TAG, `窗口救援：第${d + 1}页（${failed ? '显示失败' : `转圈 ${ticks * 4} 秒`}），自动补抓`);
      this.fixLocal(d, true);
    }
  }

  /**
   * 本地页自查：超分/下载产物是 `file://`，换 URL 重载对它们无效，只能**自己解码量一次**。
   *
   * ★ 用户 m09385 的现场：超分完点进去 / 放后台再进，有些页"图已经画出来了但圈还在转、
   *   横排还缩不了"（`ReaderZoomPage` 的手势门槛是 `if (this.loading || this.failed) return;`，
   *   而 `vLoading` 只看完成位），杀进程重进才好。根因是图片框架在恢复/命中缓存时**不再发
   *   `onComplete`**，而 `done[i]` 永远为假 ⇒ 圈不消失、缩放被挡。
   *   这里用 `ImageSource.getImageInfo()` 证明"这个文件确实读得出来"，于是补上完成位：
   *   圈消失、缩放手势解锁、`已就绪` 计数正确 —— 全部集中在这一处。
   *   连文件都打不开才按失败处理（给出"点击重试"，与网络失败一致）。
   */
  private verifyLocal(d: number, why: string): void {
    if (this.destroyed || d < 0 || d >= this.total) {
      return;
    }
    if (this.urls.isDone(d) || this.urls.isFailed(d)) {
      return;
    }
    if (this.verifying[d] === true) {
      return;
    }
    const v: number = this.mode === 2 ? this.total - 1 - d : d;
    const url: string = this.vUrl(v);
    if (!url.startsWith('file://')) {
      return;
    }
    this.verifying[d] = true;
    // ★ `image.createImageSource()` 只吃**应用沙箱路径**，不吃 `file://` 前缀
    //   （SDK 声明原话："Currently, only the application sandbox path is supported"），
    //   而 `Image()` 组件要的是 `file://` + 沙箱路径 —— 所以这里必须把前缀摘掉。
    const path: string = url.substring('file://'.length);
    let w: number = 0;
    let h: number = 0;
    let ok: boolean = false;
    let why2: string = '';
    let src: image.ImageSource | undefined = undefined;
    try {
      src = image.createImageSource(path);
      if (src === undefined) {
        why2 = 'createImageSource 返回空';
      } else {
        const info: image.ImageInfo = src.getImageInfoSync();
        w = info.size.width;
        h = info.size.height;
        ok = w > 0 && h > 0;
        why2 = ok ? '' : `图片信息里宽高为 ${w}x${h}`;
      }
    } catch (err) {
      why2 = Logger.errText(err as ESObject);
    }
    if (src !== undefined) {
      src.release();
    }
    this.verifying[d] = false;
    if (this.destroyed) {
      return;
    }
    if (ok) {
      this.urls.setRatio(d, h / w);
      this.urls.markDone(d);
      this.loaded = this.urls.doneCount();
      Logger.w(TAG, `第${d + 1}张 ${why}：本地文件可读（${w}x${h}），按就绪处理`);
    } else {
      Logger.w(TAG, `第${d + 1}张 ${why}：读不到图片信息（${why2}），按失败处理`);
      this.urls.markFailed(d);
      /*
       * 其他图源的页是落到本地的：读不到 = **那一页没下下来**（后台补齐失败/被限速）。
       * 自动补抓一次 —— 用户不必自己发现并点重试；补到了地址会换、图会直接出来。
       */
      if (Mhg.isMhg(this.param.pathWord) && this.fixedOnce[d] !== true) {
        this.fixedOnce[d] = true;
        this.fixLocal(d, true);
      }
    }
  }

  /**
   * 回到前台后再验一遍（`EntryAbility.onForeground` 会 +1 这个令牌）。
   *
   * ★ 为什么需要：切后台/回前台时图片框架会重建渲染节点，真机上出现过"图重新画出来了、
   *   `onComplete` 不再回调"（用户 m09385：放后台再进就有页转圈、还缩不了）。
   *   而阅读页**没有** `onPageShow` 之类的生命周期重入点（全工程只有 `EntryAbility`
   *   的 `onForeground`），所以只能靠这个令牌把"我回来了"传进阅读页。
   *   延后 1.5 秒再查：先让框架把手上的活干完，免得把正常加载误判成卡住。
   */
  private onFgTick(): void {
    // ★ 系统切后台/回前台时可能自行恢复状态栏，这里幂等重压一次隐藏（内部有守卫，
    //   已隐藏时是空操作）。放在 state 早退之前，保证 loading/_error 态也不会露出时钟电量。
    //   组件已销毁（用户已退出阅读页）时不能压 —— 否则把刚恢复的状态栏又藏了。
    if (!this.destroyed) {
      ImmersiveWindow.setBarsHidden(true);
    }
    if (this.destroyed || this.state !== 2) {
      return;
    }
    setTimeout(() => {
      if (this.destroyed || this.state !== 2) {
        return;
      }
      for (let d = 0; d < this.total; d++) {
        const v: number = this.mode === 2 ? this.total - 1 - d : d;
        if (this.built[d] === true && this.vLoading(v)) {
          this.verifyLocal(d, '回前台后仍在转圈');
        }
      }
    }, 1500);
  }

  /** 诊断导出用：逐页图片状态（**数据序**：摘要 + 明细，一行一页） */
  private snapshotImages(): string {
    const lines: Array<string> = [];
    lines.push(`章节: ${this.param.chapterName}（${this.param.comicName}）`);
    lines.push(`模式: ${this.mode}  状态: ${this.state}  总页: ${this.total}`
      + `  已就绪: ${this.loaded}  失败: ${this.failed}  当前页: ${this.page + 1}`);
    // 摘要：还在转圈的页（数据序，一眼见重点）
    const spin: Array<string> = [];
    for (let d = 0; d < this.total; d++) {
      const v: number = this.mode === 2 ? this.total - 1 - d : d;
      if (this.vLoading(v)) {
        spin.push(`${d + 1}`);
      }
    }
    lines.push(`转圈中的数据页（共 ${spin.length} 页）: ${spin.length > 0 ? spin.join(',') : '无'}`);
    // 明细（数据序；首版按视图序输出 + 截断 60 行，恰好把第 1 页藏掉了，这次不会）
    lines.push('数据页 | loading done failed ratio try');
    const cap: number = this.total > 150 ? 150 : this.total;
    for (let d = 0; d < cap; d++) {
      const v: number = this.mode === 2 ? this.total - 1 - d : d;
      lines.push(`${d + 1} | ${this.vLoading(v) ? 1 : 0}`
        + ` ${this.urls.isDone(d) ? 1 : 0} ${this.urls.isFailed(d) ? 1 : 0}`
        + ` ${this.urls.ratioOf(d).toFixed(3)} ${this.urls.tryOf(d)}`);
    }
    if (this.total > cap) {
      lines.push(`（明细仅前 ${cap} 页）`);
    }
    return lines.join('\n');
  }

  /**
   * 顶栏「重载本章」：清其他图源本地缓存并重跑一次 `load()`。
   *
   * 页数被识别成 1 页、或缓存串了别的漫画时，这是用户的自救入口 ——
   * 比"卸载重装 / 清全站缓存"精确得多，只动当前这一话。
   */
  private reloadMhgChapter(): void {
    const doing: string = this.reloading ? '正在重载本章，请稍候' : '正在重载本章…';
    promptAction.showToast({ message: doing, duration: 1500 });
    if (this.reloading) {
      return;
    }
    this.reloading = true;
    Mhg.reloadChapter(this.param.pathWord, this.param.chapterUuid);
    // 下载目录里那份（如果有）也要清 —— 否则 load() 会优先命中本地旧图，
    // 串台的那份就永远换不掉。
    Downloads.remove(this.param.chapterUuid);
    this.load().then(() => {
      this.reloading = false;
      promptAction.showToast({ message: `本章已重新加载（${this.total} 页）`, duration: 1800 });
    }).catch(() => {
      this.reloading = false;
      promptAction.showToast({ message: '重载失败，请稍后再试', duration: 1800 });
    });
  }

  @State private reloading: boolean = false;

  private async load(): Promise<void> {
    this.loadedUuid = this.param.chapterUuid;
    this.state = 1;
    // 内容过滤：已知成人作品（详情页确认过并落盘）—— 一个图片请求都不发。
    // 阅读器是"真正会看到画面"的地方，这道闸必须比列表更早、更硬。
    // ★ 去掉了"标题命中词表"这一道：子串匹配会误伤正常作品（"高中出道"含"中出"），
    //   而阅读器的入口（详情页 / 书架 / 下载页）都已被上游的硬信号筛过一遍，
    //   详情页还有站点 `restrict` 硬判据兜底 —— 这里保留"已落盘的成人记录"就够了。
    if (ContentFilter.isBlocked(this.param.pathWord)) {
      this.blocked = true;
      this.state = 5;
      Logger.i(TAG, `成人内容已拦截：${this.param.pathWord}`);
      return;
    }
    // ★★ 离线优先：**先查本地**，命中了就直接渲染 —— 断网也能看。
    //    （旧实现把本地检查放在章节接口**成功之后**：断网时接口先失败、
    //     整个 load 直接报错返回，本地文件根本没机会被用上 ——
    //     这就是"明明下载了、断网却还是走在线阅读"的根因。）
    const local: Array<string> | undefined = Downloads.localPages(this.param.pathWord,
      this.param.chapterUuid, this.param.sr);
    if (local !== undefined && local.length > 0) {
      this.readingLocal = true;
      const lp: ChapterPages = new ChapterPages();
      lp.comicName = this.param.comicName;
      lp.chapterName = this.param.chapterName;
      lp.urls = local;
      this.applyLoaded(lp, local);
      Logger.i(TAG, `章节就绪（本地离线）${this.param.chapterUuid}：${local.length} 页`);
      // 网络退居"后台刷新元信息"（漫画名/章节名等），拿不到也无所谓
      Api.chapterPages(this.param.pathWord, this.param.chapterUuid).then((g: One<ChapterPages>) => {
        const fresh: ChapterPages | undefined = g.value;
        if (fresh !== undefined && this.loadedUuid === this.param.chapterUuid) {
          this.pages = fresh;
        }
      });
      return;
    }

    const got: One<ChapterPages> = await Api.chapterPages(this.param.pathWord, this.param.chapterUuid);
    const p: ChapterPages | undefined = got.value;
    if (p === undefined) {
      this.state = 3;
      // 服务端原话优先（例如"該作品已下架或已合併入其他同系列作品"）
      this.err = got.fail.length > 0 ? got.fail : '章节接口没有返回可用数据';
      return;
    }
    if (p.urls.length === 0) {
      this.state = 4;
      return;
    }
    this.readingLocal = false;
    this.applyLoaded(p, p.urls.slice());
    Logger.i(TAG, `章节就绪 ${this.param.chapterUuid}：${this.total} 页`);
  }

  /** 章节数据就绪后的公共落地（本地离线 / 网络两条路径共用） */
  private applyLoaded(p: ChapterPages, urls: Array<string>): void {
    this.pages = p;
    this.urls.reload(urls);
    // ★ 注入"数据索引 → 渲染位置"的换算：mode 2 下两者反转，数据源的通知必须按
    //   渲染位置发，否则完成事件会通知到错误的条目上（"图已显示、转圈还在"的根因）。
    //   闭包动态读 this.mode / this.total —— 切模式、换章节都自动跟进。
    this.urls.setViewMapper((d: number) => {
      return this.mode === 2 ? this.total - 1 - d : d;
    });
    // 双页跨页表的旁路：页状态一变就转发给跨页条目（见 `notifySpread`）
    this.urls.setPeer((d: number) => {
      this.notifySpread(d);
    });
    this.total = urls.length;
    // 双页跨页表重建（跨页数随页数变化；竖屏/手机下也先备好，旋转进横屏直接用）
    this.spreads.setMode(this.mode);
    this.spreads.reloadSpreads(this.spreadCount(), this.mode, this.padOff());
    this.loaded = 0;
    this.failed = 0;
    // 新一话：末页提示的"已提示过"要重置，否则下一话到底时不再提示
    this.endHinted = false;
    // 新一话：所有页面都会重建，把缩放态计数一并归零（同 setPageMode 的兜底）；
    // 竖排整表缩放也复位（上一话放大着翻到下一话，不该带着放大态进来）
    this.zoomCount = 0;
    this.zoomReset();
    // 巡检/救援的记账与新一话对齐（数据序）——不重置的话上一话的"已构建/救援次数"会串台
    this.stuckTicks = [];
    this.built = [];
    this.rescueCount = [];
    this.fixing = [];
    this.fixedOnce = [];
    this.verifying = [];
    // 预取窗口按"话"记账：换话必须清掉，否则 `warmAt` 命中同一页码就再也不预取了
    this.warmAt = -1;
    // 从本地进度恢复"上次读到第几页"（仅当仍是同一话）
    // 超分版读自己的那张进度表（与原版互不干涉）
    let start: number = 0;
    const rec: LocalRecord | undefined = this.param.sr
      ? SrProgress.of(this.param.pathWord) : LocalLibrary.progressOf(this.param.pathWord);
    if (!this.param.fromStart && this.param.page > 0) {
      // 书签跳转：明确指定了页码，优先于"上次读到哪"
      start = Math.min(this.param.page - 1, this.total - 1);
    } else if (!this.param.fromStart && rec !== undefined
      && rec.chapterUuid === this.param.chapterUuid && rec.page > 1) {
      start = Math.min(rec.page - 1, this.total - 1);
    }
    this.page = start;
    if (start > 0) {
      // 同 `jumpTo`：平滑滚动会把沿途每一页都建出来（"继续阅读"停在第 150 页时
      // 一次就拉 150 页的图），必须是瞬时定位
      this.scroller.scrollToIndex(start, false);
    }
    this.state = 2;
    // 开卷就把"当前位置往后 5 页"排进预取窗口：翻第一下时图已经在本地了
    this.warmAhead();
    // 图片耗时计时起点：用来量"图到底慢在哪一段"（网络路径 / 解码）。
    // 判据是首图 & 第三张的用时 —— 走代理实测每张约 1s（296KB webp），
    // 直连则是读超时，所以这三个数字就是网络路径的直接证据。
    this.loadT0 = Date.now();
    this.saveProgress(this.page);
    // ★ 章节表必须在这里就拉：上一话/下一话按钮靠 `indexOf()` 定位，
    //   而 `chapters` 原先只在 `ensureChapters()` 里赋值、后者又只被横向模式的
    //   `onChange` 和"目录"按钮触发 —— 默认的竖排模式从没加载过章节表，
    //   于是 `indexOf()` 永远 -1，两个按钮只会弹"没有上一话/下一话"。
    //   这里不 await：图已经出来了，章节表慢一点不影响阅读。
    this.ensureChapters();
  }

  /**
   * 进度落盘（节流：最快 2 秒一次，避免每滚一页都写一次 preferences）。
   *
   * @param force 跳过节流 —— 退出阅读页、切换话次这类"最后一次"必须立即写，
   *              否则停在节流窗口里的那一页会丢（回到下载页就看不到"继续阅读"）。
   */
  private saveProgress(p: number, force: boolean = false): void {
    if (this.blocked) {
      return; // 被过滤的作品不写本地历史，否则它会以"书名"的形式留在书架上
    }
    const now: number = Date.now();
    if (!force && now - this.lastSave < 2000) {
      return;
    }
    this.lastSave = now;
    const name: string = this.pages !== undefined && this.pages.comicName.length > 0
      ? this.pages.comicName : this.param.comicName;
    const cname: string = this.pages !== undefined && this.pages.chapterName.length > 0
      ? this.pages.chapterName : this.param.chapterName;
    // ★ 超分版与原版共享 pathWord，但进度**分表**存：
    //   混进主历史会把书架上的原版记录改名成"XX-超分"（污染原版书架），
    //   完全不存又会让"超分栏目 → 继续阅读"永远从头开始。见 `SrProgress`。
    if (this.param.sr) {
      SrProgress.record(this.param.pathWord, this.param.chapterUuid, cname, p + 1);
      return;
    }
    LocalLibrary.recordRead(this.param.pathWord, name, this.param.cover,
      this.param.chapterUuid, cname, p + 1);
  }

  private async ensureChapters(): Promise<void> {
    if (this.chapters.length > 0 || this.loadingChapters) {
      return;
    }
    // 同一部作品先前已经拉过章节表（组件被 replacePath 重建过）→ 直接用缓存，不再发请求
    const cached: Array<Chapter> = ChapterCache.get(this.param.pathWord);
    if (cached.length > 0) {
      this.chapters = cached;
      this.buildChapterOptions();
      return;
    }
    this.loadingChapters = true;
    try {
      const cl: ChapterList = await Api.chapters(this.param.pathWord, 'default', 0);
      this.chapters = cl.list;
      ChapterCache.put(this.param.pathWord, cl.list);
    } catch (err) {
      Logger.w(TAG, `章节列表加载失败：${Logger.errText(err as ESObject)}`);
    }
    this.loadingChapters = false;
    this.buildChapterOptions();
  }

  /** 构建"下载范围"下拉框的选项（章节表变化后调一次即可） */
  private buildChapterOptions(): void {
    const opts: Array<SelectOption> = [];
    for (let i = 0; i < this.chapters.length; i++) {
      const o: SelectOption = { value: this.chapters[i].name };
      opts.push(o);
    }
    this.chapterOptions = opts;
  }

  private indexOf(): number {
    return this.navIndexOf(this.navList());
  }

  /**
   * 当前可用的章节顺序表。
   *
   * 在线章节表优先；拿不到（断网 / 接口失败）时用**已下载完成的章节**兜底 ——
   * 下载目录本身就是一份离线目录，只有这样"无网连着看"才成立。
   */
  private navList(): Array<Chapter> {
    if (this.chapters.length > 0) {
      return this.chapters;
    }
    // 只有"当前这话本来就在本地"时才拿下载目录兜底（这才是离线阅读的场景）。
    // 在线读一话、只是章节表没取到时，跳到下一个**已下载**话反而莫名其妙，
    // 所以那种情况仍按"没有章节表"处理。
    return this.readingLocal ? this.offlineList() : [];
  }

  private navIndexOf(list: Array<Chapter>): number {
    for (let i = 0; i < list.length; i++) {
      if (list[i].uuid === this.param.chapterUuid) {
        return i;
      }
    }
    return -1;
  }

  /**
   * 离线章节表：本作已下载完成的章节，按站点章节序（`order`）排。
   * 老记录（1.2.1 之前下的）没有 `order`，退化为章节名自然序。
   */
  private offlineList(): Array<Chapter> {
    const raw: Array<DownloadRecord> = this.param.sr
      ? SrLibrary.itemsOf(this.param.pathWord)
      : Downloads.itemsOf(this.param.pathWord);
    const recs: Array<DownloadRecord> = [];
    for (let i = 0; i < raw.length; i++) {
      if (raw[i].status === Downloads.STATUS_DONE && raw[i].chapterUuid.length > 0) {
        recs.push(raw[i]);
      }
    }
    recs.sort((a: DownloadRecord, b: DownloadRecord) => {
      if (a.order >= 0 && b.order >= 0) {
        return a.order - b.order;
      }
      return this.natCmp(a.chapterName, b.chapterName);
    });
    const out: Array<Chapter> = [];
    for (let i = 0; i < recs.length; i++) {
      const c: Chapter = new Chapter();
      c.uuid = recs[i].chapterUuid;
      c.name = recs[i].chapterName;
      c.index = i;
      c.ordered = recs[i].order;
      out.push(c);
    }
    return out;
  }

  /** 自然序比较：数字段按数值比（"第2话" < "第10话"） */
  private natCmp(a: string, b: string): number {
    let i: number = 0;
    let j: number = 0;
    while (i < a.length && j < b.length) {
      const ca: number = a.charCodeAt(i);
      const cb: number = b.charCodeAt(j);
      const da: boolean = ca >= 48 && ca <= 57;
      const db: boolean = cb >= 48 && cb <= 57;
      if (da && db) {
        let na: number = 0;
        let nb: number = 0;
        while (i < a.length && a.charCodeAt(i) >= 48 && a.charCodeAt(i) <= 57) {
          na = na * 10 + (a.charCodeAt(i) - 48);
          i++;
        }
        while (j < b.length && b.charCodeAt(j) >= 48 && b.charCodeAt(j) <= 57) {
          nb = nb * 10 + (b.charCodeAt(j) - 48);
          j++;
        }
        if (na !== nb) {
          return na - nb;
        }
      } else {
        if (ca !== cb) {
          return ca - cb;
        }
        i++;
        j++;
      }
    }
    return (a.length - i) - (b.length - j);
  }

  private goChapter(c: Chapter): void {
    if (c.uuid === this.param.chapterUuid) {
      this.showSheet = false;
      return;
    }
    // 换话前把当前位置**强制**落盘：节流窗口内的最后一翻不能丢
    this.saveProgress(this.page, true);
    const p: ReaderParam = new ReaderParam();
    p.pathWord = this.param.pathWord;
    p.chapterUuid = c.uuid;
    p.chapterName = c.name;
    p.comicName = this.param.comicName;
    p.cover = this.param.cover;
    this.showSheet = false;
    // 用 replacePath：连续翻章节不应该把返回栈越堆越深，
    // 否则从第 1 话一路看到第 200 话，按一次返回只退一话。
    this.stack.replacePath({ name: Routes.READER, param: p });
  }

  private prev(): void {
    const list: Array<Chapter> = this.navList();
    const i: number = this.navIndexOf(list);
    if (i > 0) {
      this.goChapter(list[i - 1]);
      return;
    }
    if (i < 0 && this.chapters.length > 0) {
      // 在线表里也没有这一话（下架的旧话）：换离线表再定位一次
      const off: Array<Chapter> = this.offlineList();
      const j: number = this.navIndexOf(off);
      if (j > 0) {
        this.goChapter(off[j - 1]);
        return;
      }
    }
    this.toast($r('app.string.reader_last_chapter'));
  }

  private next(): void {
    const list: Array<Chapter> = this.navList();
    const i: number = this.navIndexOf(list);
    if (i >= 0 && i < list.length - 1) {
      this.goChapter(list[i + 1]);
      return;
    }
    if (i < 0 && this.chapters.length > 0) {
      const off: Array<Chapter> = this.offlineList();
      const j: number = this.navIndexOf(off);
      if (j >= 0 && j < off.length - 1) {
        this.goChapter(off[j + 1]);
        return;
      }
    }
    // 三种"没有下一话"要分开说，否则用户不知道该干什么：
    //   · 本地阅读 + 没有在线表 → 目录就是已下载的，末话之后是"还没下载"；
    //    · 在线阅读 + 没有在线表 → 是章节列表没取到（联网后重试）；
    //    · 有在线表 → 真的就是最后一话。
    if (this.chapters.length > 0) {
      this.toast($r('app.string.reader_no_next_chapter'));
    } else if (this.readingLocal) {
      this.toast($r('app.string.reader_next_not_downloaded'));
    } else {
      this.toast($r('app.string.reader_chapters_unavailable'));
    }
  }

  /** 图片还没量出宽高比时，先按"一屏"占位 —— 保证每一页都能滚、能拖 */
  private placeholderH(): number {
    return this.winHeight > 0 ? this.winHeight : 640;
  }

  // ------------------------------------------- 末页再滑一次 → 下一话
  //
  // 用 `onTouch` 而不是手势：`onTouch` 不参与手势竞争，Swiper 的原生翻页、
  // List 的滚动、缩放用的 PanGesture 都不会被抢走。
  // 三个判据缺一不可（否则会误跳）：
  //   1. **按下那一刻**已经在最后一页 / 最后一跨页 —— 这一条必须在 Down 时记，
  //      Up 时再判断的话，"从倒数第二页滑到末页"会被当成"再滑一次"；
  //   2. 抬起时的位移方向 = "往后翻"的方向，且够长（≥ 72vp）；
  //   3. 不在缩放态（那时拖动是在看画面细节）。
  private downX: number = 0;
  private downY: number = 0;
  private downAtEnd: boolean = false;
  /** 上一次触发的时间戳（防一次连滑弹好几个 toast / 连跳两话） */
  private edgeStamp: number = 0;
  /** 本话是否已经提示过"再滑一次看下一话"（每话只提示一次，别反复打扰） */
  private endHinted: boolean = false;

  /** 到末页时轻提示一次："再滑一次就进下一话"（没有下一话时不提示） */
  private hintEndOnce(): void {
    if (this.endHinted) {
      return;
    }
    this.endHinted = true;
    const list: Array<Chapter> = this.navList();
    const i: number = this.navIndexOf(list);
    if (i >= 0 && i < list.length - 1) {
      this.toast($r('app.string.reader_end_hint'));
    }
  }

  /** 是否已经处在"本话最后"（竖排要真的滚到底，横排看页/跨页序） */
  private atEndPage(): boolean {
    if (this.state !== 2 || this.total <= 0) {
      return false;
    }
    if (this.isPadSpread()) {
      return this.curSpread() >= this.spreadCount() - 1;
    }
    if (this.mode === 0) {
      return this.page >= this.total - 1 && this.scroller.isAtEnd();
    }
    return this.page >= this.total - 1;
  }

  private onReaderTouch(e: TouchEvent): void {
    if (e.type === TouchType.Down) {
      const t: TouchObject | undefined = e.touches.length > 0 ? e.touches[0] : undefined;
      if (t === undefined) {
        return;
      }
      this.downX = t.x;
      this.downY = t.y;
      // 双指（捏合/双指拖动）不参与"再滑一次"，否则松手会被误判成一次滑动
      this.downAtEnd = e.touches.length <= 1 && this.atEndPage()
        && this.zoomCount === 0 && this.zs <= ZS_EPS;
      return;
    }
    if (e.type !== TouchType.Up || !this.downAtEnd) {
      return;
    }
    this.downAtEnd = false;
    const t2: TouchObject | undefined = e.changedTouches.length > 0 ? e.changedTouches[0] : undefined;
    if (t2 === undefined) {
      return;
    }
    const dx: number = t2.x - this.downX;
    const dy: number = t2.y - this.downY;
    const EDGE: number = 72;
    let forward: number = 0;
    if (this.mode === 0) {
      // 竖排：往上拖（越过内容底）就是"继续往后看"
      forward = -dy;
      if (Math.abs(dx) > Math.abs(dy)) {
        return;
      }
    } else {
      // mode 1 左滑往后翻（dx < 0）；mode 2 镜像（dx > 0）；双页同一条方向约定
      forward = this.mode === 2 ? dx : -dx;
      if (Math.abs(dy) > Math.abs(dx)) {
        return;
      }
    }
    if (forward < EDGE) {
      return;
    }
    const now: number = Date.now();
    if (now - this.edgeStamp < 900) {
      return;
    }
    this.edgeStamp = now;
    Logger.i(TAG, `末页再滑一次（位移 ${Math.round(forward)}）→ 进入下一话`);
    this.next();
  }

  /**
   * 这一页应该占多高。
   *
   * ★ 为什么必须自己算：`Image` 只设 `width('100%')`、不设 height 时，
   *   **高度不会按图片宽高比自适应**。实测（真机 dumpLayout + hilog）：
   *   `onComplete` 已经回调、图确实解码成功了，但组件高度仍是 0，
   *   连 `Image` 节点都不出现在布局树里 —— 整话塌成一串 8vp 的空 ListItem，
   *   现象就是"漫画页只有底色、还拖不动"（列表没有任何可滚动高度）。
   *   所以图片一量出尺寸就把 高/宽 记进数据源，再按当前宽度换算出像素高度。
   */
  private pageHeight(i: number): number {
    const r: number = this.urls.ratioOf(i);
    if (r <= 0) {
      return this.placeholderH();
    }
    const w: number = this.winWidth > 0 ? this.winWidth : 360;
    return w * r;
  }

  // ------------------------------------------------ 视图索引 → 数据索引
  //
  // ★ 右滑翻页模式（mode 2）下 `Swiper` 的**排列顺序被整体反转**：
  //   视图第 0 位放的是最后一页 —— 这样"手指右滑（视图 index-1）"才等于
  //   "进入下一页"（从右往左的阅读方向）。数据源（UrlSource）本身保持
  //   自然顺序不动，只在 build 时做一次映射，重试/记比例等操作仍然
  //   打在"数据索引"上，两套序号互不污染。
  //
  //   下面一组 vXxx(i) 都接收**视图索引**（LazyForEach 给的那个 i），
  //   内部换算成数据索引再问 UrlSource。

  /** 视图索引 → 数据索引（mode 2 反转，其余恒等） */
  private srcIndex(i: number): number {
    return this.mode === 2 ? this.total - 1 - i : i;
  }

  /** 视图索引 i 上要显示的图片地址（含重试参数） */
  private vUrl(i: number): string {
    const d: number = this.srcIndex(i);
    return this.urls.urlOf(this.urls.getData(d), d);
  }

  /**
   * 视图索引 i 的图片是否还没就绪（显示转圈）。
   *
   * ★ 判据是**完成位**，不是"比例是否量出"：`onComplete` 的回调 event 是
   *   可选参数，部分解码/缓存时序下**不带图片宽高** —— 而图片本身已经由
   *   `Image` 正常渲染。旧判据（`ratioOf <= 0`）在这种情况下永远为真，
   *   于是"图在、圈还在"（用户反馈的偶发就是它）；而且 `loading` 还会
   *   吞掉缩放手势（见 ReaderZoomPage 的手势门槛），一并受害。
   */
  private vLoading(i: number): boolean {
    const d: number = this.srcIndex(i);
    return !this.urls.isDone(d) && !this.urls.isFailed(d);
  }

  /** 视图索引 i 的图片是否加载失败（显示重试） */
  private vFailed(i: number): boolean {
    return this.urls.isFailed(this.srcIndex(i));
  }

  /**
   * 其他图源页的"本地文件还没到位、后台正在补抓"状态（显示转圈而非"重试"）。
   *
   * ★ 其他图源交给阅读器的地址一律是 `file://<dir>/<i>.jpg`，哪怕那一页还没下载 ——
   *   `Image` 打开一个不存在的文件立刻 onError。若照常判失败，用户还没轮到的
   *   几十页会齐刷刷挂满"点击重试"，而后台其实正在按窗口预取依次下载。
   *   这里用"文件此刻是否已在本地"区分两种情况：
   *   - 不在 → pending=true → 转圈（后台补上后 `setUrl` 换名 → key 变 → 重建 → 显示图）；
   *   - 在但仍加载失败 → pending=false → 真正的失败 → 显示"重试"。
   */
  private vPending(i: number): boolean {
    const d: number = this.srcIndex(i);
    if (!Mhg.isMhg(this.param.pathWord)) {
      return false;
    }
    if (this.urls.isDone(d) || this.urls.isFailed(d)) {
      return false;
    }
    return Mhg.localPage(this.param.pathWord, this.param.chapterUuid, d).length === 0;
  }

  /** 视图索引 i 的页面高度（竖排模式；比例未知时先用一屏占位） */
  private vPageH(i: number): number {
    return this.pageHeight(this.srcIndex(i));
  }

  /**
   * `LazyForEach` 的 key（带内容签名：模式/比例/完成位/失败位/重试次数一变就重建该条）。
   * 与原来的 key 相比多了 `mode`：切换左右滑方向时两张表要整体换位，
   * 不带它的旧条目会在原地"赖着不走"。
   * ★ `done` 位必须有：转圈判据是它，而局部更新不会重新求值普通成员
   *   （见 ReaderZoomPage 里 `.visibility` 的注释）—— key 不带它就刷新不了。
   */
  /**
   * 竖排滚动列表的 key：**必须带比例/状态**——ListItem 的高度由图片比例算，
   * 图加载完（拿到比例）要让该行重建才能把高度撑开。
   */
  private vKey(i: number): string {
    const d: number = this.srcIndex(i);
    return `${this.mode}-${i}-${this.urls.getData(d)}-${this.urls.ratioOf(d)}`
      + `-${this.urls.isDone(d) ? 1 : 0}-${this.urls.isFailed(d) ? 1 : 0}-${this.urls.tryOf(d)}`;
  }

  /**
   * 横排翻页条目的 key：**只带页序 + URL**（换图才重建）。
   *
   * ★ 不要把 done / failed / ratio 拼进来：图片加载完成会让 key 变化 →
   *   整个 item 重建 → 画面闪一下（"翻页后页面抽搐"的根因）。
   *   加载状态改由 @Prop 更新（父级 `loaded` 计数变化会重跑 build，子组件参数跟着更新）。
   */
  private vKeyStable(i: number): string {
    const d: number = this.srcIndex(i);
    return `${i}-${this.urls.getData(d)}`;
  }

  // ------------------------------------------------ 平板横屏：双页跨页（"仿真书页"）
  //
  // 一屏两页：跨页 s 显示数据页 [2s, 2s+1]；本话页数为奇数时，最后一跨页只剩
  // 一页（半宽居中，比例不跳）。与单页版共用同一条方向约定：
  // - mode 1（左滑翻页）：左页 = 小页号 —— [1|2] 向左滑 → [3|4]；
  // - mode 2（右滑翻页）：镜像成右开本（右页 = 小页号，先读）——
  //   视图顺序与单页版一样整体反转，"向右滑 = 下一跨页"的手感不变。
  // （左滑右滑都"顺着手"翻到后面的页，不会弄反。）

  /** 平板横屏的双页跨页是否生效（仅横向阅读的两种模式） */
  private isPadSpread(): boolean {
    if (this.mode !== 1 && this.mode !== 2) {
      return false;
    }
    return DeviceForm.isPad(this.winWidth, this.displayMode)
      && DeviceForm.isLandscape(this.winWidth, this.winHeight);
  }

  // ------------------------------------------------ 空白占位页（「双书」）
  //
  // 用户的问题：部分汉化组会在正文前多插一页（声明/彩页），于是**后面所有跨页图
  // 的奇偶配对整体错位** —— 本该印在同一张纸上的左右两页被劈到相邻两个跨页里，
  // 中缝处出现一条白边、拼图也被切断。
  //
  // 解法：在"阅读顺序"的最前面虚拟出一页空白（不是数据页，不占下载目录），
  // 把配对整体挪一位，图就重新对齐了。映射只在**平板横屏双页**下生效：
  //   v（虚拟页序） = 0 → 空白页；v >= 1 → 数据页 v-1
  // 单页/竖排模式下 `padOff()` 恒为 0，等于没这回事。

  /** 虚拟页偏移：插了空白页 +1，否则 0（仅双页横屏生效） */
  private padOff(): number {
    if (!this.blankHead) {
      return 0;
    }
    return this.isPadSpread() ? 1 : 0;
  }

  /** 虚拟总页数（空白页也算一页） */
  private vTotal(): number {
    return this.total + this.padOff();
  }

  /**
   * 虚拟页序 → 数据页下标。
   * 返回 `SPREAD_BLANK`（-2）= 空白占位页；`-1` = 越过末页（没有这一页）。
   */
  private dataOfV(v: number): number {
    const d: number = v - this.padOff();
    if (d < 0) {
      return SPREAD_BLANK;
    }
    if (d >= this.total) {
      return -1;
    }
    return d;
  }

  /** 跨页数（每两页一跨页；含虚拟空白页） */
  private spreadCount(): number {
    return this.total > 0 ? Math.ceil(this.vTotal() / 2) : 0;
  }

  /** 视图索引 → 跨页号（mode 2 下视图与跨页整体反转） */
  private spreadOfView(i: number): number {
    return this.mode === 2 ? this.spreadCount() - 1 - i : i;
  }

  /** 跨页号 → 视图索引（Swiper 的 `.index()` 绑定用） */
  private viewOfSpread(s: number): number {
    return this.mode === 2 ? this.spreadCount() - 1 - s : s;
  }

  /** 当前跨页号（由当前页派生 —— 旋转、切模式后自动一致，无独立状态） */
  private curSpread(): number {
    return Math.floor((this.page + this.padOff()) / 2);
  }

  /**
   * 横竖屏 / 界面模式变化后，跨页表的长度可能不再是 `spreadCount()`：
   * 空白页只在双页模式下计入（竖屏 total/2，横屏 (total+1)/2），
   * 不重建就会出现"最后一跨页消失"或"索引越界"。
   */
  private onViewport(): void {
    if (this.total <= 0) {
      return;
    }
    const need: number = this.spreadCount();
    // 长度相同也要比偏移：total=3 时竖屏 2 跨页、横屏插空白页也是 2 跨页，
    // 但"某页属于哪一跨页"的换算不同 —— 只看长度会漏掉这次重建。
    if (this.spreads.countOf() === need && this.spreads.padOf() === this.padOff()) {
      return;
    }
    this.spreads.setMode(this.mode);
    this.spreads.reloadSpreads(need, this.mode, this.padOff());
    Logger.i(TAG, `窗口变化：跨页表重建为 ${need} 跨页（虚拟页数 ${this.vTotal()}）`);
  }

  /** 「双书」：插入 / 取消第一页前的空白占位页 */
  private toggleBlankHead(): void {
    this.blankHead = !this.blankHead;
    AppSettings.setBlankHead(this.blankHead);
    // 页数 ±1 → 跨页表整体重建（最后一跨页可能多/少一页）
    this.spreads.setMode(this.mode);
    this.spreads.reloadSpreads(this.spreadCount(), this.mode, this.padOff());
    this.zoomCount = 0;
    this.bumpReset();
    Logger.i(TAG, `空白占位页：${this.blankHead ? '插入' : '取消'}`
      + `（虚拟页数 ${this.vTotal()} / 实际 ${this.total}）`);
    this.toast(this.blankHead
      ? $r('app.string.reader_blank_on') : $r('app.string.reader_blank_off'));
  }

  /** 「眼睛」：显示 / 隐藏中缝的拟真书脊阴影 */
  private toggleSpineShadow(): void {
    this.spineShadow = !this.spineShadow;
    AppSettings.setSpineShadow(this.spineShadow);
    Logger.i(TAG, `书脊阴影：${this.spineShadow ? '显示' : '隐藏'}`);
    this.toast(this.spineShadow
      ? $r('app.string.reader_spine_shown') : $r('app.string.reader_spine_hidden'));
  }

  /**
   * 双页里**某一页**的显示宽度（vp）。
   *
   * 取法是"按这页自己的宽高比满高显示"，再夹到半屏以内：
   * ```
   * 满高宽度 = 屏高 / (高/宽)          // ratios[i] 存的是 h/w
   * 显示宽度 = min(满高宽度, 屏宽/2)   // 超过半屏的宽图就按半屏、上下留边
   * ```
   * ★ 旧实现两个槽位一律 `屏宽/2`：竖版的漫画页在各自半屏里 `Contain` 居中，
   *   左右各空一条 —— 中间那条正好骑在中缝上，就成了"两页之间多出一条黑缝"
   *   （拼图大图尤其明显）。按真实比例算宽度后两页真正紧贴，多出来的空间自动
   *   均分到屏幕两侧（Row 居中）。
   *
   * `d < 0` = 没有这一页（宽度 0，半屏空着）；`SPREAD_BLANK` = 空白纸（半屏）。
   */
  private slotW(d: number): number {
    const winW: number = this.winWidth > 0 ? this.winWidth : 800;
    const winH: number = this.winHeight > 0 ? this.winHeight : 640;
    const maxHalf: number = winW / 2;
    if (d < 0) {
      return 0;
    }
    if (d === SPREAD_BLANK) {
      return maxHalf;
    }
    const r: number = this.urls.ratioOf(d);
    if (r <= 0.01) {
      // 比例还没量出来：先按半屏，量出来后（跨页 key 带比例 → 重建）再收紧
      return maxHalf;
    }
    const w: number = winH / r;
    return w < maxHalf ? (w > 1 ? w : 1) : maxHalf;
  }

  /** 空白纸要和对面那页一样宽 —— 否则"双书"插进来的白纸是半屏、正文却被收紧，看着像两本书 */
  private pairW(self: number, other: number): number {
    const w: number = this.slotW(self);
    if (self === SPREAD_BLANK && other >= 0) {
      const maxHalf: number = (this.winWidth > 0 ? this.winWidth : 800) / 2;
      const ow: number = this.slotW(other);
      if (ow > 0 && ow < maxHalf) {
        return ow;
      }
    }
    return w;
  }

  /** 跨页第一槽（静止侧，数据序 2s）的宽度 */
  private slotWA(s: number): number {
    return this.pairW(this.dataOfV(2 * s), this.dataOfV(2 * s + 1));
  }

  /** 跨页第二槽（后半页，2s+1）的宽度 */
  private slotWB(s: number): number {
    return this.pairW(this.dataOfV(2 * s + 1), this.dataOfV(2 * s));
  }
  /** 数据索引版：布防"图片 25 秒未完成"超时（跨页内的半页直接以数据索引收发） */
  private armData(d: number): void {
    this.built[d] = true;
    this.armImageTimeout(d);
  }

  private loadedData(d: number, e?: ImageLoadedEvent): void {
    this.onImgOk(d, e);
  }

  private failedData(d: number, e: ImageError): void {
    this.onImgErr(d, e);
  }

  private retryData(d: number): void {
    const url: string = this.urls.urlOf(this.urls.getData(d), d);
    if (url.startsWith('file://')) {
      // 其他图源的页是"先落盘再显示"：文件不在，重载同一个地址毫无意义
      // （系统加载器会记住这个路径打不开），必须先去把那一页补下来。
      if (Mhg.isMhg(this.param.pathWord)) {
        this.fixLocal(d, false);
        return;
      }
      // 本地页（下载/超分产物）：先自己量一次再决定
      Logger.i(TAG, `重试第${d + 1}张（本地文件，改为自查）`);
      this.verifyLocal(d, '手动重试');
      return;
    }
    Logger.i(TAG, `重试第${d + 1}张`);
    this.urls.retry(d);
  }

  /**
   * 其他图源本地页补抓：把缺的那一页重新下下来，换成新地址再让 `Image` 重载。
   *
   * `quiet = true` 时不弹 toast（自动救援用）。补抓成功后地址会变成
   * 另一个文件名，`UrlSource.setUrl()` 让那一条重建 —— 这是"点重试没反应"
   * 的正解：原来对 `file://` 只是把 tries+1，地址没变、文件也没变。
   */
  private fixLocal(d: number, quiet: boolean): void {
    if (this.destroyed || d < 0 || d >= this.total) {
      return;
    }
    if (this.fixing[d] === true) {
      return;
    }
    this.fixing[d] = true;
    if (!quiet) {
      Logger.i(TAG, `补抓第${d + 1}张（其他图源本地页缺失）`);
    }
    Mhg.fixPage(this.param.pathWord, this.param.chapterUuid, d).then((url: string) => {
      this.fixing[d] = false;
      if (this.destroyed) {
        return;
      }
      if (url.length === 0) {
        if (!quiet) {
          promptAction.showToast({ message: '这一页还是没下下来，换个网络再试', duration: 1800 });
        }
        return;
      }
      this.urls.setUrl(d, url);
      this.urls.retry(d);
      Logger.i(TAG, `第${d + 1}张已补抓，重新加载`);
    }).catch(() => {
      this.fixing[d] = false;
    });
  }

  /** 数据页 d 的状态变化 → 转发给跨页表（只有双页模式下才需要） */
  private notifySpread(d: number): void {
    if (!this.isPadSpread()) {
      return;
    }
    this.spreads.notifyPage(d);
  }

  /** 跨页条目的 key：跨页序 + 两槽内容的地址（同 `vKeyStable`：状态不参与，避免重建抽搐） */
  private spreadKey(s: number): string {
    const a: number = this.dataOfV(2 * s);
    const b: number = this.dataOfV(2 * s + 1);
    const ua: string = a >= 0 ? this.urls.getData(a) : (a === SPREAD_BLANK ? 'B' : '');
    const ub: string = b >= 0 ? this.urls.getData(b) : (b === SPREAD_BLANK ? 'B' : '');
    // ★ 比例必须进 key：两槽的宽度由比例算（见 `slotW`），比例是"图片加载完成"
    //   之后才有的 —— 不带它，跨页不会重建，两页就永远停在"各占半屏"的旧版式上。
    //   `setRatio` 每页只写一次，所以这里最多重建一次，不会抖。
    const ra: number = a >= 0 ? this.urls.ratioOf(a) : 0;
    const rb: number = b >= 0 ? this.urls.ratioOf(b) : 0;
    return `${this.mode}-${s}-${this.padOff()}-${ua}-${ub}-${ra.toFixed(2)}-${rb.toFixed(2)}`;
  }

  /** 底栏页码：双页跨页时显示当前跨页覆盖的页范围（如 `3-4 / 20`） */
  private pageLabel(): string {
    // 拖动滑条时显示"松手后会去哪"（预览），松手后自动回到真实页码
    if (this.jumpAt >= 0 && !this.isPadSpread()) {
      return `${this.jumpAt + 1} / ${this.total}`;
    }
    if (this.isPadSpread()) {
      const s: number = this.curSpread();
      const d0: number = this.dataOfV(2 * s);
      const d1: number = this.dataOfV(2 * s + 1);
      const a: number = d0 >= 0 ? d0 + 1 : -1;
      const b: number = d1 >= 0 ? d1 + 1 : -1;
      if (a > 0 && b > 0) {
        return `${a}-${b} / ${this.total}`;
      }
      if (a > 0) {
        return `${a} / ${this.total}`;
      }
      if (b > 0) {
        return `${b} / ${this.total}`;
      }
      return `- / ${this.total}`;
    }
    return `${this.page + 1} / ${this.total}`;
  }

  /**
   * 跳到第 `p` 页（数据序，0-based）。
   *
   * 三种形态各走各的：
   * - 竖排（mode 0）→ `scroller.scrollToIndex`，`LazyForEach` 只会建落点附近那几页；
   * - 左/右滑（mode 1/2）→ 改 `page`，Swiper 的 `.index()` 绑定会跟过去；
   * - 平板双页 → 同上，`curSpread()` 由 `page` 派生，自动落到对应跨页。
   *
   * 缩放态先复位：放大着整表时 `scrollToIndex` 的落点会偏（内容像素与屏幕像素
   * 差一个 zs 倍）。
   */
  private jumpTo(p: number): void {
    if (this.total <= 0) {
      return;
    }
    let t: number = Math.round(p);
    if (t < 0) {
      t = 0;
    }
    if (t > this.total - 1) {
      t = this.total - 1;
    }
    if (this.zs > ZS_EPS) {
      this.zoomReset();
    }
    this.page = t;
    if (this.mode === 0) {
      // ★ `smooth = false`：平滑滚动会**沿途**把经过的每一页都建出来、挨个发
      //   图片请求（从第 1 页拖到第 200 页就是 199 个请求），正是要避免的事。
      //   直接定位只建落点附近那几页。
      this.scroller.scrollToIndex(t, false);
    }
    this.saveProgress(t, true);
    // 跳页/拖动松手后立刻把落点后面 5 页排进预取（别等下一轮巡检）
    this.warmAt = -1;
    this.warmAhead();
    Logger.i(TAG, `跳页 → 第 ${t + 1}/${this.total} 页（模式${this.mode}）`);
  }

  /**
   * 跳页滑条（底栏）。拖动时只改 `jumpAt` 预览，松手才 `jumpTo`。
   *
   * ★ `Slider.onChange` 的 `mode`：Begin/Moving 是拖动中（会连续触发几十次），
   *   End/Click 才是"用户放手了"。只在后者加载，才能避免"一拖到 200 页
   *   把中间 199 页全请求一遍"。
   */
  @Builder
  jumpBar() {
    Row({ space: 6 }) {
      Text('1')
        .fontSize(10)
        .fontColor($r('app.color.text_tertiary'))
        .width(18)
        .textAlign(TextAlign.Center)
      Slider({
        value: this.jumpAt >= 0 ? this.jumpAt : this.page,
        min: 0,
        max: this.total > 1 ? this.total - 1 : 1,
        step: 1,
        style: SliderStyle.OutSet
      })
        .layoutWeight(1)
        .blockSize({ width: 14, height: 14 })
        .blockColor($r('app.color.brand_primary'))
        .trackThickness(2)
        .trackColor($r('app.color.tag_bg'))
        .selectedColor($r('app.color.brand_primary'))
        .showSteps(false)
        .onChange((value: number, mode: SliderChangeMode) => {
          // ★ 只有"用户从滑块开始的拖动"才更新预览：程序化改 value（翻页/滚动
          //   把 `page` 写回来）也可能冒一次 `Moving`，那种不能当成拖动，
          //   否则页码标签会一直停在预览值上。
          if (mode === SliderChangeMode.Begin) {
            this.sliding = true;
            this.jumpAt = Math.round(value);
            return;
          }
          if (mode === SliderChangeMode.Moving) {
            if (this.sliding) {
              this.jumpAt = Math.round(value);
            }
            return;
          }
          // End = 松手；Click = 直接点轨道。两者都取**最终值**跳一次，
          // 中间拖过的页一页都不加载（用户明确要求）。
          this.sliding = false;
          this.jumpAt = -1;
          this.jumpTo(Math.round(value));
        })
      Text(`${this.total}`)
        .fontSize(10)
        .fontColor($r('app.color.text_tertiary'))
        .width(26)
        .textAlign(TextAlign.Center)
    }
    .width('100%')
    .height(24)
    .padding({ left: 2, right: 2 })
  }

  /** 汇总缩放态：>0 时暂停父容器的翻页/滚动（下限 0 兜底，见 `zoomCount` 注释） */  private onZoomState(z: boolean): void {
    const next: number = this.zoomCount + (z ? 1 : -1);
    this.zoomCount = next > 0 ? next : 0;
    if (z) {
      Logger.i(TAG, '进入缩放态（暂停翻页）');
    } else if (next <= 0) {
      Logger.i(TAG, '退出缩放态（恢复翻页）');
    }
  }

  /** 翻页发生 → 让所有页面把缩放清回原状 */
  private bumpReset(): void {
    this.resetToken++;
    // 兜底：能翻页就说明此刻没有任何页面处于缩放态（缩放期间父容器被暂停）。
    // 万一条目在销毁路径上漏报一次，计数也不会把翻页永久锁死。
    this.zoomCount = 0;
  }

  /** 视图索引 i 的图片加载成功（回调闭包只捕获视图索引，这里再换算） */
  private loadedAt(i: number, e?: ImageLoadedEvent): void {
    this.onImgOk(this.srcIndex(i), e);
  }

  /** 视图索引 i 的图片加载失败 */
  private failedAt(i: number, e: ImageError): void {
    this.onImgErr(this.srcIndex(i), e);
  }

  /** 视图索引 i 的图片超时布防（组件进屏时调用） */
  private armAt(i: number): void {
    const d: number = this.srcIndex(i);
    // 记"该页构建过" —— 巡检只认已构建的页（见 watchLoading 的说明）
    this.built[d] = true;
    this.armImageTimeout(d);
  }

  /** 视图索引 i 的重试（转数据索引后走 `retryData`，两套序号只在这一处换算） */
  private retryAt(i: number): void {
    this.retryData(this.srcIndex(i));
  }

  /**
   * 切换翻页方式（阅读设置面板里的三个选项直接调，不再做顶栏三态循环）。
   */
  private setPageMode(next: number): void {
    if (this.mode === next) {
      return;
    }
    this.mode = next;
    AppSettings.setReaderMode(next);
    // 双页跨页表：模式切换 = 视图与跨页的对应关系整体变化 → 全表重建。
    // ★ 空白占位页只在双页模式下计入，所以"竖排 ↔ 横向"切换时跨页数本身也会变
    //   （total/2 → (total+1)/2），必须重建而不是只发通知。
    this.spreads.setMode(next);
    if (this.spreads.countOf() !== this.spreadCount() || this.spreads.padOf() !== this.padOff()) {
      this.spreads.reloadSpreads(this.spreadCount(), next, this.padOff());
    } else {
      this.spreads.notifyAll();
    }
    // 模式切换会让所有页面重建（key 里带 mode）：把它们可能还挂着的缩放态计数
    // 一并归零 —— 组件销毁路径不一定能把计数还回来（见 zoomCount 注释）。
    this.zoomCount = 0;
    // 竖排整表缩放一并复位（横排有自己的页内缩放状态）
    this.zoomReset();
    Logger.i(TAG, `翻页方式切到 ${next}`);
  }

  /**
   * 阅读页的 toast 统一出口。
   *
   * ★ 用 `UIContext` 上的 PromptAction（全局 `promptAction.showToast` 自 API 18
   *   已废弃）；`showToast` 声明会抛异常，这里接住并只记日志 ——
   *   提示失败不能反过来影响翻页/缩放这些主流程。
   */
  private toast(msg: ResourceStr): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: msg, duration: 1200 });
    } catch (err) {
      Logger.w(TAG, `toast 失败：${Logger.errText(err as ESObject)}`);
    }
  }

  // ---------------------------------------------------------------- 保存到相册 / 书签

  /**
   * 当前"这一页"的数据索引。
   *
   * 双页横屏下"当前页"是**本跨页的第一页**（`page` 在跨页模式下只是近似值，
   * 插了空白页后还会有 ±1 的偏移，所以必须从跨页号重新换算）。
   */
  private focusPage(): number {
    if (this.isPadSpread()) {
      const s: number = this.curSpread();
      const a: number = this.dataOfV(2 * s);
      if (a >= 0) {
        return a;
      }
      const b: number = this.dataOfV(2 * s + 1);
      return b >= 0 ? b : 0;
    }
    return this.page;
  }

  /** 双页横屏：本跨页左槽 / 右槽的数据索引（-1 = 这一槽没有页） */
  private leftOfSpread(): number {
    if (!this.isPadSpread()) {
      return -1;
    }
    const s: number = this.curSpread();
    const a: number = this.dataOfV(2 * s);
    const b: number = this.dataOfV(2 * s + 1);
    // mode 2 是右开本：后半页在左（与 `SpreadBook` 的排布同一条约定）
    return this.mode === 2 ? b : a;
  }

  private rightOfSpread(): number {
    if (!this.isPadSpread()) {
      return -1;
    }
    const s: number = this.curSpread();
    const a: number = this.dataOfV(2 * s);
    const b: number = this.dataOfV(2 * s + 1);
    return this.mode === 2 ? a : b;
  }

  /** 原始地址（不要带 `?r=N` 重试参数，那是给图片缓存用的） */
  private urlOfData(d: number): string {
    if (d < 0 || d >= this.total) {
      return '';
    }
    return this.urls.getData(d);
  }

  private comicTitle(): string {
    return this.pages !== undefined && this.pages.comicName.length > 0
      ? this.pages.comicName : this.param.comicName;
  }

  private chapterTitle(): string {
    return this.pages !== undefined && this.pages.chapterName.length > 0
      ? this.pages.chapterName : this.param.chapterName;
  }

  /** 相册文件名：作品_话_页（相册里靠它认得出是哪一页） */
  private albumName(page: number, merge: boolean): string {
    const c: string = this.comicTitle();
    const ch: string = this.chapterTitle();
    const base: string = c.length > 0 ? c : 'comic';
    return merge ? `${base}_${ch}_拼页` : `${base}_${ch}_第${page}页`;
  }

  /**
   * 保存按钮。
   *
   * - 单页 / 竖排：直接保存当前页；
   * - 双页横屏且两槽都有页：弹三选一（左页 / 右页 / 合并）。
   */
  private onSave(): void {
    if (this.saving) {
      return;
    }
    if (this.isPadSpread()) {
      const l: number = this.leftOfSpread();
      const r: number = this.rightOfSpread();
      if (l >= 0 && r >= 0) {
        this.getUIContext().getPromptAction().showDialog({
          title: $r('app.string.reader_save_spread_title'),
          buttons: [
            { text: $r('app.string.reader_save_left'), color: '#888888' },
            { text: $r('app.string.reader_save_right'), color: '#888888' },
            { text: $r('app.string.reader_save_merge'), color: '#E45C9A' }
          ]
        }).then((res: promptAction.ShowDialogSuccessResponse) => {
          if (res.index === 0) {
            this.doSave([l], false);
          } else if (res.index === 1) {
            this.doSave([r], false);
          } else if (res.index === 2) {
            this.doSave([l, r], true);
          }
        }).catch((err: Error) => {
          Logger.w(TAG, `保存选择框失败：${err.message}`);
        });
        return;
      }
      this.doSave([l >= 0 ? l : r], false);
      return;
    }
    this.doSave([this.focusPage()], false);
  }

  /** 真正执行保存（页序号都是**数据索引**） */
  private async doSave(pages: Array<number>, merge: boolean): Promise<void> {
    if (this.saving) {
      return;
    }
    const urls: Array<string> = [];
    for (let i = 0; i < pages.length; i++) {
      const u: string = this.urlOfData(pages[i]);
      if (u.length > 0) {
        urls.push(u);
      }
    }
    if (urls.length === 0) {
      this.toast($r('app.string.reader_failed'));
      return;
    }
    const ctx: common.UIAbilityContext | undefined =
      AppStorage.get<common.UIAbilityContext>('cmhAbilityContext');
    if (ctx === undefined) {
      this.toast('保存组件还没就绪');
      return;
    }
    this.saving = true;
    this.toast($r('app.string.reader_saving'));
    try {
      const page: number = this.focusPage() + 1;
      const r: AlbumResult = await Album.save(ctx, urls, this.albumName(page, merge), merge);
      Logger.i(TAG, `保存结果：${r.text}`);
      this.toast(r.text);
    } finally {
      this.saving = false;
    }
  }

  // ---------------------------------------------------------------- 书签

  /** 当前页的页码（1-based，与历史/页码标签同口径） */
  private bookmarkPage(): number {
    return this.focusPage() + 1;
  }

  private hasBm(): boolean {
    // 读一次版本号：书签变化时本组件要重绘（否则图标一直是空心的）
    const v: number = this.bmVersion;
    if (v < 0) {
      return false;
    }
    return Bookmarks.at(this.param.pathWord, this.param.chapterUuid,
      this.bookmarkPage(), this.param.sr) !== undefined;
  }

  /**
   * 插入 / 编辑本页书签。
   *
   * ★ 这里只是**铺状态 + 打开弹层**，不直接 new 弹窗：书签面板挂在
   *   `showBm` 那个 `bindSheet` 上（见 `bookmarkSheet()`）。原来用
   *   `new CustomDialogController()` 在回调里现建现开，实测弹不出来。
   */
  private onBookmark(): void {
    const page: number = this.bookmarkPage();
    const exist: Bookmark | undefined = Bookmarks.at(this.param.pathWord,
      this.param.chapterUuid, page, this.param.sr);
    this.bmPage = page;
    this.bmInitial = exist !== undefined ? exist.note : '';
    this.bmEditing = exist !== undefined;
    this.showBm = true;
  }

  /** 书签弹层（内容见 components/BookmarkDialog.ets） */
  @Builder
  bookmarkSheet() {
    BookmarkSheet({
      subtitle: `${this.chapterTitle()} · 第 ${this.bmPage} 页`,
      initial: this.bmInitial,
      editing: this.bmEditing,
      onSave: (note: string) => {
        this.showBm = false;
        this.putBookmark(this.bmPage, note);
      },
      onDelete: () => {
        this.showBm = false;
        const cur: Bookmark | undefined = Bookmarks.at(this.param.pathWord,
          this.param.chapterUuid, this.bmPage, this.param.sr);
        if (cur !== undefined) {
          Bookmarks.remove(cur.id);
          this.toast($r('app.string.bm_deleted'));
        }
      },
      onClose: () => {
        this.showBm = false;
      }
    })
  }

  private putBookmark(page: number, note: string): void {
    Bookmarks.put(this.param.pathWord, this.comicTitle(), this.param.cover,
      this.param.chapterUuid, this.chapterTitle(), page, note, this.param.sr);
    Logger.i(TAG, `书签：${this.comicTitle()} ${this.chapterTitle()} 第 ${page} 页「${note}」`);
    this.toast($r('app.string.bm_saved'));
  }


  /** 下载按钮的菜单项：本话 / 全部章节 / 范围章节…（范围走弹层自选） */
  private dlMenu(): Array<MenuElement> {
    const items: Array<MenuElement> = [];
    const one: MenuElement = {
      value: $r('app.string.reader_dl_this'),
      action: () => {
        this.downloadThis();
      }
    };
    items.push(one);
    const all: MenuElement = {
      value: $r('app.string.reader_dl_all'),
      action: () => {
        this.downloadAll();
      }
    };
    items.push(all);
    const custom: MenuElement = {
      value: $r('app.string.reader_dl_custom'),
      action: () => {
        this.openRangeSheet();
      }
    };
    items.push(custom);
    return items;
  }

  /** 仅本话入队（不需要章节表） */
  private downloadThis(): void {
    const name: string = this.pages !== undefined && this.pages.comicName.length > 0
      ? this.pages.comicName : this.param.comicName;
    const cname: string = this.pages !== undefined && this.pages.chapterName.length > 0
      ? this.pages.chapterName : this.param.chapterName;
    // 只有拿到**在线章节表**时 order 才有意义；离线兜底表的序号不是站点章节序，写进去会污染导出顺序
    const order: number = this.chapters.length > 0 ? this.indexOf() : -1;
    const msg: string = Downloads.enqueue(this.param.pathWord, name, this.param.cover,
      this.param.chapterUuid, cname, order);
    Logger.i(TAG, `下载请求：${msg}（${cname}）`);
    this.toast(msg);
  }

  /** 下载整部漫画的全部章节（需要章节表） */
  private downloadAll(): void {
    this.ensureChapters().then(() => {
      if (this.chapters.length === 0) {
        this.toast('章节表没取到，稍后再试');
        return;
      }
      const name: string = this.pages !== undefined && this.pages.comicName.length > 0
        ? this.pages.comicName : this.param.comicName;
      const msg: string = Downloads.enqueueBatch(this.param.pathWord, name, this.param.cover,
        this.chapters, 0, this.chapters.length);
      Logger.i(TAG, `全部章节入队：${msg}`);
      this.toast(msg);
    });
  }

  /** 打开"下载范围章节"弹层（默认范围 = 当前话） */
  private openRangeSheet(): void {
    this.ensureChapters().then(() => {
      if (this.chapters.length === 0) {
        this.toast('章节表没取到，稍后再试');
        return;
      }
      const cur: number = this.indexOf();
      const start: number = cur >= 0 ? cur : 0;
      this.rangeFrom = start;
      this.rangeTo = start;
      this.sheetKind = 2;
      this.showSheet = true;
    });
  }

  /** 范围弹层的确认：入队 [min, max] 闭区间的全部章节 */
  private confirmRange(): void {
    const a: number = Math.min(this.rangeFrom, this.rangeTo);
    const b: number = Math.max(this.rangeFrom, this.rangeTo);
    const name: string = this.pages !== undefined && this.pages.comicName.length > 0
      ? this.pages.comicName : this.param.comicName;
    const msg: string = Downloads.enqueueBatch(this.param.pathWord, name, this.param.cover,
      this.chapters, a, b + 1);
    Logger.i(TAG, `范围下载入队 [${a}, ${b}]：${msg}`);
    this.toast(msg);
    this.showSheet = false;
  }

  /** 章节表第 i 项的名字（越界给占位） */
  private chapterName(i: number): string {
    if (i >= 0 && i < this.chapters.length) {
      return this.chapters[i].name;
    }
    return '—';
  }

  /**
   * 下载库变化（`Downloads.bump`）。
   * ★ 只有**目录弹层开着**的时候才刷新（更新"已下载对勾"）——
   *   下载进度是每张图 bump 一次，无条件重绘会把阅读页主列表也拖着一起 diff。
   */
  private onDownloads(): void {
    if (this.showSheet && this.sheetKind === 0) {
      this.dlTick++;
    }
  }

  // ------------------------------------------------ 竖排整表缩放（连续模式）
  //
  // ## 为什么和横排的"页内缩放"（`ReaderZoomPage`）是两套
  //
  // 竖排是连续滚动阅读：放大应该作用于**整个列表**（所有页一起）——
  // 单页放大会被页框裁掉、想看下一页还得先缩小，不符合连续阅读的直觉。
  //
  // ## 渲染结构（三层，同思路：每层只做一件事）
  //   A: 裁剪 + 手势宿主（无变换 —— 手势 local 坐标 = 屏幕坐标）
  //     B: 水平平移 translate(ztx)
  //       C: 整表缩放 scale(zs)（以视口中心为锚）
  //         List（垂直位置由 scrollY 决定）
  //
  //   y = M + (c' - scrollY - M)·zs        （M = 视口高/2，c' = 列表坐标）
  //   x = Mx + (p - Mx)·zs + ztx
  //
  // ## 放大后为什么"单指拖动"能动、而且不会拖出白边
  //
  // 垂直方向**不用 translate**，而是把拖动换算成 List 的滚动
  // （缩放态下 List 的滚动交互被禁用，事件落到 A 的手势上）：
  //   内容像素 = 屏幕像素 / zs —— 跟手；滚动上下界由 List 自己兜底。
  // 水平方向没有滚动容器，用 translate，带 |ztx| ≤ (W/2)·(zs−1) 的钳制。
  //
  // ## 为什么 List 首尾各加一段占位（`zoomPad()`）
  //
  // 以视口中心为锚放大 zs 倍后，"原视口范围外"的内容被推出屏幕：
  // 不加占位的话 contentY=0 永远到不了屏幕顶（要 scrollY < 0），内容底同理。
  // 首尾各补 M·(1 − 1/zs) 后：scrollY=0 时屏幕顶恰好是内容顶、
  // scrollY=maxScroll 时内容底恰好贴屏幕底。zs=1 时占位为 0（与改造前一致）。
  //
  // ## 焦点补偿（双击/捏合"手指下的内容不动"）
  //
  // 设 B = 焦点屏幕坐标 − M（相对中心）：
  //   scrollY' = scrollY0 + (B + M)·(1/zs0 − 1/zs)   ← 垂直（含占位变化的完整式）
  //   ztx'     = Bx·(1 − zs/zs0) + ztx0·(zs/zs0)     ← 水平
  // 双击还原取 B = 0（保持屏幕中心内容不动，视觉最平滑）。

  /** 视口中心（vp） */
  private zoomM(): number {
    return (this.winHeight > 0 ? this.winHeight : 640) / 2;
  }

  /** 竖排缩放的首/尾占位高：M·(1 − 1/zs)（未缩放时为 0） */
  private zoomPad(): number {
    if (this.zs <= ZS_EPS) {
      return 0;
    }
    return this.zoomM() * (1 - 1 / this.zs);
  }

  /** 当前列表滚动位置（vp） */
  private zoomScrollY(): number {
    return this.scroller.currentOffset().yOffset;
  }

  /** 水平平移钳制：内容宽 = 视口宽 → |ztx| ≤ (W/2)·(zs−1) */
  private zoomClampX(x: number, zs: number): number {
    const m: number = (this.winWidth > 0 ? this.winWidth : 360) / 2 * (zs - 1);
    if (m <= 0) {
      return 0;
    }
    return x < -m ? -m : (x > m ? m : x);
  }

  /** 程序化滚动（无动画）——缩放态下由手势接管垂直移动；越界由 List 自动钳制 */
  private zoomScrollTo(y: number): void {
    this.scroller.scrollTo({ xOffset: 0, yOffset: y, animation: false });
  }

  /** 恢复到原始视图（切换模式 / 换章节时调用） */
  private zoomReset(): void {
    this.zs = 1;
    this.ztx = 0;
  }

  /** 双击：以双击点为焦点放大到 ZS_DOUBLE，或还原（保持屏幕中心不动） */
  private zoomDoubleTap(e: GestureEvent): void {
    const m: number = this.zoomM();
    const y0: number = this.zoomScrollY();
    Logger.i(TAG, `竖排双击：zs=${this.zs.toFixed(2)} 分支=${this.zs > ZS_EPS ? '还原' : '放大'}`);
    if (this.zs > ZS_EPS) {
      this.zoomAnimate(1, 0, y0 + m * (1 / this.zs - 1));
      return;
    }
    const bx: number = this.zoomLocalX(e) - (this.winWidth > 0 ? this.winWidth : 360) / 2;
    const by: number = this.zoomLocalY(e) - m;
    const ns: number = ZS_DOUBLE;
    this.zoomAnimate(ns, this.zoomClampX(bx * (1 - ns), ns), y0 + (by + m) * (1 - 1 / ns));
  }

  /** 缩放 + 平移 + 滚动位置的**带动画**应用（双击 / 吸附回弹共用） */
  private zoomAnimate(zsN: number, xN: number, yN: number): void {
    Logger.i(TAG, `竖排缩放应用：zs->${zsN.toFixed(2)} tx=${xN.toFixed(0)} scrollY=${yN.toFixed(0)}`);
    this.scroller.scrollTo({
      xOffset: 0,
      yOffset: yN,
      animation: { duration: ZS_MS, curve: Curve.EaseInOut }
    });
    this.getUIContext().animateTo({ duration: ZS_MS, curve: Curve.EaseInOut }, () => {
      this.zs = zsN;
      this.ztx = xN;
    });
  }

  private zoomPinchStart(e: GestureEvent): void {
    this.zpinching = true;
    this.zs0 = this.zs;
    this.ztx0 = this.ztx;
    this.zscroll0 = this.zoomScrollY();
    this.zpinchBase = e.scale > 0 ? e.scale : 1;
  }

  private zoomPinchUpdate(e: GestureEvent): void {
    if (!this.zpinching) {
      return;
    }
    const base: number = this.zpinchBase > 0 ? this.zpinchBase : 1;
    let ns: number = this.zs0 * (e.scale / base);
    if (ns > ZS_MAX) {
      ns = ZS_MAX;
    }
    if (ns < 1) {
      ns = 1;
    }
    const m: number = this.zoomM();
    const bx: number = e.pinchCenterX - (this.winWidth > 0 ? this.winWidth : 360) / 2;
    const by: number = e.pinchCenterY - m;
    // 焦点补偿：垂直走滚动（含首尾占位的变化），水平走平移
    const y: number = this.zscroll0 + (by + m) * (1 / this.zs0 - 1 / ns);
    const r: number = ns / this.zs0;
    const x: number = this.zoomClampX(bx * (1 - r) + this.ztx0 * r, ns);
    this.zs = ns;
    this.ztx = x;
    this.zoomScrollTo(y);
  }

  private zoomPinchEnd(): void {
    if (!this.zpinching) {
      return;
    }
    this.zpinching = false;
    Logger.i(TAG, `竖排捏合结束：zs=${this.zs.toFixed(2)}`);
    if (this.zs < ZS_SNAP) {
      // 捏到位又松手：吸附回原状（比卡在 1.02 倍清爽）
      const m: number = this.zoomM();
      this.zoomAnimate(1, 0, this.zoomScrollY() + m * (1 / this.zs - 1));
    }
  }

  private zoomPanStart(e: GestureEvent): void {
    this.ztx0 = this.ztx;
    this.zscroll0 = this.zoomScrollY();
    this.zpanBaseX = e.offsetX;
    this.zpanBaseY = e.offsetY;
  }

  /** 单指（或双指）拖动：水平 → 平移；垂直 → 换算成列表滚动（屏幕 1px = 内容 1/zs px） */
  private zoomPanUpdate(e: GestureEvent): void {
    // 只在缩放态平移；未缩放时什么都不做，让原生滚动照常工作
    if (this.zs <= ZS_EPS || this.zpinching) {
      return;
    }
    const x: number = this.zoomClampX(this.ztx0 + (e.offsetX - this.zpanBaseX), this.zs);
    const y: number = this.zscroll0 - (e.offsetY - this.zpanBaseY) / this.zs;
    this.ztx = x;
    this.zoomScrollTo(y);
  }

  /** 双击点的屏幕坐标 x（手势挂在无变换的外层，local 即屏幕坐标） */
  private zoomLocalX(e: GestureEvent): number {
    const list: Array<FingerInfo> = e.fingerList;
    if (list !== undefined && list.length > 0) {
      return list[0].localX;
    }
    const loc: EventLocationInfo | undefined = e.tapLocation;
    if (loc !== undefined) {
      return loc.x;
    }
    return (this.winWidth > 0 ? this.winWidth : 360) / 2;
  }

  private zoomLocalY(e: GestureEvent): number {
    const list: Array<FingerInfo> = e.fingerList;
    if (list !== undefined && list.length > 0) {
      return list[0].localY;
    }
    const loc: EventLocationInfo | undefined = e.tapLocation;
    if (loc !== undefined) {
      return loc.y;
    }
    return this.zoomM();
  }

  /**
   * 客户端兜底超时：25 秒还没量出比例就按失败处理，给出可点的重试。
   *
   * ★ 为什么必须有它（真机实测）：直连图床时图片框架**不回调 `onError`** —— 阅读页
   *   挂在「正在加载图片…」上 95 秒以上、日志里既没有 `图片就绪` 也没有 `图片失败`。
   *   纯等事件的话，那个重试按钮永远不会出现，用户只能看着转圈。
   */
  private armImageTimeout(i: number): void {
    if (!this.urls.armWatch(i)) {
      return;
    }
    setTimeout(() => {
      // 判据是**完成位**：图片只要加载完成（哪怕回调没带尺寸、比例没量出），
      // 就不该被超时判失败 —— 否则会冒出一个"点击重试"遮罩，
      // 而图片就在它下面好好显示着。
      if (this.urls.isDone(i) || this.urls.isFailed(i)) {
        return;
      }
      const v: number = this.mode === 2 ? this.total - 1 - i : i;
      const url: string = this.vUrl(v);
      if (url.startsWith('file://')) {
        // 本地页（下载/超分产物）：先自己量一次再决定 —— 文件读得出来说明图其实就在屏幕上，
        // 这时给"点击重试"遮罩反而是错的（真机上正是"图在上面、遮罩盖着、还缩不了"）。
        Logger.w(TAG, `第${i + 1}张 25 秒未完成：本地文件，先自查再决定`);
        this.verifyLocal(i, '25 秒未完成');
        return;
      }
      Logger.w(TAG, `第${i + 1}张 25 秒未完成，按失败处理`);
      this.urls.markFailed(i);
    }, 25000);
  }

  /** 图片加载成功：记住宽高比，好让这一页长到正确高度 */
  private onImgOk(i: number, e?: ImageLoadedEvent): void {
    const first: boolean = this.urls.markDone(i);
    this.loaded = this.urls.doneCount();
    if (e !== undefined && e.width > 0 && e.height > 0) {
      this.urls.setRatio(i, e.height / e.width);
    }
    if (first && (this.loaded <= 6 || this.loaded === this.total)) {
      const ms: number = this.loadT0 === 0 ? 0 : Date.now() - this.loadT0;
      // 带上文件名尾巴：`onComplete` 会不会对同一张图重复回调、以及 `i` 是不是真的
      // 跟着条目走，只能靠这个区分（同一 url 重复 = 重复回调；不同 url 同 i = i 被捕获成常量）
      const url: string = this.urls.getData(i);
      const tail: string = url.length > 22 ? url.substring(url.length - 22) : url;
      Logger.i(TAG, `图片就绪 ${this.loaded}/${this.total} 第${i + 1}张 ${ms}ms ${tail}`);
    }
  }

  /**
   * 图片加载失败：打日志 + 在该页给出可点的重试。
   *
   * ★ 为什么要显式记失败：图床抽风时图片框架是"长时间挂着"而不是快速失败，
   *   既没有 `onComplete` 也没有 `onError`，页面就停在一个转圈的占位上（真机实测
   *   直连时 40 秒仍是"正在加载图片…"）。有失败态 + 重试按钮，至少用户有出路。
   */
  private onImgErr(i: number, e: ImageError): void {
    const code: number = e.error === undefined ? -1 : e.error.code;
    /*
     * ★ 其他图源：文件还没落盘时的 onError 是"这一页还没轮到下载"，不是真失败。
     *   既不标失败（否则 pending 变 false、冒出重试按钮），也不放着不管 ——
     *   静默催一次补抓；补上后地址换名重建，图自然出来。真正的失败由
     *   `armImageTimeout` / `verifyLocal` 在文件确实存在却读不出时判定。
     */
    if (Mhg.isMhg(this.param.pathWord)
      && Mhg.localPage(this.param.pathWord, this.param.chapterUuid, i).length === 0) {
      Logger.d(TAG, `第${i + 1}页文件还没到位（onError），等后台补抓，不标失败`);
      this.fixLocal(i, true);
      return;
    }
    this.failed++;
    this.urls.markFailed(i);
    Logger.w(TAG, `图片失败 code=${code} ${e.message} ${this.urls.getData(i)}`);
  }

  @Builder
  scrollMode() {
    // 三层结构（见本类"竖排整表缩放"注释）：
    // A: 裁剪 + 手势宿主（无变换 → 手势 local 坐标 = 屏幕坐标）
    Stack({ alignContent: Alignment.TopStart }) {
      // B: 水平平移
      Stack({ alignContent: Alignment.TopStart }) {
        // C: 整表缩放（以视口中心为锚）
        Stack({ alignContent: Alignment.TopStart }) {
          List({ scroller: this.scroller, space: 0 }) {
            // 头部占位：放大后"内容顶"要能滚到屏幕顶（见 zoomPad 的说明）；
            // 未缩放时高度为 0，对布局零影响。
            ListItem() {
              Column()
                .width('100%')
                .height(this.zoomPad())
            }

            LazyForEach(this.urls, (url: string, i: number) => {
              ListItem() {
                ReaderZoomPage({
                  url: this.vUrl(i),
                  w: this.winWidth > 0 ? this.winWidth : 360,
                  h: this.vPageH(i),
                  gap: this.gap,
                  loading: this.vLoading(i),
                  failed: this.vFailed(i),
                  pending: this.vPending(i),
                  resetToken: this.resetToken,
                  // ★ 竖排是"整表缩放"：页内不挂任何手势 —— 否则 item 的
                  //   Tap2/Pinch（内层优先）会先把双击/捏合吃掉，外层收不到。
                  zoomEnabled: false,
                  onZoomChange: (z: boolean) => {
                    this.onZoomState(z);
                  },
                  onTap: () => {
                    this.chrome = !this.chrome;
                  },
                  onShown: () => {
                    this.armAt(i);
                  },
                  onLoaded: (e?: ImageLoadedEvent) => {
                    this.loadedAt(i, e);
                  },
                  onFailed: (e: ImageError) => {
                    this.failedAt(i, e);
                  },
                  onRetry: () => {
                    this.retryAt(i);
                  }
                })
              }
            }, (url: string, i: number) => this.vKey(i))

            // 尾部占位：原有留白 + 放大态的补偿
            ListItem() {
              Column()
                .width('100%')
                .height(this.zoomPad() + this.bottomInset + 72)
            }
          }
          .width('100%')
          .height('100%')
          .scrollBar(BarState.Off)
          .cachedCount(3)
          // 缩放态禁用原生滚动：拖动事件落到外层 A 的手势上，
          // 由 zoomPanUpdate 换算成程序化滚动（内容像素 = 屏幕像素 / zs）
          .enableScrollInteraction(this.zs <= ZS_EPS)
          .onScrollIndex((first: number) => {
            if (first !== this.page) {
              this.page = first;
              this.saveProgress(first);
              // 翻到新位置：让后面 5 页立刻进预取队列（不等下一轮巡检）
              this.warmAhead();
              Logger.d(TAG, `滚动到第 ${first + 1}/${this.total} 页（竖排）`);
            }
            if (first >= this.total - 1) {
              this.ensureChapters().then(() => {
                this.hintEndOnce();
              });
            }
          })
        }
        .scale({ x: this.zs, y: this.zs })
        .width('100%')
        .height('100%')
      }
      .translate({ x: this.ztx, y: 0 })
      .width('100%')
      .height('100%')
    }
    .width('100%')
    .height('100%')
    .clip(this.zs > ZS_EPS)
    .gesture(
      GestureGroup(GestureMode.Parallel,
        // 点击类：单击/双击互斥（单击切工具栏；双击整表缩放）
        // ★ distanceThreshold：位移超过阈值不算"点击" —— 没有它时，
        //   放大后的两次快速拖动会被判成双击（触发缩小），竖排同样中招。
        GestureGroup(GestureMode.Exclusive,
          TapGesture({ count: 2, fingers: 1, distanceThreshold: 24 })
            .onAction((event: GestureEvent) => {
              this.zoomDoubleTap(event);
            }),
          TapGesture({ count: 1, fingers: 1, distanceThreshold: 24 })
            .onAction(() => {
              this.chrome = !this.chrome;
            })
        ),
        // 缩放/拖动类：捏合与拖动并行识别（捏合期间拖动不参与，避免两套补偿打架）
        GestureGroup(GestureMode.Parallel,
          PinchGesture({ fingers: 2 })
            .onActionStart((event: GestureEvent) => {
              this.zoomPinchStart(event);
            })
            .onActionUpdate((event: GestureEvent) => {
              this.zoomPinchUpdate(event);
            })
            .onActionEnd(() => {
              this.zoomPinchEnd();
            }),
          // fingers 是"最少手指数"：单指与双指拖动共用同一条更新路径
          PanGesture({ fingers: 1, distance: 5 })
            .onActionStart((event: GestureEvent) => {
              this.zoomPanStart(event);
            })
            .onActionUpdate((event: GestureEvent) => {
              this.zoomPanUpdate(event);
            })
        )
      )
    )
  }

  @Builder
  pageMode() {
    Swiper() {
      LazyForEach(this.urls, (url: string, i: number) => {
        // 页面本身只负责“静止时显示一页”，翻页交给 Swiper 原生平移。
        ReaderZoomPage({
          url: this.vUrl(i),
          w: this.winWidth > 0 ? this.winWidth : 360,
          h: this.winHeight > 0 ? this.winHeight : 640,
          gap: 0,
          filled: true,
          zoomEnabled: true,
          loading: this.vLoading(i),
          failed: this.vFailed(i),
          pending: this.vPending(i),
          resetToken: this.resetToken,
          onZoomChange: (z: boolean) => {
            this.onZoomState(z);
          },
          onTap: () => {
            this.chrome = !this.chrome;
          },
          onShown: () => {
            this.armAt(i);
          },
          onLoaded: (e?: ImageLoadedEvent) => {
            this.loadedAt(i, e);
          },
          onFailed: (e: ImageError) => {
            this.failedAt(i, e);
          },
          onRetry: () => {
            this.retryAt(i);
          }
        })
      }, (url: string, i: number) => this.vKeyStable(i))
    }
    // ★ index 与逻辑页码的映射：mode 2 下视图顺序与阅读顺序相反（见 `srcIndex()`）
    .index(this.mode === 2 ? this.total - 1 - this.page : this.page)
    .loop(false)
    .indicator(false)
    .cachedCount(2)
    .width('100%')
    .height('100%')
    // 缩放期间禁止翻页：否则缩放后的双指拖动会连带切页
    .disableSwipe(this.zoomCount > 0)
    .onChange((i: number) => {
      // 视图索引 → 逻辑页码（mode 2 反转）
      const p: number = this.mode === 2 ? this.total - 1 - i : i;
      this.page = p;
      this.saveProgress(p);
      this.warmAhead();
      Logger.d(TAG, `翻到第 ${p + 1}/${this.total} 页（模式${this.mode}）`);
      this.bumpReset();
      if (p >= this.total - 1) {
        this.ensureChapters().then(() => {
          Logger.i(TAG, '已到本话最后一页');
          this.hintEndOnce();
        });
      }
    })
    // 同 scrollMode：点空白切工具栏的手势挪进了 `ReaderZoomPage`，这里不再挂 onClick。
  }

  // ---------------------------------------------------------------- 平板横屏：双页跨页

  /**
   * 双页跨页（"仿真书页"）：一屏两页的 Swiper。
   *
   * 数据源是 `spreads`（跨页表），每个 item 渲染半页 × 2；
   * 视图顺序与单页版一样在 mode 2 下整体反转（`spreadOfView`），
   * 保证"向右滑 = 下一跨页"的手感与单页版一致。
   */
  @Builder
  spreadMode() {
    Swiper() {
      LazyForEach(this.spreads, (item: string, i: number) => {
        // 传视图索引：翻页时钟按视图对齐（transition 回调给的也是视图 index）
        this.spreadItem(this.spreadOfView(i), i)
      }, (item: string, i: number) => this.spreadKey(this.spreadOfView(i)))
    }
    // index 与逻辑页码的映射：mode 2 下视图顺序与阅读顺序相反（同单页版）
    .index(this.viewOfSpread(this.curSpread()))
    .loop(false)
    .indicator(false)
    .cachedCount(1)
    .width('100%')
    .height('100%')
    // 缩放期间禁止翻页：否则缩放后的双指拖动会连带切页
    .disableSwipe(this.zoomCount > 0)
    .onChange((i: number) => {
      const s: number = this.spreadOfView(i);
      if (s === this.curSpread()) {
        // 初始化/重建时的冗余回调：位置没变，别把页号的奇偶精度覆盖掉
        return;
      }
      // 跨页的第一槽可能是空白占位页（-2）→ 取本跨页第一个有意义的数据页
      const v0: number = 2 * s;
      let p: number = this.dataOfV(v0);
      if (p < 0) {
        p = this.dataOfV(v0 + 1);
      }
      if (p < 0) {
        p = 0;
      }
      this.page = p;
      this.saveProgress(p);
      this.warmAhead();
      Logger.d(TAG, `翻到跨页 ${s + 1}/${this.spreadCount()}`
        + `（第 ${p + 1} 页起 / 共 ${this.total} 页，虚拟页数 ${this.vTotal()}，模式${this.mode}）`);
      this.bumpReset();
      if (s >= this.spreadCount() - 1) {
        this.ensureChapters().then(() => {
          Logger.i(TAG, '已到本话最后一页');
          this.hintEndOnce();
        });
      }
    })
  }

  /**
   * 一个跨页（`SpreadBook`：两页紧贴 + 书脊效果）。
   *
   * 跨页只负责静止时的双页贴合与书脊效果，翻页走 Swiper 原生平移。
   * 槽位参数走 `dataOfV()`：可能是数据页下标、`SPREAD_BLANK`（空白占位页）
   * 或 `-1`（越过末页，没有这一页）。
   */
  @Builder
  spreadItem(s: number, viewIdx: number) {
    SpreadBook({
      winW: this.winWidth > 0 ? this.winWidth : 800,
      winH: this.winHeight > 0 ? this.winHeight : 640,
      // 两槽各自的宽度：按每页真实比例满高算，两页才会真正贴在一起
      wStatic: this.slotWA(s),
      wSecond: this.slotWB(s),
      spineRight: this.mode === 2,
      // 静止槽恒为本跨页的前半页：左开本在左槽、右开本在右槽；
      // 另一槽是本跨页的后半页，也就是翻页时被掀起来的那张纸
      staticPage: this.dataOfV(2 * s),
      secondPage: this.dataOfV(2 * s + 1),
      spineShadow: this.spineShadow,
      resetToken: this.resetToken,
      urlOf: (d: number) => this.urls.urlOf(this.urls.getData(d), d),
      isLoading: (d: number) => !this.urls.isDone(d) && !this.urls.isFailed(d),
      isFailed: (d: number) => this.urls.isFailed(d),
      isPending: (d: number) => !this.urls.isDone(d) && !this.urls.isFailed(d)
        && Mhg.isMhg(this.param.pathWord)
        && Mhg.localPage(this.param.pathWord, this.param.chapterUuid, d).length === 0,
      onShownAt: (d: number) => {
        this.armData(d);
      },
      onLoadedAt: (d: number, e?: ImageLoadedEvent) => {
        this.loadedData(d, e);
      },
      onFailedAt: (d: number, e: ImageError) => {
        this.failedData(d, e);
      },
      onRetryAt: (d: number) => {
        this.retryData(d);
      },
      onZoom: (z: boolean) => {
        this.onZoomState(z);
      },
      onTapPage: () => {
        this.chrome = !this.chrome;
      }
    })
  }

  @Builder
  topBar() {
    Row({ space: Ui.SPACE_MD }) {
      SymbolGlyph($r('sys.symbol.chevron_left'))
        .fontSize(22)
        .fontColor([$r('app.color.text_primary')])
        .onClick(() => {
          this.stack.pop();
        })
      Column({ space: 2 }) {
        Text(this.pages !== undefined ? this.pages.comicName : this.param.comicName)
          .fontSize(Ui.FONT_CAPTION)
          .fontColor($r('app.color.text_secondary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.pages !== undefined && this.pages.chapterName.length > 0
          ? this.pages.chapterName : this.param.chapterName)
          .fontSize(Ui.FONT_BODY)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      // ── 横屏双页的两个版式开关（只在这块形态下出现，竖排/单页用不上）──
      // 「双书」：第一页前插入 / 取消一张空白页（修"开头多一页 → 跨页被劈开"）
      if (this.isPadSpread()) {
        Stack({ alignContent: Alignment.Center }) {
          // 图标用已核对的 `sys.symbol.book`（`book_fill` 在本机 sysResource 里
          // 不存在，写错名编译期就会报 "Unknown resource name"）；
          // "已插入"靠品牌色 + 文案提示表达，不再依赖第二个图标。
          SymbolGlyph($r('sys.symbol.book'))
            .fontSize(20)
            .fontColor([this.blankHead
              ? $r('app.color.brand_primary') : $r('app.color.text_primary')])
        }
        .width(40)
        .height(40)
        .onClick(() => {
          this.toggleBlankHead();
        })

        // 「眼睛」：显隐两页之间的拟真书脊阴影
        Stack({ alignContent: Alignment.Center }) {
          SymbolGlyph(this.spineShadow ? Icons.eye : $r('sys.symbol.eye_slash'))
            .fontSize(20)
            .fontColor([this.spineShadow
              ? $r('app.color.text_primary') : $r('app.color.text_tertiary')])
        }
        .width(40)
        .height(40)
        .onClick(() => {
          this.toggleSpineShadow();
        })
      }

      // 按钮统一 40vp 方框（=140px，与 HDS 标题栏的返回键同一命中区尺寸）：
      // 裸 SymbolGlyph 只有 70px 宽，手指很难点中。
      // 翻页方式 / 翻页动画 / 下载 已收进最右侧的「更多」（四点在）面板。

      Stack({ alignContent: Alignment.Center }) {
        SymbolGlyph(Icons.comment)
          .fontSize(20)
          .fontColor([$r('app.color.text_primary')])
      }
      .width(40)
      .height(40)
      .onClick(() => {
        this.sheetKind = 1;
        this.showSheet = true;
      })

      Stack({ alignContent: Alignment.Center }) {
        SymbolGlyph($r('sys.symbol.list_bullet'))
          .fontSize(20)
          .fontColor([$r('app.color.text_primary')])
      }
      .width(40)
      .height(40)
      .onClick(() => {
        this.sheetKind = 0;
        this.showSheet = true;
        this.ensureChapters();
      })

      // 「重载本章」（仅其他图源）：清掉这一话的本地缓存重新探测 —— 页数识别成
      // 1 页、缓存串了别的漫画时，用户不用重装 App，点一下就能重来。
      if (Mhg.isMhg(this.param.pathWord) && !this.readingLocal) {
        Stack({ alignContent: Alignment.Center }) {
          SymbolGlyph(Icons.refresh)
            .fontSize(20)
            .fontColor([$r('app.color.text_primary')])
        }
        .width(40)
        .height(40)
        .onClick(() => {
          this.reloadMhgChapter();
        })
      }

      // 「更多」（官方四点在）：底部弹出阅读设置面板 —— 下载 / 翻页模式 / 翻页动画
      Stack({ alignContent: Alignment.Center }) {
        SymbolGlyph($r('sys.symbol.dot_grid_2x2'))
          .fontSize(20)
          .fontColor([$r('app.color.text_primary')])
      }
      .width(40)
      .height(40)
      .onClick(() => {
        this.sheetKind = 3;
        this.showSheet = true;
      })
    }
    .width('100%')
    .padding({
      left: Ui.PAGE_PAD,
      right: Ui.PAGE_PAD,
      top: this.topInset + Ui.SPACE_SM,
      bottom: Ui.SPACE_SM
    })
    .backgroundColor($r('app.color.glass_fallback'))
    .backdropBlur(20)
  }

  @Builder
  bottomBar() {
    Column({ space: Ui.SPACE_SM }) {
      // —— 次要动作：保存到相册 / 书签 ——
      // 放在底栏而不是顶栏：顶栏已经有「目录 / 吐槽 / 更多」三个按钮，
      // 再加两个 40vp 命中区会把书名挤到不足 30vp（手机 360vp 屏）。
      Row({ space: Ui.SPACE_LG }) {
        Row({ space: 6 }) {
          SymbolGlyph($r('sys.symbol.square_and_arrow_down'))
            .fontSize(18)
            .fontColor([$r('app.color.text_primary')])
          Text($r('app.string.reader_save'))
            .fontSize(Ui.FONT_CAPTION)
            .fontColor($r('app.color.text_primary'))
        }
        .padding({ left: 14, right: 14, top: 8, bottom: 8 })
        .borderRadius(18)
        .backgroundColor($r('app.color.tag_bg'))
        .opacity(this.saving ? 0.5 : 1)
        .onClick(() => {
          this.onSave();
        })

        Row({ space: 6 }) {
          SymbolGlyph(this.hasBm() ? $r('sys.symbol.bookmark_fill') : $r('sys.symbol.bookmark'))
            .fontSize(18)
            .fontColor([this.hasBm() ? $r('app.color.brand_primary') : $r('app.color.text_primary')])
          Text($r('app.string.bm_btn'))
            .fontSize(Ui.FONT_CAPTION)
            .fontColor(this.hasBm() ? $r('app.color.brand_primary') : $r('app.color.text_primary'))
        }
        .padding({ left: 14, right: 14, top: 8, bottom: 8 })
        .borderRadius(18)
        .backgroundColor($r('app.color.tag_bg'))
        .onClick(() => {
          this.onBookmark();
        })
      }
      .width('100%')
      .justifyContent(FlexAlign.Center)

      // ── 跳页滑条（大几百页的章节靠它）──
      // 只在多页时出现；拖动中只预览页码，松手才加载目标页（见 `jumpBar`）
      if (this.total > 1) {
        this.jumpBar()
      }

      Row({ space: Ui.SPACE_LG }) {
        Column({ space: 2 }) {
          SymbolGlyph($r('sys.symbol.chevron_left'))
            .fontSize(20)
            .fontColor([$r('app.color.text_primary')])
          Text($r('app.string.reader_prev_chapter'))
            .fontSize(Ui.FONT_CAPTION)
            .fontColor($r('app.color.text_secondary'))
        }
        .layoutWeight(1)
        .onClick(() => {
          this.prev();
        })

        Text(this.pageLabel())
          .fontSize(Ui.FONT_BODY)
          .fontColor($r('app.color.text_primary'))

        Column({ space: 2 }) {
          SymbolGlyph($r('sys.symbol.chevron_right'))
            .fontSize(20)
            .fontColor([$r('app.color.text_primary')])
          Text($r('app.string.reader_next_chapter'))
            .fontSize(Ui.FONT_CAPTION)
            .fontColor($r('app.color.text_secondary'))
        }
        .layoutWeight(1)
        .onClick(() => {
          this.next();
        })
      }
      .width('100%')
    }
    .width('100%')
    .padding({
      left: Ui.PAGE_PAD,
      right: Ui.PAGE_PAD,
      top: Ui.SPACE_SM,
      bottom: this.bottomInset + Ui.SPACE_MD
    })
    .backgroundColor($r('app.color.glass_fallback'))
    .backdropBlur(20)
  }

  @Builder
  chapterSheet() {
    Column() {
      Row() {
        Text($r('app.string.reader_chapter_list'))
          .fontSize(Ui.FONT_TITLE)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
          .layoutWeight(1)
        SymbolGlyph($r('sys.symbol.xmark'))
          .fontSize(18)
          .fontColor([$r('app.color.text_tertiary')])
          .onClick(() => {
            this.showSheet = false;
          })
      }
      .width('100%')
      .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD, top: Ui.SPACE_LG, bottom: Ui.SPACE_MD })

      if (this.loadingChapters) {
        LoadingView()
      } else if (this.chapters.length === 0) {
        EmptyView({ text: $r('app.string.detail_no_chapter') })
      } else {
        List({ space: 0 }) {
          ForEach(this.chapters, (c: Chapter) => {
            ListItem() {
              Row({ space: Ui.SPACE_SM }) {
                Text(c.name)
                  .fontSize(Ui.FONT_BODY)
                  .fontColor(c.uuid === this.param.chapterUuid
                    ? $r('app.color.brand_primary') : $r('app.color.text_primary'))
                  .fontWeight(c.uuid === this.param.chapterUuid ? FontWeight.Bold : FontWeight.Normal)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                // 已下载完成 → 标题后一个粉色对勾（离线可读的标记）
                // key 里带"是否已下载"：下载完成那一刻本行重建、对勾出现
                if (Downloads.isDone(c.uuid)) {
                  SymbolGlyph($r('sys.symbol.checkmark'))
                    .fontSize(16)
                    .fontColor([$r('app.color.brand_primary')])
                }
                if (c.uuid === this.param.chapterUuid) {
                  Text($r('app.string.reader_current'))
                    .fontSize(Ui.FONT_CAPTION)
                    .fontColor($r('app.color.brand_primary'))
                }
                Blank()
              }
              .width('100%')
              .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD, top: Ui.SPACE_MD, bottom: Ui.SPACE_MD })
              .onClick(() => {
                this.goChapter(c);
              })
            }
          }, (c: Chapter) => `${c.uuid}-${Downloads.isDone(c.uuid) ? 1 : 0}`)

          ListItem() {
            Column().width('100%').height(this.bottomInset + Ui.SPACE_XL)
          }
        }
        .width('100%')
        .layoutWeight(1)
        .scrollBar(BarState.Off)
      }
    }
    .width('100%')
    .height('100%')
  }

  /**
   * 下载范围选择弹层（sheetKind=2）。
   *
   * 两个 `Select`（从 / 到）直接列全部章节名 —— 章节是有限集合（最多几百话），
   * 下拉列表里滚动选择比"滑两个转轮"更精确。起止互相钳制（选了起点跑到终点后面，
   * 终点跟着走），底部实时预览"将下载 N 话"，确认后关掉弹层、汇总入队。
   */
  @Builder
  rangeSheet() {
    Column() {
      Row() {
        Text($r('app.string.reader_dl_custom'))
          .fontSize(Ui.FONT_TITLE)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
          .layoutWeight(1)
        SymbolGlyph($r('sys.symbol.xmark'))
          .fontSize(18)
          .fontColor([$r('app.color.text_tertiary')])
          .onClick(() => {
            this.showSheet = false;
          })
      }
      .width('100%')
      .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD, top: Ui.SPACE_LG, bottom: Ui.SPACE_MD })

      Row({ space: Ui.SPACE_MD }) {
        Text($r('app.string.reader_dl_from'))
          .fontSize(Ui.FONT_BODY)
          .fontColor($r('app.color.text_secondary'))
          .width(32)
        Select(this.chapterOptions)
          .selected(this.rangeFrom)
          .value(this.chapterName(this.rangeFrom))
          .font({ size: Ui.FONT_BODY })
          .layoutWeight(1)
          .onSelect((index: number, value: string) => {
            this.rangeFrom = index;
            if (this.rangeTo < index) {
              this.rangeTo = index;
            }
          })
      }
      .width('100%')
      .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD, top: Ui.SPACE_SM, bottom: Ui.SPACE_SM })

      Row({ space: Ui.SPACE_MD }) {
        Text($r('app.string.reader_dl_to'))
          .fontSize(Ui.FONT_BODY)
          .fontColor($r('app.color.text_secondary'))
          .width(32)
        Select(this.chapterOptions)
          .selected(this.rangeTo)
          .value(this.chapterName(this.rangeTo))
          .font({ size: Ui.FONT_BODY })
          .layoutWeight(1)
          .onSelect((index: number, value: string) => {
            this.rangeTo = index;
            if (this.rangeFrom > index) {
              this.rangeFrom = index;
            }
          })
      }
      .width('100%')
      .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD, top: Ui.SPACE_SM, bottom: Ui.SPACE_SM })

      // 实时预览：将下载 N 话
      Text(`将下载 ${Math.abs(this.rangeTo - this.rangeFrom) + 1} 话`
        + `：${this.chapterName(Math.min(this.rangeFrom, this.rangeTo))}`
        + ` ~ ${this.chapterName(Math.max(this.rangeFrom, this.rangeTo))}`)
        .fontSize(Ui.FONT_CAPTION)
        .fontColor($r('app.color.text_secondary'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')
        .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD, top: Ui.SPACE_MD, bottom: Ui.SPACE_MD })

      Button($r('app.string.reader_dl_confirm'))
        .width('100%')
        .height(44)
        .margin({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD, top: Ui.SPACE_SM })
        .onClick(() => {
          this.confirmRange();
        })
    }
    .width('100%')
    .height('100%')
  }

  /**
   * 阅读设置面板（顶栏四点「更多」打开）。
   *
   * - 下载：点整行弹菜单（本话 / 全部章节 / 范围…；"范围"会切到 rangeSheet）
   * - 翻页模式：竖排滚动 / 左滑翻页 / 右滑翻页（点选直接生效，统一走 Swiper 平移）
   */
  @Builder
  readSettingsSheet() {
    Column() {
      Row() {
        Text($r('app.string.reader_settings'))
          .fontSize(Ui.FONT_TITLE)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
          .layoutWeight(1)
        SymbolGlyph($r('sys.symbol.xmark'))
          .fontSize(18)
          .fontColor([$r('app.color.text_tertiary')])
          .onClick(() => {
            this.showSheet = false;
          })
      }
      .width('100%')
      .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD, top: Ui.SPACE_LG, bottom: Ui.SPACE_MD })

      // 下载（点击整行后弹菜单选择）
      Row() {
        Text($r('app.string.reader_dl_title'))
          .fontSize(Ui.FONT_BODY)
          .fontColor($r('app.color.text_primary'))
        Column().layoutWeight(1)
        Text($r('app.string.reader_dl_hint'))
          .fontSize(Ui.FONT_CAPTION)
          .fontColor($r('app.color.text_tertiary'))
        SymbolGlyph($r('sys.symbol.chevron_right'))
          .fontSize(16)
          .fontColor([$r('app.color.text_tertiary')])
      }
      .width('100%')
      .padding({
        left: Ui.PAGE_PAD,
        right: Ui.PAGE_PAD,
        top: Ui.SPACE_MD,
        bottom: Ui.SPACE_MD
      })
      .bindMenu(this.dlMenu())

      Divider().color($r('app.color.divider_color')).margin({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD })

      // 翻页模式
      Column({ space: Ui.SPACE_SM }) {
        Text($r('app.string.settings_reader_mode'))
          .fontSize(Ui.FONT_CAPTION)
          .fontColor($r('app.color.text_secondary'))
          .width('100%')
        Row({ space: Ui.SPACE_SM }) {
          FilterChip({
            label: $r('app.string.reader_mode_scroll'),
            active: this.mode === 0,
            onTap: () => {
              this.setPageMode(0);
            }
          })
          FilterChip({
            label: $r('app.string.reader_mode_page'),
            active: this.mode === 1,
            onTap: () => {
              this.setPageMode(1);
            }
          })
          FilterChip({
            label: $r('app.string.reader_mode_page_rtl'),
            active: this.mode === 2,
            onTap: () => {
              this.setPageMode(2);
            }
          })
        }
        .width('100%')
      }
      .width('100%')
      .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD, top: Ui.SPACE_MD })

      Blank()
    }
    .width('100%')
    .height('100%')
  }

  /**
   * 弹层内容分发 —— 见 `showSheet` 的说明：一个组件只能挂一个 `bindSheet`。
   *
   * `CommentList` 用 `chapterUuid` 当 key：翻到别的话再打开，它会被重建并重新拉，
   * 不会把上一话的吐槽留在屏幕上。
   */
  @Builder
  sheetBody() {
    if (this.sheetKind === 1) {
      CommentList({
        chapterUuid: this.param.chapterUuid,
        onClose: () => {
          this.showSheet = false;
        }
      })
    } else if (this.sheetKind === 2) {
      this.rangeSheet()
    } else if (this.sheetKind === 3) {
      this.readSettingsSheet()
    } else {
      this.chapterSheet()
    }
  }

  build() {
    NavDestination() {
      Stack({ alignContent: Alignment.TopStart }) {
        if (this.state === 1) {          LoadingView({ text: $r('app.string.reader_loading_images') })
        } else if (this.state === 3) {
          ErrorView({
            text: $r('app.string.reader_failed'),
            detail: this.err,
            onRetry: () => { this.load(); }
          })
        } else if (this.state === 4) {
          EmptyView({ text: $r('app.string.detail_no_chapter') })
        } else if (this.state === 5) {
          Column({ space: Ui.SPACE_MD }) {
            Text($r('app.string.filter_blocked_title'))
              .fontSize(18)
              .fontWeight(FontWeight.Bold)
              .fontColor($r('app.color.text_primary'))
            Text($r('app.string.filter_blocked_reason'))
              .fontSize(Ui.FONT_BODY)
              .fontColor($r('app.color.text_secondary'))
              .textAlign(TextAlign.Center)
          }
          .width('100%')
          .height('100%')
          .justifyContent(FlexAlign.Center)
          .padding({ left: Ui.PAGE_PAD * 2, right: Ui.PAGE_PAD * 2 })
        } else if (this.mode === 0) {
          this.scrollMode()
        } else if (this.isPadSpread()) {
          // 平板横屏：横向阅读改成双页跨页（"仿真书页"）
          this.spreadMode()
        } else {
          this.pageMode()
        }

        // 点空白的处理已经挂到 scrollMode 的 List / pageMode 的 Swiper 上。
        // 这里**不要再放全屏覆盖层**：带 onClick 的全屏节点会吃掉拖拽手势。

        if (this.chrome && this.state === 2) {
          Column() {
            this.topBar()
            // 中间这块只是把底栏顶到底部用的**撑高占位**，本身没有任何交互。
            // 必须显式声明"不参与命中测试"，否则它会连同外层一起吃掉滑动/点击。
            Column()
              .layoutWeight(1)
              .hitTestBehavior(HitTestMode.None)
            this.bottomBar()
          }
          .width('100%')
          .height('100%')
          // ★ 工具栏是**盖在图片上的全屏层**，而 `HitTestMode.Default` 的语义是
          //   "自身与子节点响应命中测试，**阻塞兄弟节点**"（见 enums.d.ts:3292 的
          //   HitTestMode 注释）。Stack 里它压在 List 上面 → 拖动、点击全部被它吃掉，
          //   现象就是"漫画页不能拖动、点空白也不切换工具栏"。
          //   实测证据：点屏幕中央后 dumpLayout，工具栏依旧在，说明点击没传到 List。
          //   `Transparent` 的语义是"自身与子节点响应，且**不阻塞兄弟节点**"，
          //   于是手势能同时到达下面的 List —— 空处点击切工具栏、拖动翻页都回来了；
          //   而顶栏/底栏按钮自己的 onClick 优先级更高，会先被识别并独占这次触摸。
          .hitTestBehavior(HitTestMode.Transparent)
        }

        // 手动旋转按钮：阅读页也需要（横屏双页时常被旋转锁定挡住）。
        // 直接挂根 Stack，.position 才以整页为参照系。
        RotateHintButton()
      }
      .width('100%')
      .height('100%')
      .backgroundColor($r('app.color.reader_background'))
      // 末页再滑一次 → 下一话（判定见 `onReaderTouch`；onTouch 不抢手势）
      .onTouch((e: TouchEvent) => {
        this.onReaderTouch(e);
      })
      // ★ 书签面板挂在**内容层的 Stack** 上：NavDestination 那一个已经被目录/吐槽/
      //   下载范围/阅读设置占用了（一个组件只能挂一个 bindSheet）。
      .bindSheet($$this.showBm, this.bookmarkSheet(), {
        height: 400,
        dragBar: true,
        backgroundColor: $r('app.color.page_background'),
        showClose: false
      })
    }
    .hideTitleBar(true)
    .backgroundColor($r('app.color.reader_background'))
    // `goChapter()` 走 replacePath 复用同一个组件实例，`aboutToAppear` 未必再触发；
    // 每次这一页重新露出来时比对话次，不一致才重新拉图。
    .onShown(() => {
      // 复用实例换章节 / 从遮挡页返回也会触发，幂等重压隐藏状态栏（内部有守卫）
      ImmersiveWindow.setBarsHidden(true);
      if (this.loadedUuid !== this.param.chapterUuid) {
        this.load();
      }
    })
    .bindSheet($$this.showSheet, this.sheetBody(), {
      // 下载范围弹层内容少、阅读设置面板（模式/动画/柔软度）固定高度；目录/吐槽吃满整屏
      height: this.sheetKind === 2 ? 360 : (this.sheetKind === 3 ? 500 : SheetSize.LARGE),
      dragBar: true,
      backgroundColor: $r('app.color.page_background'),
      showClose: false
    })
  }
}