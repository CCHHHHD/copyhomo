import { LocalLibrary, LocalRecord, AppSettings } from '../state/Store';
import { Downloads, DownloadGroup, DownloadRecord } from '../state/Downloads';
import { Follow, FollowRec } from '../state/Follow';
import { Bookmark, Bookmarks } from '../state/Bookmarks';
import { SrQueue, SrStatus, SrTask } from '../state/SrQueue';
import { SrLibrary } from '../state/SrLibrary';
import { SrDialog } from '../components/SrDialog';
import { promptAction } from '@kit.ArkUI';
import { Ui } from '../common/Ui';
import { Logger } from '../common/Logger';
import { ImmersiveWindow } from '../common/ImmersiveWindow';
import { DeviceForm } from '../common/DeviceForm';
import { Comic, Tag, ComicDetail, ChapterList } from '../model/Models';
import { DlParam, DetailParam, ReaderParam, Routes } from '../navigation/Routes';
import { CoverCard, CoverImage } from '../components/ComicViews';
import { ExportSheet } from '../components/ExportSheet';
import { ShelfSegBar, SHELF_SEG_BAR_GAP, SHELF_SEG_TOTAL_H } from '../components/ShelfSegBar';
import { edgeFadeBands } from '../components/EdgeFade';
import { EmptyView, TopSpacer, BottomSpacer } from '../components/StateViews';
import { ImportUrlDialog } from '../components/ImportUrlDialog';
import { Mhg, MhgOut } from '../api/MhgApi';
import { ContentFilter } from '../logic/ContentFilter';

const TAG: string = 'Library';

/**
 * 平板横屏"某一栏展开成整页"的状态（-1 = 三栏并排）。
 *
 * 走 AppStorage 是为了让 `Index` 的 `onBackPress` 也能复位它 ——
 * 展开态点进漫画再返回，若触摸事件被拦（真机现场），至少系统返回键能退出来。
 */
export const PAD_FOCUS_KEY: string = 'cmhPadFocus';

/**
 * 书架（本地）。
 *
 * ★ 这一页里的数据全部来自本机（`LocalLibrary` / `Downloads`），不发任何网络请求：
 *   站点的云端历史与订阅接口在没有登录时一律 401，而用户可能永远不登录。
 *   所以本地那份是必需的数据源，不是缓存 —— 断网时这一页必须照常可用。
 *
 * ## 三种形态
 *
 * - **手机**：单栏 + 悬浮「订阅/历史/下载」分段栏（历史版式不动）。
 * - **平板竖屏**：同排版，但内容按屏宽放大（订阅网格 3→5 列、行内封面
 *   56→~74vp、字号随动），免得 800vp 宽的屏上封面又小又空。
 * - **平板横屏**：订阅 / 历史 / 下载三栏并排（参考设计图），每栏一张圆角卡片、
 *   各自滚动，栏头常驻（不再需要分段栏切换）。
 *
 * ## 顶栏与悬浮分段栏（手机）
 *
 * - **顶部状态栏/标题栏**：与其他页共用系统 `HdsNavigation` 标题栏
 *   （`HdsBars.titleBar`）—— "书架"标题 + 系统沉浸光感 + 滚动渐变模糊，
 *   与首页完全一致（注意 `Index` 已把本页的滚动容器接进 `bindToScrollable`，
 *   所以渐变模糊跟手）。
 * - **「订阅 / 历史 / 下载」分段栏**：**不跟随滚动**的独立悬浮控件
 *   （`components/ShelfSegBar`）—— 它悬浮在标题栏下方，系统材质在标题栏
 *   之外拿不到（API 26 范围限制），所以用 `backgroundEffect` 自绘玻璃绕过去。
 */
@Component
export struct LibraryScreen {
  stack: NavPathStack = new NavPathStack();
  /**
   * 四个滚动容器的 scroller（订阅 Grid / 历史 List / 下载 List / 书签 List 各一）。
   * ★ 由 `Index` 传入并交给 `bindToScrollable` —— 标题栏的滚动渐变模糊
   *   就是靠这个绑定跟手的；不传的话这一页的顶栏会"一直没效果"。
   *   平板横屏的三栏复用这一组（各栏各用各的）。
   */
  scrollers: Array<Scroller> = [new Scroller(), new Scroller(), new Scroller(), new Scroller()];
  /**
   * 平板横屏"单栏展开"专用的一组 Scroller。
   *
   * ★ 不能和上面的三栏共用：同一个 `Scroller` 被两个 List/Grid 同时绑定时，
   *   旧节点还没销毁、新节点已经挂上，真机上会出现"滚动没反应、整页像卡住"。
   *   三栏 ↔ 展开来回切时这一组保证互不干扰。
   */
  private padScrollers: Array<Scroller> = [
    new Scroller(), new Scroller(), new Scroller(), new Scroller()
  ];

  @StorageProp(ImmersiveWindow.KEY_TOP) topInset: number = 0;
  @StorageProp(ImmersiveWindow.KEY_BOTTOM) bottomInset: number = 0;
  @StorageProp(ImmersiveWindow.KEY_W) winW: number = 0;
  @StorageProp(ImmersiveWindow.KEY_H) winH: number = 0;
  @StorageProp(AppSettings.KEY_DISPLAY_MODE) displayMode: number = 0;
  @StorageProp(LocalLibrary.APP_COLLECT) @Watch('onShelfChanged') collectVersion: number = 0;
  @StorageProp(LocalLibrary.APP_HISTORY) @Watch('onShelfChanged') historyVersion: number = 0;
  /** 下载记录/进度一变（`Downloads.bump`）就刷新本页 */
  @StorageProp(Downloads.APP_KEY) @Watch('onShelfChanged') downloadVersion: number = 0;
  /** 追更/书签表变化也要刷新（角标与书签栏） */
  @StorageProp(Follow.APP_KEY) @Watch('onShelfChanged') followVersion: number = 0;
  @StorageProp(Bookmarks.APP_KEY) @Watch('onShelfChanged') bookmarkVersion: number = 0;

