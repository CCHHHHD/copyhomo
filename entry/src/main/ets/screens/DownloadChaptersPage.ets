import { HdsNavDestination, HdsNavDestinationTitleMode } from '@kit.UIDesignKit';
import { promptAction } from '@kit.ArkUI';
import { Api } from '../api/CopyApi';
import { Mhg } from '../api/MhgApi';
import { Chapter, ChapterList } from '../model/Models';
import { Downloads, DownloadRecord } from '../state/Downloads';
import { LocalLibrary, LocalRecord, SrProgress } from '../state/Store';
import { SrLibrary } from '../state/SrLibrary';
import { Follow } from '../state/Follow';
import { SystemMaterial, MaterialTier } from '../common/SystemMaterial';
import { HdsBars } from '../common/HdsBars';
import { ImmersiveWindow } from '../common/ImmersiveWindow';
import { Ui } from '../common/Ui';
import { Logger } from '../common/Logger';
import { DeviceForm } from '../common/DeviceForm';
import { DetailParam, DlParam, ReaderParam, Routes } from '../navigation/Routes';
import { CoverImage } from '../components/ComicViews';
import { EmptyView } from '../components/StateViews';

const TAG: string = 'DlChapters';

/**
 * 网格里的一格 = 一话。
 *
 * 数据来源有两条：
 * - **在线章节表拿得到**（常态）：格子按站点章节序排列，没下载的话也在格子里
 *   （灰一点），点一下就能单独下 —— 这才是"大几百话里挑几话"的用法；
 * - **在线表拿不到**（断网）：退化为只列已下载的话，顺序按 `order`（老记录用名字自然序）。
 */
class DlCell {
  uuid: string = '';
  name: string = '';
  /** 站点章节表下标（-1 = 未知） */
  order: number = -1;
  /** 见 `Downloads.STATUS_*`；-1 = 这一话没下载过 */
  status: number = -1;
  /** 已完成/总页数（0 = 未知） */
  done: number = 0;
  total: number = 0;
  /** 读到第几页（0 = 没有进度） */
  readPage: number = 0;
  /** 这一话的在线章节对象（点"下载"时要用它的 uuid/name） */
  chapter: Chapter | undefined = undefined;
}

/**
 * 已下载章节列表（书架"下载"页点某本漫画进来的二级页）。
 *
 * ## 为什么是网格
 *
 * 长篇动辄三五百话，逐行列表要滚很久才能找到某一话；一格一话的网格
 * （手机 4 列、平板更宽）一屏能看二三十话，找起来快得多。
 *
 * ## 三个入口
 *
 * - **继续阅读 / 开始阅读**：进度来自全局 `LocalLibrary.historyOf`（超分组是
 *   `SrProgress`），阅读页每次翻页 + 退出都会写盘，所以在哪读的都能接上；
 * - **在线页面**：跳到这本漫画的详情页（想看最新话、看简介都走那里）；
 * - **下载未下载**：拉在线章节表，把本地没有的话一次性入队。
 *
 * ## 多选删除
 *
 * 长按任意**已下载**的格子进入多选（点一下选中/取消），顶部会出现
 * 「已选 N 话 / 全选 / 删除」。没有独立的删除按钮 —— 单话删除靠长按进多选后
 * 只选一话即可，少一个常驻按钮也就少一处误触。
 *
 * ## 实时刷新
 *
 * 下载进度随时在变（后台队列在跑），所以挂 `@StorageProp(Downloads.APP_KEY)`：
 * 每一次 `Downloads.bump()`（进度/增删）都会触发 `pull()` 重取快照。
 */
@Component
export struct DownloadChaptersPage {
  param: DlParam = new DlParam();
  stack: NavPathStack = new NavPathStack();

  @StorageProp(ImmersiveWindow.KEY_TOP) topInset: number = 0;
  @StorageProp(ImmersiveWindow.KEY_BOTTOM) bottomInset: number = 0;
  @StorageProp(ImmersiveWindow.KEY_W) winW: number = 0;
  @StorageProp(SystemMaterial.KEY_TIER) materialTier: MaterialTier = MaterialTier.AUTO;
  @StorageProp(Downloads.APP_KEY) @Watch('onChanged') dlVersion: number = 0;
  @StorageProp(Follow.APP_KEY) @Watch('onChanged') followVersion: number = 0;
  /** 章节排序：详情页改了排序，这里的格子顺序也要跟着变 */
  @StorageProp(Mhg.APP_KEY) @Watch('onOrderChanged') orderVersion: number = 0;