  /** 0 = 订阅，1 = 历史，2 = 下载，3 = 书签（仅手机形态使用；平板横屏默认三栏同显） */
  @State private tab: number = 0;
  @State private collects: Array<LocalRecord> = [];
  @State private history: Array<LocalRecord> = [];
  /** 下载按**漫画**收归（点进去才是这本的章节列表，见 DownloadChaptersPage） */
  @State private groups: Array<DownloadGroup> = [];
  /** 有失败/暂停的下载任务（"全部继续"按钮的显示条件） */
  @State private dlPending: boolean = false;
  /** 书签（跨作品，最近创建的在前） */
  @State private marks: Array<Bookmark> = [];
  /**
   * 平板横屏：把某一栏**展开成整页**（-1 = 三栏并排）。
   *
   * 三栏并排在 800vp 的屏上每栏只有 250vp，封面挤成一列、书名叠字，什么都看不清；
   * 点栏头就把它铺满整页，点「返回三栏」再回来。
   */
  /**
   * 平板横屏：把某一栏**展开成整页**（-1 = 三栏并排）。
   *
   * 三栏并排在 800vp 的屏上每栏只有 250vp，封面挤成一列、书名叠字，什么都看不清；
   * 点栏头就把它铺满整页，点「返回三栏」再回来。
   *
   * ★ 用 `@StorageLink` 而不是 `@State`：`Index` 的 `onBackPress` 也要能把它复位
   *   （系统返回键 / 侧滑返回）。真机上有过"从展开态点进漫画，返回后点左上角
   *   箭头没反应、整页卡在单栏"的现场 —— 只要还有一个不依赖触摸的退出口，
   *   就不会把用户困在这一层。
   */
  @StorageLink(PAD_FOCUS_KEY) padFocus: number = -1;

  // ---------------------------------------------------------------- 导出
  /** 导出面板是否打开 */
  @State private showExport: boolean = false;
  /** 面板对应的那本漫画（打开面板前赋值；builder 在打开时读取） */
  @State private exportTarget: DownloadGroup | undefined = undefined;

  // ---------------------------------------------------------------- GPU 超分
  /** 点"超分"的那本（弹窗打开前赋值；弹窗 builder 在 open 时读取） */
  @State private srTarget: DownloadGroup | undefined = undefined;
  @State private srStatus: SrStatus = new SrStatus();
  /** 超分进度版本（`SrQueue.bump` 触发刷新） */
  @StorageProp(SrQueue.APP_KEY) @Watch('onSrChanged') srVersion: number = 0;
  /** 已提示过的完成时间（防重复 toast） */
  private lastSrDone: number = 0;

  private srDialog: CustomDialogController = new CustomDialogController({
    builder: SrDialog({
      group: this.srTarget,
      onStart: (scale: number, recs: Array<DownloadRecord>) => {
        this.startSr(scale, recs);
      }
    }),
    autoCancel: true,
    alignment: DialogAlignment.Center,
    width: '86%'
  });

  // ---------------------------------------------------------------- 导入链接
  /**
   * 「导入作品链接」弹窗。
   *
   * 其他图源有一部分作品站内搜不到（下架/合并/只有直链），但订阅过或留着 URL
   * 的人打开链接就能看 —— 没有这个入口就永远没法加进书架。
   */
  private importDlg: CustomDialogController = new CustomDialogController({
    builder: ImportUrlDialog({
      onSubmit: (raw: string) => {
        this.importUrl(raw);
      }
    }),
    autoCancel: true,
    alignment: DialogAlignment.Center,
    width: '86%'
  });

  /**
   * 导入一本作品：解析编号 → 拉详情（拿书名/封面/作者）→ 写订阅 + 追更。
   *
   * ★ 走「订阅」而不是只加个书签：订阅是书架上的入口，追更才能看"又更新了几话"。
   *   两者都写，导入之后就是一个完整的书架条目。
   */
  private async importUrl(raw: string): Promise<void> {
    const pathWord: string = Mhg.parseLink(raw);
    if (pathWord.length === 0) {
      promptAction.showToast({ message: '没认出作品编号，请粘贴作品页链接', duration: 2000 });
      return;
    }
    if (LocalLibrary.isCollected(pathWord)) {
      promptAction.showToast({ message: '这本已经在书架里了', duration: 1600 });
      return;
    }
    promptAction.showToast({ message: '正在读取作品信息…', duration: 1500 });
    const got: MhgOut<ComicDetail> = await Mhg.detail(pathWord);
    const detail: ComicDetail | undefined = got.value;
    if (detail === undefined) {
      promptAction.showToast({
        message: got.fail.length > 0 ? got.fail : '读取作品信息失败，检查网络后再试',
        duration: 2400
      });
      return;
    }
    if (detail.name.length === 0) {
      promptAction.showToast({ message: '这个页面没有解析出作品名', duration: 2000 });
      return;
    }
    if (ContentFilter.isAdultDetail(detail)) {
      ContentFilter.block(pathWord, detail.name);
      promptAction.showToast({ message: '该作品已被内容过滤屏蔽', duration: 2000 });
      return;
    }
    LocalLibrary.toggleCollect(pathWord, detail.name, detail.cover, detail.authorText);
    // 章节总数只用于追更角标的基线；拿不到就当 0（下次进详情页会补）
    const cl: ChapterList = await Mhg.chapters(pathWord, 0);
    if (!Follow.isOn(pathWord) && cl.total > 0) {
      Follow.toggle(pathWord, detail.name, detail.cover, cl.total);
    }
    this.pull();
    Logger.i(TAG, `导入链接：${pathWord} → 《${detail.name}》${cl.total} 话`);
    promptAction.showToast({
      message: `已导入《${detail.name}》${cl.total > 0 ? `（${cl.total} 话）` : ''}`,
      duration: 2000
    });
  }