  @State private cells: Array<DlCell> = [];
  @State private doneCount: number = 0;
  /** 在线章节总数（拿不到时 = 已下载话数） */
  @State private onlineTotal: number = 0;
  @State private loadingOnline: boolean = false;
  @State private onlineFailed: boolean = false;
  /** 本漫画还没下完的话数（"全部继续"按钮用；0 = 不显示） */
  @State private pendingCount: number = 0;
  /** 上次读到的位置（只在这本漫画的下载列表里能对上时才算数） */
  @State private resumeUuid: string = '';
  @State private resumeName: string = '';
  @State private resumePage: number = 0;
  /** 追更状态 */
  @State private following: boolean = false;
  /** 多选删除模式 */
  @State private selecting: boolean = false;
  @State private selected: Array<string> = [];

  /** 顶栏的滚动渐变模糊要绑 Scroller 才跟手（与首页 `bindToScrollable` 同理） */
  private scroller: Scroller = new Scroller();
  /** 在线章节表（非状态：只用来建格子/入队，界面不直接读） */
  private online: Array<Chapter> = [];
  /**
   * 长按被识别后、紧随其后的那次 click 要吞掉。
   *
   * ArkUI 里 `onClick` 与 `LongPressGesture` 会同时命中同一次触摸：长按进入多选后，
   * 抬手时的 click 又会把刚选中的那一格取消掉（表现为"长按闪一下就没了"）。
   */
  private lastLongPress: number = 0;

  aboutToAppear(): void {
    Logger.i(TAG, '进入下载章节页');
    this.following = Follow.isOn(this.param.pathWord);
    this.pull();
    this.loadOnline();
  }

  private onChanged(): void {
    // 追更状态可能在别的页面被改过（详情页），这里同步一下再刷格子
    this.following = Follow.isOn(this.param.pathWord);
    this.pull();
  }

  private onOrderChanged(): void {
    this.loadOnline();
  }

  // ---------------------------------------------------------------- 数据

  private pull(): void {
    const items: Array<DownloadRecord> = this.param.sr
      ? SrLibrary.itemsOf(this.param.pathWord) : Downloads.itemsOf(this.param.pathWord);
    let done: number = 0;
    let pending: number = 0;
    for (let i = 0; i < items.length; i++) {
      if (items[i].status === Downloads.STATUS_DONE) {
        done++;
      } else {
        pending++;
      }
    }
    this.doneCount = done;
    // 超分版走 SrLibrary，没有"续传"的概念（超分是独立队列），这里不显示按钮
    this.pendingCount = this.param.sr ? 0 : pending;
    if (this.onlineTotal === 0) {
      this.onlineTotal = items.length;
    }
    this.pullResume(items);
    this.rebuild(items);
    Logger.i(TAG, `已下载章节：${this.param.comicName} 在线 ${this.onlineTotal} 话，`
      + `本地 ${items.length} 话（完成 ${done}）`);
  }

  /** 取全局进度，并确认"那一话确实在本次的下载列表里、且已下完" */
  private pullResume(items: Array<DownloadRecord>): void {
    this.resumeUuid = '';
    this.resumeName = '';
    this.resumePage = 0;
    const h: LocalRecord | undefined = this.param.sr
      ? SrProgress.of(this.param.pathWord) : LocalLibrary.progressOf(this.param.pathWord);
    if (h === undefined || h.chapterUuid.length === 0 || h.page <= 0) {
      return;
    }
    for (let i = 0; i < items.length; i++) {
      const r: DownloadRecord = items[i];
      if (r.chapterUuid !== h.chapterUuid || r.status !== Downloads.STATUS_DONE) {
        continue;
      }
      this.resumeUuid = h.chapterUuid;
      this.resumeName = h.chapterName.length > 0 ? h.chapterName : r.chapterName;
      this.resumePage = h.page;
      return;
    }
  }

  /** 由"在线章节表 / 下载记录"拼出网格数据 */
  private rebuild(items: Array<DownloadRecord>): void {
    const out: Array<DlCell> = [];
    if (this.online.length > 0) {
      for (let i = 0; i < this.online.length; i++) {
        const c: Chapter = this.online[i];
        const rec: DownloadRecord | undefined = this.recOf(items, c.uuid);
        out.push(this.cellOf(c.uuid, c.name, i, rec, c));
      }
      // 站点章节表里**找不到**的下载（作品被拆卷/改名/删章后的残留）也要列出来，
      // 否则它们占着磁盘却在这页上无处可删。
      for (let i = 0; i < items.length; i++) {
        const r: DownloadRecord = items[i];
        if (this.onlineIndexOf(r.chapterUuid) < 0) {
          out.push(this.cellOf(r.chapterUuid, r.chapterName, r.order, r, undefined));
        }
      }
    } else {
      // 断网兜底：只列本地已有的，按站点章节序（老记录 order=-1 排到最后，再按名字）
      const sorted: Array<DownloadRecord> = items.slice();
      sorted.sort((a: DownloadRecord, b: DownloadRecord) => {
        const oa: number = a.order >= 0 ? a.order : 1e9;
        const ob: number = b.order >= 0 ? b.order : 1e9;
        if (oa !== ob) {
          return oa - ob;
        }
        return this.natCmp(a.chapterName, b.chapterName);
      });
      for (let i = 0; i < sorted.length; i++) {
        const r: DownloadRecord = sorted[i];
        out.push(this.cellOf(r.chapterUuid, r.chapterName, r.order, r, undefined));
      }
    }
    this.cells = out;
  }

  private cellOf(uuid: string, name: string, order: number,
    rec: DownloadRecord | undefined, ch: Chapter | undefined): DlCell {
    const c: DlCell = new DlCell();
    c.uuid = uuid;
    c.name = name.length > 0 ? name : uuid;
    c.order = order;
    c.chapter = ch;
    if (rec !== undefined) {
      c.status = rec.status;
      c.done = rec.done;
      c.total = rec.total;
    }
    if (uuid === this.resumeUuid) {
      c.readPage = this.resumePage;
    }
    return c;
  }

  /** 该话在在线章节表里的下标（-1 = 不在表里） */
  private onlineIndexOf(uuid: string): number {
    for (let i = 0; i < this.online.length; i++) {
      if (this.online[i].uuid === uuid) {
        return i;
      }
    }
    return -1;
  }

  private recOf(items: Array<DownloadRecord>, uuid: string): DownloadRecord | undefined {    for (let i = 0; i < items.length; i++) {
      if (items[i].chapterUuid === uuid) {
        return items[i];
      }
    }
    return undefined;
  }

  /** 章节名的自然序（"第2话" 排在 "第10话" 前面） */
  private natCmp(a: string, b: string): number {
    let i: number = 0;
    let j: number = 0;
    while (i < a.length && j < b.length) {
      const ca: string = a.charAt(i);
      const cb: string = b.charAt(j);
      const da: boolean = ca >= '0' && ca <= '9';
      const db: boolean = cb >= '0' && cb <= '9';
      if (da && db) {
        let na: number = 0;
        while (i < a.length && a.charAt(i) >= '0' && a.charAt(i) <= '9') {
          na = na * 10 + (a.charCodeAt(i) - 48);
          i++;
        }
        let nb: number = 0;
        while (j < b.length && b.charAt(j) >= '0' && b.charAt(j) <= '9') {
          nb = nb * 10 + (b.charCodeAt(j) - 48);
          j++;
        }
        if (na !== nb) {
          return na - nb;
        }
        continue;
      }
      if (ca !== cb) {
        return ca < cb ? -1 : 1;
      }
      i++;
      j++;
    }
    return (a.length - i) - (b.length - j);
  }