  private onSrChanged(): void {
    this.srStatus = SrQueue.current();
    // 超分进度/完成 → 刷新列表（新出现的"XX-超分"组要上屏）
    this.pull();
    if (!this.srStatus.active && this.srStatus.finishedAt > this.lastSrDone) {
      this.lastSrDone = this.srStatus.finishedAt;
      const ok: number = this.srStatus.pageDone - this.srStatus.failed;
      promptAction.showToast({
        message: `${this.srStatus.comicName} 超分完成：${ok}/${this.srStatus.pageTotal} 页`
          + (this.srStatus.failed > 0 ? `（失败 ${this.srStatus.failed}）` : ''),
        duration: 2400
      });
    }
  }

  private startSr(scale: number, recs: Array<DownloadRecord>): void {
    Logger.i(TAG, `startSr 回调到达：scale=${scale} 章节=${recs.length}`);
    if (SrQueue.isActive()) {
      promptAction.showToast({ message: $r('app.string.sr_busy'), duration: 1800 });
      return;
    }
    const t: SrTask = new SrTask();
    t.pathWord = recs[0].pathWord;
    t.comicName = recs[0].comicName;
    t.recs = recs;
    t.scale = scale;
    if (SrQueue.enqueue(t)) {
      promptAction.showToast({ message: $r('app.string.sr_started'), duration: 1600 });
    } else {
      promptAction.showToast({ message: $r('app.string.sr_busy'), duration: 1800 });
    }
  }

  aboutToAppear(): void {
    Logger.i(TAG, '进入书架页');
    this.pull();
    // 追更检查：进书架就顺手查一次"又更新了几话"。
    // `refresh(false)` 内部有 10 分钟节流 + 串行节流，不会每次切页都打一串请求。
    Follow.refresh(false).then(() => {
      this.pull();
    });
  }

  /** 书架/下载变了（增删、进度、内容过滤清条目）就重新取一份快照 */
  private onShelfChanged(): void {
    this.pull();
  }

  private pull(): void {
    this.collects = LocalLibrary.collectList().slice();
    this.history = LocalLibrary.historyList().slice();
    this.marks = Bookmarks.all().slice();
    // 下载组 + "XX-超分"组：超分组紧跟同名的原版组（独立栏目，互不干预）
    const base: Array<DownloadGroup> = Downloads.grouped();
    const sr: Array<DownloadGroup> = SrLibrary.groups();
    const merged: Array<DownloadGroup> = [];
    for (let i = 0; i < base.length; i++) {
      merged.push(base[i]);
      for (let j = 0; j < sr.length; j++) {
        if (sr[j].pathWord === base[i].pathWord) {
          merged.push(sr[j]);
        }
      }
    }
    // 兜底：原版已删除但超分还在的
    for (let j = 0; j < sr.length; j++) {
      let found: boolean = false;
      for (let i = 0; i < base.length; i++) {
        if (base[i].pathWord === sr[j].pathWord) {
          found = true;
          break;
        }
      }
      if (!found) {
        merged.push(sr[j]);
      }
    }
    this.groups = merged;
    this.dlPending = Downloads.hasPending();
    Logger.i(TAG, `书架刷新：订阅 ${this.collects.length}，历史 ${this.history.length}，`
      + `下载组 ${base.length}，超分组 ${sr.length}，书签 ${this.marks.length}，`
      + `追更 ${Follow.all().length}（${Follow.totalNew()} 话待看）`);
  }

  private open(pathWord: string, name: string, cover: string): void {
    const p: DetailParam = new DetailParam();
    p.pathWord = pathWord;
    p.name = name;
    p.cover = cover;
    this.stack.pushPath({ name: Routes.DETAIL, param: p });
  }

  /** 左滑删除的确认与执行：原版删全部下载，超分版删全部产物（都真删本地文件） */
  private confirmDelete(g: DownloadGroup): void {
    const isSr: boolean = g.isSr;
    promptAction.showDialog({
      title: isSr ? '删除超分版' : '删除下载',
      message: isSr
        ? `删除《${g.comicName}》的 ${g.items.length} 话超分产物？原画本与在线阅读不受影响。`
        : `删除《${g.comicName}》的全部 ${g.items.length} 话下载（含本地文件）？`,
      buttons: [
        { text: '取消', color: '#888888' },
        { text: '删除', color: '#E24B4A' }
      ]
    }).then((result: promptAction.ShowDialogSuccessResponse) => {
      if (result.index !== 1) {
        return;
      }
      if (isSr) {
        SrLibrary.removeGroup(g.pathWord);
      } else {
        Downloads.removeGroup(g.pathWord);
      }
      this.pull();
      promptAction.showToast({ message: isSr ? '超分版已删除' : '下载已删除', duration: 1500 });
      Logger.i(TAG, `${isSr ? '超分版' : '下载'}整本删除：${g.pathWord}`);
    });
  }

  /** 进"已下载章节"二级页（按漫画收归后，章节列表在那一层展开） */
  private openDownloads(g: DownloadGroup): void {
    const p: DlParam = new DlParam();
    p.pathWord = g.pathWord;
    p.comicName = g.comicName;
    p.cover = g.cover;
    p.sr = g.isSr;
    this.stack.pushPath({ name: Routes.DL_CHAPTERS, param: p });
  }

  // ---------------------------------------------------------------- 形态与尺寸

  /** 平板横屏（订阅/历史/下载三栏）是否生效 */
  private padLandscape(): boolean {
    return DeviceForm.isPad(this.winW, this.displayMode) && DeviceForm.isLandscape(this.winW, this.winH);
  }

  /**
   * 取第 `slot` 个滚动容器的 scroller。
   *
   * 三栏并排与"单栏展开"是**两套界面**，必须各用一组 Scroller：
   * 同一个实例被两个列表同时绑定会让滚动失效（表现为整页卡住）。
   */
  private sc(slot: number): Scroller {
    if (this.padLandscape() && this.padFocus >= 0) {
      return this.padScrollers[slot];
    }
    return this.scrollers[slot];
  }