  /**
   * 拉在线章节表（分页取满）。
   *
   * 站点的 `limit` 上限是 500，长篇（比如 800 话）第一页拿不全；
   * 不续取的话"下载未下载"会漏掉后半本。
   */
  private async loadOnline(): Promise<void> {
    if (this.param.sr) {
      // 超分组谈"在线章节"没有意义（它本来就是派生出来的产物）
      return;
    }
    this.loadingOnline = true;
    try {
      let list: Array<Chapter> = [];
      let total: number = 0;
      let guard: number = 0;
      while (guard < 8) {
        guard++;
        const cl: ChapterList = await Api.chapters(this.param.pathWord, 'default', list.length);
        if (cl.list.length === 0) {
          break;
        }
        total = cl.total > 0 ? cl.total : total;
        list = list.concat(cl.list);
        if (list.length >= total) {
          break;
        }
      }
      // 格子铺法和详情页保持一致：用户选了"倒序显示"这里也倒过来
      this.online = Mhg.isMhg(this.param.pathWord) && Mhg.descOrder()
        ? list.slice().reverse() : list;
      if (total > 0) {
        this.onlineTotal = total;
      } else if (list.length > 0) {
        this.onlineTotal = list.length;
      }
      this.onlineFailed = list.length === 0;
      // 追更：顺手把最新总数同步进去（比后台再查一次更准、更快）
      Follow.noteTotal(this.param.pathWord, this.onlineTotal);
      Logger.i(TAG, `在线章节：${list.length}/${this.onlineTotal} 话`);
    } catch (err) {
      this.onlineFailed = true;
      Logger.w(TAG, `在线章节加载失败：${Logger.errText(err as ESObject)}`);
    }
    this.loadingOnline = false;
    this.pull();
  }

  // ---------------------------------------------------------------- 阅读

  private recOfUuid(uuid: string): DownloadRecord | undefined {
    // cells 只是渲染用的瘦模型，记录本体要到下载库里查
    const items: Array<DownloadRecord> = this.param.sr
      ? SrLibrary.itemsOf(this.param.pathWord) : Downloads.itemsOf(this.param.pathWord);
    for (let i = 0; i < items.length; i++) {
      if (items[i].chapterUuid === uuid) {
        return items[i];
      }
    }
    return undefined;
  }

  /** 第一话（按站点章节序取最小；老记录没 order 就按名字自然序） */
  private firstDone(): DownloadRecord | undefined {
    const items: Array<DownloadRecord> = this.param.sr
      ? SrLibrary.itemsOf(this.param.pathWord) : Downloads.itemsOf(this.param.pathWord);
    let best: DownloadRecord | undefined = undefined;
    for (let i = 0; i < items.length; i++) {
      const r: DownloadRecord = items[i];
      if (r.status !== Downloads.STATUS_DONE) {
        continue;
      }
      if (best === undefined) {
        best = r;
        continue;
      }
      if (r.order >= 0 && best.order >= 0 && r.order < best.order) {
        best = r;
      }
    }
    return best;
  }

  /** 「继续阅读 / 开始阅读」：有进度 → 那一话；没有 → 第一话已完成 */
  private resumeRead(): void {
    if (this.resumeUuid.length > 0) {
      const r: DownloadRecord | undefined = this.recOfUuid(this.resumeUuid);
      if (r !== undefined) {
        this.openReader(r, false, this.resumePage);
        return;
      }
    }
    const first: DownloadRecord | undefined = this.firstDone();
    if (first !== undefined) {
      this.openReader(first, false, 0);
      return;
    }
    // 一话都没下完：也让人能进去看一眼（页面会显示下载中/失败）
    if (this.cells.length > 0) {
      this.openCell(this.cells[0]);
    }
  }

  /** 从头看第一话（忽略那次可能落在这话上的进度） */
  private readFirst(): void {
    const first: DownloadRecord | undefined = this.firstDone();
    if (first !== undefined) {
      this.openReader(first, true, 0);
    }
  }

  private openReader(r: DownloadRecord, fromStart: boolean, page: number): void {
    const p: ReaderParam = new ReaderParam();
    p.pathWord = r.pathWord;
    p.comicName = r.comicName.length > 0 ? r.comicName : this.param.comicName;
    p.cover = r.cover.length > 0 ? r.cover : this.param.cover;
    p.chapterUuid = r.chapterUuid;
    p.chapterName = r.chapterName;
    p.sr = this.param.sr;
    p.fromStart = fromStart;
    p.page = page;
    this.stack.pushPath({ name: Routes.READER, param: p });
  }