  /** 平板竖屏的内容放大系数（手机恒 1） */
  private contentScale(): number {
    return DeviceForm.contentScale(this.winW, this.displayMode);
  }

  /** 行内封面的当前尺寸（手机 56；平板竖屏按屏宽放大） */
  private rowCover(): number {
    return Math.round(56 * this.contentScale());
  }

  /** 行内字号的缩放（比封面系数收敛：封面放大 1.33 倍时字号只放大约 1.16 倍，行高不失衡） */
  private rowFontScale(): number {
    return 1 + (this.contentScale() - 1) * 0.5;
  }

  /** 行内左右缩进：全屏列表用页面边距，平板横屏的栏内收窄 */
  private rowPad(): number {
    return this.padLandscape() ? Ui.SPACE_MD : Ui.PAGE_PAD;
  }

  /** 手机/平板竖屏：订阅网格的列数（手机 3 列不变；平板竖屏 5 列上下） */
  private shelfCols(): number {
    return DeviceForm.gridCols(this.winW - 2 * Ui.PAGE_PAD, Ui.SPACE_MD, 160, 3, 6);
  }

  /** 平板横屏：单个栏内订阅网格的列数（栏宽约屏宽 1/3） */
  private padShelfCols(): number {
    const colW: number = (this.winW - 2 * Ui.PAGE_PAD - 2 * Ui.SPACE_MD) / 3;
    return DeviceForm.gridCols(colW - 2 * Ui.SPACE_MD, Ui.SPACE_MD, 160, 2, 4);
  }

  /** 滚动内容的上边距：让到系统标题栏 + 悬浮分段栏之下（手机形态） */
  private topGap(): number {
    return this.topInset + Ui.TITLE_BAR_H + SHELF_SEG_TOTAL_H;
  }

  /** 悬浮分段栏距屏幕顶的距离（标题栏之下留一点呼吸） */
  private segTop(): number {
    return this.topInset + Ui.TITLE_BAR_H + SHELF_SEG_BAR_GAP;
  }

  // ---------------------------------------------------------------- 订阅

  @Builder
  collectGrid(inset: number, cols: number, topGap: number) {
    // Grid 的构造参数与 List 不同：第一个位置直接就是 Scroller（不是 { scroller } 对象）
    Grid(this.sc(0)) {
      GridItem() {
        // 顶部让位做在滚动内容的首个 item 里（不是给根容器加 padding），
        // 这样列表能滚到顶栏下面，标题栏的滚动渐变模糊才有素材可模糊。
        TopSpacer({ gap: topGap })
      }
      .columnStart(0)
      .columnEnd(cols - 1)

      if (this.collects.length === 0) {
        GridItem() {
          EmptyView({
            text: $r('app.string.library_empty_collect'),
            symbol: $r('sys.symbol.bookmark')
          })
        }
        .columnStart(0)
        .columnEnd(cols - 1)
      }

      // 「导入链接」——搜不到的作品只能靠链接加进来（见 `ImportUrlDialog`）
      GridItem() {
        Row({ space: 6 }) {
          Text('＋')
            .fontSize(Ui.FONT_BODY)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.brand_primary'))
          Text($r('app.string.library_import_url'))
            .fontSize(Ui.FONT_CAPTION)
            .fontColor($r('app.color.brand_primary'))
        }
        .height(36)
        .padding({ left: 14, right: 14 })
        .borderRadius(18)
        .backgroundColor($r('app.color.tag_bg'))
        .onClick(() => {
          this.importDlg.open();
        })
      }
      .columnStart(0)
      .columnEnd(cols - 1)

      ForEach(this.collects, (r: LocalRecord) => {
        GridItem() {
          // 追更角标：右上角"+N"，表示自上次看过之后又更新了几话
          Stack({ alignContent: Alignment.TopEnd }) {
            CoverCard({
              comic: LibraryScreen.toComic(r),
              onTap: () => { this.open(r.pathWord, r.name, r.cover); }
            })
            if (Follow.newCountOf(r.pathWord) > 0) {
              Text($r('app.string.follow_new_short', Follow.newCountOf(r.pathWord)))
                .fontSize(10)
                .fontWeight(FontWeight.Bold)
                .fontColor($r('app.color.on_brand'))
                .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                .borderRadius(9)
                .margin({ top: 6, right: 6 })
                .backgroundColor($r('app.color.brand_primary'))
                // 只是角标，别挡住封面本身的点击
                .hitTestBehavior(HitTestMode.None)
            }
          }
          .width('100%')
        }
      }, (r: LocalRecord) => `${r.pathWord}-${Follow.newCountOf(r.pathWord)}`)

      GridItem() {
        BottomSpacer({ gap: this.bottomInset + Ui.TAB_BAR_H + Ui.TAB_BOTTOM_GAP + Ui.CONTENT_END_EXTRA })
      }
      .columnStart(0)
      .columnEnd(cols - 1)
    }
    .columnsTemplate(DeviceForm.colTemplate(cols))
    .columnsGap(Ui.SPACE_MD)
    .rowsGap(Ui.SPACE_LG)
    .padding({ left: inset, right: inset })
    .width('100%')
    .layoutWeight(1)
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring)
  }

  // ---------------------------------------------------------------- 历史

  @Builder
  historyList(inset: number, topGap: number) {
    List({ scroller: this.sc(1), space: 0 }) {
      ListItem() {
        TopSpacer({ gap: topGap })
      }

      ListItem() {
        Row() {
          Text($r('app.string.library_local_note'))
            .fontSize(Ui.FONT_CAPTION)
            .fontColor($r('app.color.text_tertiary'))
            .layoutWeight(1)
          if (this.history.length > 0) {
            Text($r('app.string.library_history_clear'))
              .fontSize(Ui.FONT_CAPTION)
              .fontColor($r('app.color.danger'))
              .onClick(() => {
                LocalLibrary.clearHistory();
                this.pull();
                promptAction.showToast({ message: $r('app.string.settings_clear_history_kept'), duration: 1800 });
              })
          }
        }
        .width('100%')
        .padding({ top: Ui.SPACE_MD, bottom: Ui.SPACE_SM })
      }
      .padding({ left: inset, right: inset })

      if (this.history.length === 0) {
        ListItem() {
          EmptyView({
            text: $r('app.string.library_empty_history'),
            symbol: $r('sys.symbol.clock')
          })
        }
      }

      ForEach(this.history, (r: LocalRecord) => {
        ListItem() {
          this.historyRow(r)
        }
      }, (r: LocalRecord) => `${r.pathWord}-${r.updatedAt}`)

      ListItem() {
        BottomSpacer({ gap: this.bottomInset + Ui.TAB_BAR_H + Ui.TAB_BOTTOM_GAP + Ui.CONTENT_END_EXTRA })
      }
    }
    .width('100%')
    .layoutWeight(1)
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring)
  }

  @Builder
  historyRow(r: LocalRecord) {
    Row({ space: Ui.SPACE_MD }) {
      CoverImage({ url: r.cover, imgW: this.rowCover(), imgH: this.rowCover() * Ui.COVER_RATIO,
        radius: Ui.RADIUS_SM })
      Column({ space: 2 }) {
        Text(r.name)
          .fontSize(Ui.FONT_BODY * this.rowFontScale())
          .fontColor($r('app.color.text_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(r.chapterName.length > 0 ? `${r.chapterName} · 第 ${r.page} 页` : `第 ${r.page} 页`)
          .fontSize(Ui.FONT_CAPTION * (this.rowFontScale() > 1.15 ? 1.15 : this.rowFontScale()))
          .fontColor($r('app.color.text_secondary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      SymbolGlyph($r('sys.symbol.trash'))
        .fontSize(18)
        .fontColor([$r('app.color.text_tertiary')])
        .onClick(() => {
          LocalLibrary.removeHistory(r.pathWord);
          this.pull();
        })
    }
    .width('100%')
    .padding({ left: this.rowPad(), right: this.rowPad(), top: Ui.SPACE_SM, bottom: Ui.SPACE_SM })
    .onClick(() => {
      this.open(r.pathWord, r.name, r.cover);
    })
  }

  // ---------------------------------------------------------------- 书签

  /** 点书签 → 直接落到那一页（`ReaderParam.page` 优先于阅读进度） */
  private openBookmark(b: Bookmark): void {
    const p: ReaderParam = new ReaderParam();
    p.pathWord = b.pathWord;
    p.comicName = b.comicName;
    p.cover = b.cover;
    p.chapterUuid = b.chapterUuid;
    p.chapterName = b.chapterName;
    p.sr = b.sr;
    p.page = b.page;
    this.stack.pushPath({ name: Routes.READER, param: p });
  }

  @Builder
  bookmarkList(inset: number, topGap: number) {
    List({ scroller: this.sc(3), space: 0 }) {
      ListItem() {
        TopSpacer({ gap: topGap })
      }

      if (this.marks.length === 0) {
        ListItem() {
          EmptyView({
            text: $r('app.string.library_empty_bookmark'),
            symbol: $r('sys.symbol.bookmark')
          })
        }
      }

      ForEach(this.marks, (b: Bookmark) => {
        ListItem() {
          this.bookmarkRow(b)
        }
      }, (b: Bookmark) => `${b.id}-${b.note}`)

      ListItem() {
        BottomSpacer({ gap: this.bottomInset + Ui.TAB_BAR_H + Ui.TAB_BOTTOM_GAP + Ui.CONTENT_END_EXTRA })
      }
    }
    .width('100%')
    .layoutWeight(1)
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring)
  }

  @Builder
  bookmarkRow(b: Bookmark) {
    Row({ space: Ui.SPACE_MD }) {
      CoverImage({ url: b.cover, imgW: this.rowCover(), imgH: this.rowCover() * Ui.COVER_RATIO,
        radius: Ui.RADIUS_SM })
      Column({ space: 2 }) {
        Text(`${b.comicName} · ${b.chapterName}`)
          .fontSize(Ui.FONT_BODY * this.rowFontScale())
          .fontColor($r('app.color.text_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(b.note.length > 0
          ? $r('app.string.bm_note_line', b.page, b.note)
          : $r('app.string.bm_here', b.page))
          .fontSize(Ui.FONT_CAPTION)
          .fontColor(b.note.length > 0
            ? $r('app.color.text_secondary') : $r('app.color.text_tertiary'))
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      SymbolGlyph($r('sys.symbol.trash'))
        .fontSize(18)
        .fontColor([$r('app.color.text_tertiary')])
        .onClick(() => {
          Bookmarks.remove(b.id);
          this.pull();
        })
    }
    .width('100%')
    .padding({ left: this.rowPad(), right: this.rowPad(), top: Ui.SPACE_SM, bottom: Ui.SPACE_SM })
    .onClick(() => {
      this.openBookmark(b);
    })
  }

  // ---------------------------------------------------------------- 下载

  @Builder
  downloadList(inset: number, topGap: number) {
    List({ scroller: this.sc(2), space: 0 }) {
      ListItem() {
        TopSpacer({ gap: topGap })
      }

      ListItem() {
        Row({ space: Ui.SPACE_SM }) {
          Text($r('app.string.library_download_note'))
            .fontSize(Ui.FONT_CAPTION)
            .fontColor($r('app.color.text_tertiary'))
            .layoutWeight(1)
          // 一键续传所有失败/暂停的下载（连着下很多话时最有用）
          if (this.dlPending) {
            Row({ space: 4 }) {
              SymbolGlyph($r('sys.symbol.play'))
                .fontSize(14)
                .fontColor([$r('app.color.brand_primary')])
              Text($r('app.string.dl_resume_all'))
                .fontSize(Ui.FONT_CAPTION)
                .fontColor($r('app.color.brand_primary'))
            }
            .padding({ left: 10, right: 10, top: 5, bottom: 5 })
            .borderRadius(14)
            .backgroundColor($r('app.color.brand_primary_dim'))
            .onClick(() => {
              const n: number = Downloads.resumeAll();
              promptAction.showToast({
                message: n > 0 ? `已继续 ${n} 话下载` : '没有需要继续的下载',
                duration: 1600
              });
            })
          }
        }
        .width('100%')
        .padding({ top: Ui.SPACE_MD, bottom: Ui.SPACE_SM })
      }
      .padding({ left: inset, right: inset })

      if (this.groups.length === 0) {
        ListItem() {
          EmptyView({
            text: $r('app.string.library_empty_download'),
            symbol: $r('sys.symbol.arrow_down_to_line')
          })
        }
      }

      ForEach(this.groups, (g: DownloadGroup) => {
        ListItem() {
          this.groupRow(g)
        }
        // 左滑跟手 → 右端露出「导出 / 删除」
        // （系统 swipeAction：跟手/吸附/与滚动协调都由它处理）
        .swipeAction({ end: () => { this.rowActions(g) } })
      }, (g: DownloadGroup) => `${g.isSr ? 'sr-' : ''}${g.pathWord}-${g.items.length}-${g.done}-${g.running}-${g.failed}`)

      ListItem() {
        BottomSpacer({ gap: this.bottomInset + Ui.TAB_BAR_H + Ui.TAB_BOTTOM_GAP + Ui.CONTENT_END_EXTRA })
      }
    }
    .width('100%')
    .layoutWeight(1)
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring)
  }

  /** 下载组的状态文案：共 N 话 · 已完成 x · 下载中 y · 失败 z */
  private groupStateText(g: DownloadGroup): string {
    const parts: Array<string> = [`共 ${g.items.length} 话`];
    if (g.done > 0) {
      parts.push(`已完成 ${g.done}`);
    }
    if (g.running > 0) {
      parts.push(`下载中 ${g.running}`);
    }
    if (g.failed > 0) {
      parts.push(`失败 ${g.failed}`);
    }
    return parts.join(' · ');
  }

  private groupStateColor(g: DownloadGroup): Resource {
    if (g.failed > 0) {
      return $r('app.color.danger');
    }
    if (g.running > 0) {
      return $r('app.color.brand_primary');
    }
    return $r('app.color.success');
  }

  /**
   * 左滑露出的两个动作：绿色「导出」+ 红色「删除」。
   *
   * 放在同一个 `swipeAction.end` 里（而不是再挂一个 swipeAction —— 一个组件只有
   * 一份 swipeAction，后挂的会覆盖前面的）；宽度按"两个 76vp 方块"算，
   * 与系统左滑的跟手距离匹配。
   */
  @Builder
  rowActions(g: DownloadGroup) {
    Row() {
      // 绿色「导出」：整部漫画导出成一个文件（有超分版时另外导出一个 _sr）
      Column({ space: 2 }) {
        SymbolGlyph($r('sys.symbol.arrow_up_to_line'))
          .fontSize(20)
          .fontColor([Color.White])
        Text($r('app.string.export_btn'))
          .fontSize(Ui.FONT_CAPTION)
          .fontColor(Color.White)
      }
      .width(76)
      .height('100%')
      .justifyContent(FlexAlign.Center)
      .backgroundColor($r('app.color.success'))
      .onClick(() => {
        this.exportTarget = g;
        this.showExport = true;
        Logger.i(TAG, `打开导出面板：${g.comicName}（${g.items.length} 话）`);
      })

      this.deleteAction(g)
    }
    .height('100%')
  }

  /** 左滑露出的垃圾桶（swipeAction 的 end 区） */
  @Builder
  deleteAction(g: DownloadGroup) {
    Column() {
      SymbolGlyph($r('sys.symbol.trash'))
        .fontSize(24)
        .fontColor([Color.White])
    }
    .width(76)
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .backgroundColor($r('app.color.danger'))
    .onClick(() => {
      this.confirmDelete(g);
    })
  }

  @Builder
  groupRow(g: DownloadGroup) {
    Row({ space: Ui.SPACE_MD }) {
      // 封面单独可点 → 在线详情页（想看最新话/简介走这里）；
      // 文字区 → 已下载章节列表。两块是**并列的兄弟节点**而不是嵌套，
      // 免得子节点的点击再冒泡到父节点上（一次点击弹两层页面）。
      CoverImage({ url: g.cover, imgW: this.rowCover(), imgH: this.rowCover() * Ui.COVER_RATIO,
        radius: Ui.RADIUS_SM })
        .onClick(() => {
          this.open(g.pathWord, g.comicName, g.cover);
        })

      Column({ space: 2 }) {
        Text(g.comicName.length > 0 ? g.comicName : g.pathWord)
          .fontSize(Ui.FONT_BODY * this.rowFontScale())
          .fontColor($r('app.color.text_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.groupStateText(g))
          .fontSize(Ui.FONT_CAPTION * (this.rowFontScale() > 1.15 ? 1.15 : this.rowFontScale()))
          .fontColor(this.groupStateColor(g))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      .height(this.rowCover() * Ui.COVER_RATIO)
      .justifyContent(FlexAlign.Center)
      .onClick(() => {
        // 二级页展开这本漫画的已下载章节
        this.openDownloads(g);
      })

      // ——— GPU 超分（整本栏目右侧）：进行中显示进度，空闲显示入口按钮 ———
      //    （"XX-超分"组本身不显示入口 —— 它已经是超分版）
      if (g.isSr) {
      } else if (this.srStatus.active && this.srStatus.pathWord === g.pathWord) {
        Text(`${this.srStatus.pageDone}/${this.srStatus.pageTotal}`)
          .fontSize(Ui.FONT_CAPTION)
          .fontColor($r('app.color.brand_primary'))
          .padding({ left: 10, right: 10, top: 5, bottom: 5 })
          .borderRadius(14)
          .backgroundColor($r('app.color.brand_primary_dim'))
      } else {
        Text($r('app.string.sr_btn'))
          .fontSize(Ui.FONT_CAPTION)
          .fontColor($r('app.color.brand_primary'))
          .padding({ left: 12, right: 12, top: 5, bottom: 5 })
          .borderRadius(14)
          .backgroundColor($r('app.color.brand_primary_dim'))
          .onClick(() => {
            this.srTarget = g;
            this.srDialog.open();
          })
      }

      SymbolGlyph($r('sys.symbol.chevron_right'))
        .fontSize(16)
        .fontColor([$r('app.color.text_tertiary')])
    }
    .width('100%')
    .padding({ left: this.rowPad(), right: this.rowPad(), top: Ui.SPACE_MD, bottom: Ui.SPACE_MD })
  }

  private static toComic(r: LocalRecord): Comic {
    const c: Comic = new Comic();
    c.pathWord = r.pathWord;
    c.name = r.name;
    c.cover = r.cover;
    // ★ 作者从本地记录带出来（收藏时写入）—— 不填的话书架卡显示"佚名"。
    //   旧的收藏记录没有作者字段（显示佚名），重新收藏一次即可补上。
    if (r.author.length > 0) {
      const t: Tag = new Tag();
      t.name = r.author;
      c.authors = [t];
    }
    return c;
  }

  // ---------------------------------------------------------------- 平板横屏

  /** 栏头（订阅/历史/下载 + 计数）；点一下把这一栏展开成整页 */
  @Builder
  padColHeader(title: ResourceStr, count: string, idx: number) {
    Row({ space: Ui.SPACE_SM }) {
      Text(title)
        .fontSize(Ui.FONT_TITLE)
        .fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.text_primary'))
      Text(count)
        .fontSize(Ui.FONT_CAPTION)
        .fontColor($r('app.color.text_tertiary'))
      Column().layoutWeight(1)
      // 展开提示：三栏并排时每栏太窄，点这里铺满整页（大屏上的"看不清"就是这么来的）
      SymbolGlyph($r('sys.symbol.arrow_up_left_and_arrow_down_right'))
        .fontSize(16)
        .fontColor([$r('app.color.text_tertiary')])
    }
    .width('100%')
    .padding({ left: Ui.SPACE_MD, right: Ui.SPACE_MD, top: Ui.SPACE_MD, bottom: Ui.SPACE_SM })
    .onClick(() => {
      this.padFocus = idx;
    })
  }

  /** 展开态的全宽网格列数（比三栏时宽得多，封面自然放大） */
  private padFullCols(): number {
    return DeviceForm.gridCols(this.winW - 2 * Ui.PAGE_PAD, Ui.SPACE_MD, 168, 3, 8);
  }

  private padTitle(): ResourceStr {
    if (this.padFocus === 1) {
      return $r('app.string.library_tab_history');
    }
    if (this.padFocus === 2) {
      return $r('app.string.library_tab_download');
    }
    if (this.padFocus === 3) {
      return $r('app.string.library_tab_bookmark');
    }
    return $r('app.string.library_tab_collect');
  }

  private padCount(): string {
    if (this.padFocus === 1) {
      return `${this.history.length}`;
    }
    if (this.padFocus === 2) {
      return `${this.groups.length}`;
    }
    if (this.padFocus === 3) {
      return `${this.marks.length}`;
    }
    return `${this.collects.length}`;
  }

  /** 平板横屏：单栏展开成整页（点栏头进来，点左上角箭头回三栏） */
  @Builder
  padExpanded() {
    Column() {
      Row({ space: Ui.SPACE_SM }) {
        // ★ 返回三栏：点击区要够大（整块 44×44 都能点），不能只靠一个 20 号图标。
        //   之前 `margin` 把整列往下推、顶部按钮又被系统标题栏压着，真机上点不动。
        Row({ space: 4 }) {
          SymbolGlyph($r('sys.symbol.chevron_left'))
            .fontSize(20)
            .fontColor([$r('app.color.text_primary')])
          Text($r('app.string.library_pad_back'))
            .fontSize(Ui.FONT_CAPTION)
            .fontColor($r('app.color.text_primary'))
        }
        .height(44)
        .padding({ left: 6, right: 10 })
        .borderRadius(Ui.RADIUS_SM)
        .backgroundColor($r('app.color.surface_card'))
        .onClick(() => {
          this.padFocus = -1;
        })
        Text(this.padTitle())
          .fontSize(Ui.FONT_TITLE)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
        Text(this.padCount())
          .fontSize(Ui.FONT_CAPTION)
          .fontColor($r('app.color.text_tertiary'))
        Column().layoutWeight(1)
      }
      .width('100%')
      .height(44)
      .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD })

      Column() {
        if (this.padFocus === 0) {
          this.collectGrid(Ui.PAGE_PAD, this.padFullCols(), Ui.SPACE_SM)
        } else if (this.padFocus === 1) {
          this.historyList(Ui.PAGE_PAD, Ui.SPACE_SM)
        } else if (this.padFocus === 2) {
          this.downloadList(Ui.PAGE_PAD, Ui.SPACE_SM)
        } else {
          this.bookmarkList(Ui.PAGE_PAD, Ui.SPACE_SM)
        }
      }
      .width('100%')
      .layoutWeight(1)
    }
    .width('100%')
    .height('100%')
    // ★ 用 padding 让位，不用 margin：margin 会把整列推出屏幕，内容高度仍是 100%，
    //   底部被裁、顶部按钮又压在标题栏下面（"点不到返回"的根因之一）。
    //   上下必须在**同一次** padding 里给（ArkUI 每次调用是整体替换，不是叠加）。
    .padding({
      top: this.topInset + Ui.TITLE_BAR_H,
      bottom: this.bottomInset + Ui.TAB_BAR_H + Ui.TAB_BOTTOM_GAP
    })
  }

  /** 平板横屏的入口：默认三栏并排，点了栏头就单栏铺满 */
  @Builder
  padBuild() {
    if (this.padFocus >= 0) {
      this.padExpanded()
    } else {
      this.padThree()
    }
  }

  /**
   * 平板三栏上方的一条窄工具条。
   *
   * ★ 为什么需要：三栏已经窄到看不清（本次要修的正是这个），再塞第四栏只会更糟。
   *   「书签」在手机上走分段栏的第 4 格，宽屏没有分段栏 —— 没有这条工具条，
   *   平板横屏下书签功能就等于不存在。
   */
  @Builder
  padTools() {
    Row() {
      Column().layoutWeight(1)
      Row({ space: Ui.SPACE_XS }) {
        SymbolGlyph($r('sys.symbol.bookmark'))
          .fontSize(16)
          .fontColor([$r('app.color.text_primary')])
        Text($r('app.string.library_tab_bookmark'))
          .fontSize(Ui.FONT_CAPTION)
          .fontColor($r('app.color.text_primary'))
        Text(`${this.marks.length}`)
          .fontSize(Ui.FONT_CAPTION)
          .fontColor($r('app.color.text_tertiary'))
      }
      .padding({
        left: Ui.SPACE_MD,
        right: Ui.SPACE_MD,
        top: Ui.SPACE_XS,
        bottom: Ui.SPACE_XS
      })
      .borderRadius(Ui.RADIUS_SM)
      .backgroundColor($r('app.color.surface_card'))
      .onClick(() => {
        this.padFocus = 3;
      })
    }
    .width('100%')
    .margin({ bottom: Ui.SPACE_SM })
  }

  @Builder
  padThree() {
    Column() {
      this.padTools()

      Row({ space: Ui.SPACE_MD }) {
      Column() {
        this.padColHeader($r('app.string.library_tab_collect'), `${this.collects.length}`, 0)
        Stack({ alignContent: Alignment.TopStart }) {
          Column() {
            this.collectGrid(Ui.SPACE_MD, this.padShelfCols(), Ui.SPACE_XS)
          }
          .width('100%')
          .height('100%')

          edgeFadeBands(40, 32, $r('app.color.surface_card'), $r('app.color.fade_card_clear'))
        }
        .width('100%')
        .layoutWeight(1)
      }
      .layoutWeight(1)
      .height('100%')
      .borderRadius(Ui.RADIUS_LG)
      .backgroundColor($r('app.color.surface_card'))
      .clip(true)

      Column() {
        this.padColHeader($r('app.string.library_tab_history'), `${this.history.length}`, 1)
        Stack({ alignContent: Alignment.TopStart }) {
          Column() {
            this.historyList(Ui.SPACE_MD, Ui.SPACE_XS)
          }
          .width('100%')
          .height('100%')

          edgeFadeBands(40, 32, $r('app.color.surface_card'), $r('app.color.fade_card_clear'))
        }
        .width('100%')
        .layoutWeight(1)
      }
      .layoutWeight(1)
      .height('100%')
      .borderRadius(Ui.RADIUS_LG)
      .backgroundColor($r('app.color.surface_card'))
      .clip(true)

      Column() {
        this.padColHeader($r('app.string.library_tab_download'), `${this.groups.length}`, 2)
        Stack({ alignContent: Alignment.TopStart }) {
          Column() {
            this.downloadList(Ui.SPACE_MD, Ui.SPACE_XS)
          }
          .width('100%')
          .height('100%')

          edgeFadeBands(40, 32, $r('app.color.surface_card'), $r('app.color.fade_card_clear'))
        }
        .width('100%')
        .layoutWeight(1)
      }
      .layoutWeight(1)
      .height('100%')
      .borderRadius(Ui.RADIUS_LG)
      .backgroundColor($r('app.color.surface_card'))
      .clip(true)
      }
      .layoutWeight(1)
      .width('100%')
    }
    .width('100%')
    .height('100%')
    .padding({
      left: Ui.PAGE_PAD,
      right: Ui.PAGE_PAD,
      top: this.topInset + Ui.TITLE_BAR_H,
      bottom: this.bottomInset + Ui.TAB_BAR_H + Ui.TAB_BOTTOM_GAP
    })
  }

  // ---------------------------------------------------------------- 手机 / 平板竖屏

  @Builder
  phoneBuild() {
    Stack({ alignContent: Alignment.TopStart }) {
      Column() {
        if (this.tab === 0) {
          this.collectGrid(Ui.PAGE_PAD, this.shelfCols(), this.topGap())
        } else if (this.tab === 1) {
          this.historyList(Ui.PAGE_PAD, this.topGap())
        } else if (this.tab === 2) {
          this.downloadList(Ui.PAGE_PAD, this.topGap())
        } else {
          this.bookmarkList(Ui.PAGE_PAD, this.topGap())
        }
      }
      .width('100%')
      .height('100%')

      // 「订阅 / 历史 / 下载」分段栏：**不跟随滚动的独立悬浮控件**
      // （自绘玻璃，绕开 API 26 的沉浸光感范围限制；见 ShelfSegBar 注释）
      ShelfSegBar({
        topMargin: this.segTop(),
        tab: this.tab,
        onSelect: (t: number) => {
          this.tab = t;
          this.pull();
        }
      })
    }
    .width('100%')
    .height('100%')
  }

  /** 导出面板内容（一个组件只能挂一份 bindSheet，所以内容按当前选中的漫画现取） */
  @Builder
  exportSheetBody() {
    if (this.exportTarget !== undefined) {
      ExportSheet({
        group: this.exportTarget,
        onClose: () => {
          this.showExport = false;
        }
      })
    }
  }

  build() {
    // 外层 Stack 只是给 `bindSheet` 一个挂载点：本页的两种形态（手机 / 平板横屏）
    // 都是"整页"分支，属性没法挂在 if/else 上。
    Stack() {
      if (this.padLandscape()) {
        this.padBuild()
      } else {
        this.phoneBuild()
      }
    }
    .width('100%')
    .height('100%')
    .bindSheet($$this.showExport, this.exportSheetBody(), {
      height: 560,
      dragBar: true,
      backgroundColor: $r('app.color.page_background'),
      showClose: false
    })
  }
}