  /** 点一个格子：已下载 → 阅读；没下载 → 入队下载；下载中/失败 → 提示/重试 */
  private openCell(c: DlCell): void {
    // 长按刚进多选：这次抬手产生的 click 不算数
    if (Date.now() - this.lastLongPress < 450) {
      return;
    }
    if (this.selecting) {
      if (c.status !== -1) {
        this.toggleSelect(c.uuid);
      }
      return;
    }
    const rec: DownloadRecord | undefined = this.recOfUuid(c.uuid);
    if (rec === undefined) {
      // 没下载过：直接入队（在线的章节对象才有 uuid 之外的章节序）
      const msg: string = Downloads.enqueue(this.param.pathWord, this.param.comicName,
        this.param.cover, c.uuid, c.name, c.order);
      this.toast(msg);
      return;
    }
    if (rec.status === Downloads.STATUS_DONE) {
      this.openReader(rec, false, 0);
      return;
    }
    if (rec.status === Downloads.STATUS_FAILED) {
      Downloads.retry(rec.chapterUuid);
      this.toast('已重新加入下载');
      return;
    }
    // 重启/卡死留下的"假正在下载"：resume 会复位重排并返回 true；
    // 真正在跑的返回 false，才提示"正在下载中"。
    if (Downloads.resume(rec.chapterUuid)) {
      this.toast('已继续下载');
    } else {
      this.toast('这一话正在下载中');
    }
  }

  // ---------------------------------------------------------------- 动作

  /** 跳到在线详情页（看最新话、看简介、改订阅） */
  private openOnline(): void {
    const p: DetailParam = new DetailParam();
    p.pathWord = this.param.pathWord;
    p.name = this.param.comicName;
    p.cover = this.param.cover;
    this.stack.pushPath({ name: Routes.DETAIL, param: p });
  }

  /** 批量下载"本地还没有"的话 */
  private downloadMissing(): void {
    if (this.online.length === 0) {
      this.toast(this.loadingOnline
        ? $r('app.string.dl_loading_online') : $r('app.string.dl_online_failed'));
      return;
    }
    const items: Array<DownloadRecord> = Downloads.itemsOf(this.param.pathWord);
    const todo: Array<number> = [];
    for (let i = 0; i < this.online.length; i++) {
      const rec: DownloadRecord | undefined = this.findRec(items, this.online[i].uuid);
      // 没下过、或者下失败了的都算"还没下好"（失败的重新入队会重置进度）
      if (rec === undefined || rec.status === Downloads.STATUS_FAILED) {
        todo.push(i);
      }
    }
    if (todo.length === 0) {
      this.toast('所有章节都已下载');
      return;
    }
    const msg: string = Downloads.enqueueAt(this.param.pathWord, this.param.comicName,
      this.param.cover, this.online, todo);
    Logger.i(TAG, `下载未下载：${msg}（${todo.length} 话待入队）`);
    this.toast(msg);
  }

  /** 一键续传本漫画所有没下完的话（失败 / 暂停 / 卡死） */
  private resumeAll(): void {
    const n: number = Downloads.resumeAll(this.param.pathWord);
    this.toast(n > 0 ? `已继续 ${n} 话下载` : '没有需要继续的章节');
  }

  private findRec(items: Array<DownloadRecord>, uuid: string): DownloadRecord | undefined {
    for (let i = 0; i < items.length; i++) {
      if (items[i].chapterUuid === uuid) {
        return items[i];
      }
    }
    return undefined;
  }

  /** 追更开关（顺便把作品订阅上，否则角标在书架上没有落点） */
  private toggleFollow(): void {
    const on: boolean = Follow.toggle(this.param.pathWord, this.param.comicName,
      this.param.cover, this.onlineTotal);
    if (on && !LocalLibrary.isCollected(this.param.pathWord)) {
      LocalLibrary.toggleCollect(this.param.pathWord, this.param.comicName, this.param.cover, '');
    }
    this.following = on;
    this.toast(on ? $r('app.string.follow_on_toast') : $r('app.string.follow_off_toast'));
  }

  // ---------------------------------------------------------------- 多选

  private enterSelect(uuid: string): void {
    if (this.selecting) {
      this.toggleSelect(uuid);
      return;
    }
    this.selecting = true;
    this.selected = [uuid];
  }

  private toggleSelect(uuid: string): void {
    const i: number = this.selected.indexOf(uuid);
    if (i >= 0) {
      this.selected.splice(i, 1);
    } else {
      this.selected.push(uuid);
    }
    if (this.selected.length === 0) {
      this.selecting = false;
    }
  }

  private selectAll(): void {
    if (this.selected.length === this.downloadedCells()) {
      this.selected = [];
      this.selecting = false;
      return;
    }
    const all: Array<string> = [];
    for (let i = 0; i < this.cells.length; i++) {
      if (this.cells[i].status !== -1) {
        all.push(this.cells[i].uuid);
      }
    }
    this.selected = all;
  }

  private downloadedCells(): number {
    let n: number = 0;
    for (let i = 0; i < this.cells.length; i++) {
      if (this.cells[i].status !== -1) {
        n++;
      }
    }
    return n;
  }

  private deleteSelected(): void {
    const n: number = this.selected.length;
    if (n === 0) {
      return;
    }
    this.getUIContext().getPromptAction().showDialog({
      title: this.param.sr ? '删除超分产物' : '删除下载',
      message: $r('app.string.dl_delete_selected_msg', n),
      buttons: [
        { text: $r('app.string.common_cancel'), color: '#888888' },
        { text: $r('app.string.dl_delete_btn'), color: '#E24B4A' }
      ]
    }).then((res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index !== 1) {
        return;
      }
      const uuids: Array<string> = this.selected.slice();
      for (let i = 0; i < uuids.length; i++) {
        if (this.param.sr) {
          SrLibrary.removeChapter(this.param.pathWord, uuids[i]);
        } else {
          Downloads.remove(uuids[i]);
        }
      }
      this.selected = [];
      this.selecting = false;
      this.pull();
      this.toast($r('app.string.dl_deleted', uuids.length));
      Logger.i(TAG, `多选删除 ${uuids.length} 话（${this.param.sr ? '超分' : '原版'}）`);
    }).catch((err: Error) => {
      Logger.w(TAG, `删除确认框失败：${err.message}`);
    });
  }

  private toast(msg: ResourceStr): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: msg, duration: 1400 });
    } catch (err) {
      Logger.w(TAG, `toast 失败：${Logger.errText(err as ESObject)}`);
    }
  }

  // ---------------------------------------------------------------- 布局

  private gridCols(): number {
    const w: number = this.winW > 0 ? this.winW : 360;
    return DeviceForm.gridCols(w - 2 * Ui.PAGE_PAD, Ui.SPACE_SM, 118, 3, 8);
  }

  private stateLabel(c: DlCell): string {
    if (c.readPage > 0) {
      return `第 ${c.readPage} 页`;
    }
    if (c.status === Downloads.STATUS_DONE) {
      return c.total > 0 ? `${c.total}P` : '已下载';
    }
    if (c.status === Downloads.STATUS_FAILED) {
      return '失败';
    }
    if (c.status === Downloads.STATUS_RUNNING || c.status === Downloads.STATUS_QUEUED) {
      return c.total > 0 ? `${c.done}/${c.total}` : '下载中';
    }
    return '';
  }

  private cellBg(c: DlCell): ResourceColor {
    if (this.selected.indexOf(c.uuid) >= 0) {
      return $r('app.color.brand_primary_dim');
    }
    if (c.status === Downloads.STATUS_DONE) {
      return $r('app.color.brand_primary_dim');
    }
    if (c.status === Downloads.STATUS_FAILED) {
      return $r('app.color.tag_bg');
    }
    if (c.status === Downloads.STATUS_RUNNING || c.status === Downloads.STATUS_QUEUED) {
      return $r('app.color.tag_bg');
    }
    return c.status === -1 ? Color.Transparent : $r('app.color.tag_bg');
  }

  private cellTextColor(c: DlCell): ResourceColor {
    if (c.status === -1) {
      return $r('app.color.text_tertiary');
    }
    if (c.status === Downloads.STATUS_FAILED) {
      return $r('app.color.danger');
    }
    return $r('app.color.text_primary');
  }

  @Builder
  head() {
    Column({ space: Ui.SPACE_MD }) {
      Row({ space: Ui.SPACE_MD }) {
        // 封面点击 → 在线详情页（"看看最新话 / 简介"最短的一条路）
        CoverImage({ url: this.param.cover, imgW: 52, imgH: 52 * Ui.COVER_RATIO, radius: Ui.RADIUS_SM })
          .onClick(() => {
            this.openOnline();
          })
        Column({ space: 2 }) {
          Text(this.param.comicName)
            .fontSize(Ui.FONT_BODY)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_primary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(`已下载 ${this.doneCount} 话 / 共 ${this.onlineTotal} 话`)
            .fontSize(Ui.FONT_CAPTION)
            .fontColor($r('app.color.text_secondary'))
          if (this.resumePage > 0) {
            Text($r('app.string.dl_last_read', this.resumeName, this.resumePage))
              .fontSize(Ui.FONT_CAPTION)
              .fontColor($r('app.color.brand_primary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          } else if (this.loadingOnline) {
            Text($r('app.string.dl_loading_online'))
              .fontSize(Ui.FONT_CAPTION)
              .fontColor($r('app.color.text_tertiary'))
          } else if (this.onlineFailed) {
            Text($r('app.string.dl_online_failed'))
              .fontSize(Ui.FONT_CAPTION)
              .fontColor($r('app.color.text_tertiary'))
          }
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
      }
      .width('100%')

      if (this.selecting) {
        this.selectBar()
      } else {
        Row({ space: Ui.SPACE_MD }) {
          Button(this.resumePage > 0 ? $r('app.string.dl_continue_read') : $r('app.string.dl_start_read'))
            .fontSize(Ui.FONT_BODY)
            .fontColor($r('app.color.on_brand'))
            .backgroundColor($r('app.color.brand_primary'))
            .layoutWeight(1)
            .height(42)
            .enabled(this.cells.length > 0)
            .opacity(this.cells.length > 0 ? 1 : 0.5)
            .onClick(() => {
              this.resumeRead();
            })
          // 追更挂在**原版**上（超分版与原版共用 pathWord，这里再开关会改到原版的状态）
          if (!this.param.sr) {
            this.chip($r('app.string.follow_btn'), $r('sys.symbol.bell'),
              this.following, () => {
                this.toggleFollow();
              })
          }
        }
        .width('100%')

        Row({ space: Ui.SPACE_MD }) {
          // 超分组没有"在线章节"这回事（它是从下载产物派生出来的）
          if (!this.param.sr) {
            this.chip($r('app.string.dl_online'), $r('sys.symbol.link'), false, () => {
              this.openOnline();
            })
            this.chip($r('app.string.dl_dl_missing'), $r('sys.symbol.arrow_down_to_line'), false, () => {
              this.downloadMissing();
            })
            // 有失败/暂停的话时才露出来：一键把本漫画没下完的全部续上
            if (this.pendingCount > 0) {
              this.chip($r('app.string.dl_resume_all'), $r('sys.symbol.play'), false, () => {
                this.resumeAll();
              })
            }
          }
          Column().layoutWeight(1)
          if (this.resumePage > 0) {
            Text($r('app.string.dl_read_first'))
              .fontSize(Ui.FONT_CAPTION)
              .fontColor($r('app.color.text_tertiary'))
              .onClick(() => {
                this.readFirst();
              })
          }
        }
        .width('100%')
      }
    }
    .width('100%')
    .padding({ top: Ui.SPACE_SM, bottom: Ui.SPACE_MD })
  }

  /** 多选模式的顶部条：已选 N / 全选 / 删除 / 取消 */
  @Builder
  selectBar() {
    Row({ space: Ui.SPACE_MD }) {
      Text($r('app.string.dl_selected', this.selected.length))
        .fontSize(Ui.FONT_BODY)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.text_primary'))
      Column().layoutWeight(1)
      Text(this.selected.length === this.downloadedCells()
        ? $r('app.string.dl_select_none') : $r('app.string.dl_select_all'))
        .fontSize(Ui.FONT_CAPTION)
        .fontColor($r('app.color.brand_primary'))
        .padding({ left: 10, right: 10, top: 6, bottom: 6 })
        .borderRadius(14)
        .backgroundColor($r('app.color.brand_primary_dim'))
        .onClick(() => {
          this.selectAll();
        })
      Text($r('app.string.dl_select_cancel'))
        .fontSize(Ui.FONT_CAPTION)
        .fontColor($r('app.color.text_secondary'))
        .padding({ left: 10, right: 10, top: 6, bottom: 6 })
        .borderRadius(14)
        .backgroundColor($r('app.color.tag_bg'))
        .onClick(() => {
          this.selected = [];
          this.selecting = false;
        })
      Text($r('app.string.dl_delete_btn'))
        .fontSize(Ui.FONT_CAPTION)
        .fontColor(Color.White)
        .padding({ left: 14, right: 14, top: 6, bottom: 6 })
        .borderRadius(14)
        .backgroundColor($r('app.color.danger'))
        .opacity(this.selected.length > 0 ? 1 : 0.4)
        .onClick(() => {
          this.deleteSelected();
        })
    }
    .width('100%')
    .height(42)
  }

  /** 小胶囊按钮（图标 + 文案） */
  @Builder
  chip(label: ResourceStr, icon: Resource, active: boolean, onTap: () => void) {
    Row({ space: 5 }) {
      SymbolGlyph(icon)
        .fontSize(16)
        .fontColor([active ? $r('app.color.brand_primary') : $r('app.color.text_secondary')])
      Text(label)
        .fontSize(Ui.FONT_CAPTION)
        .fontColor(active ? $r('app.color.brand_primary') : $r('app.color.text_secondary'))
    }
    .height(42)
    .padding({ left: 12, right: 12 })
    .borderRadius(21)
    .backgroundColor(active ? $r('app.color.brand_primary_dim') : $r('app.color.tag_bg'))
    .onClick(() => {
      onTap();
    })
  }

  @Builder
  gridCell(c: DlCell) {
    Column({ space: 2 }) {
      Text(c.name)
        .fontSize(Ui.FONT_CAPTION)
        .fontColor(this.cellTextColor(c))
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .textAlign(TextAlign.Center)
        .width('100%')
      if (this.stateLabel(c).length > 0) {
        Text(this.stateLabel(c))
          .fontSize(10)
          .fontColor(this.selected.indexOf(c.uuid) >= 0
            ? $r('app.color.brand_primary') : $r('app.color.text_tertiary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .textAlign(TextAlign.Center)
          .width('100%')
      }
    }
    .width('100%')
    .height(56)
    .justifyContent(FlexAlign.Center)
    .padding({ left: 4, right: 4 })
    .borderRadius(Ui.RADIUS_SM)
    .backgroundColor(this.cellBg(c))
    .border({
      width: this.selected.indexOf(c.uuid) >= 0 ? 2 : 0,
      color: $r('app.color.brand_primary')
    })
    .onClick(() => {
      this.openCell(c);
    })
    .gesture(
      LongPressGesture({ repeat: false, duration: 420 })
        .onAction(() => {
          this.lastLongPress = Date.now();
          if (c.status !== -1) {
            this.enterSelect(c.uuid);
          } else {
            this.toast($r('app.string.dl_not_downloaded'));
          }
        })
    )
  }

  build() {
    HdsNavDestination() {
      Stack({ alignContent: Alignment.TopStart }) {
        Column() {
          // 顶栏占位（HDS 标题栏是浮在内容上的，内容首项要自己让开）
          Column().width('100%').height(this.topInset + Ui.TITLE_BAR_H)
          this.head()
          if (this.cells.length === 0) {
            EmptyView({
              text: $r('app.string.library_empty_download'),
              symbol: $r('sys.symbol.arrow_down_to_line')
            })
          } else {
            Grid(this.scroller) {
              ForEach(this.cells, (c: DlCell) => {
                GridItem() {
                  this.gridCell(c)
                }
              }, (c: DlCell) => `${c.uuid}-${c.status}-${c.done}-${c.total}-${c.readPage}`
                + `-${this.selected.indexOf(c.uuid) >= 0 ? 1 : 0}`)
            }
            .columnsTemplate(DeviceForm.colTemplate(this.gridCols()))
            .columnsGap(Ui.SPACE_SM)
            .rowsGap(Ui.SPACE_SM)
            .width('100%')
            .layoutWeight(1)
            .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD })
            .scrollBar(BarState.Off)
            .edgeEffect(EdgeEffect.Spring)
          }
          // 底部留白（悬浮页签条 + 安全区）
          Column().width('100%').height(this.bottomInset + Ui.TAB_BAR_H + Ui.CONTENT_END_EXTRA)
        }
        .width('100%')
        .height('100%')
      }
    }
    .titleMode(HdsNavDestinationTitleMode.MINI)
    .titleBar(HdsBars.titleBar(
      this.param.comicName.length > 0 ? this.param.comicName : $r('app.string.library_tab_download'),
      this.materialTier, true))
    .bindToScrollable([this.scroller])
    // 从阅读页返回时重新取一次进度：刚才读到哪一页，这里要立刻跟上
    .onShown(() => {
      this.pull();
    })
  }
}
