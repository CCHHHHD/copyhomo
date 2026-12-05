import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { Api, One } from '../api/CopyApi';
import { Mhg } from '../api/MhgApi';
import { Chapter, ChapterPages } from '../model/Models';
import { Http, HttpResult } from '../common/Http';
import { Prefs } from '../common/Prefs';
import { Logger } from '../common/Logger';
import { DlNotify } from './DlNotify';
import { parse, str, int, arr, field } from '../common/Json';

const TAG: string = 'Download';

/** 一条下载记录（以"章"为单位） */
export class DownloadRecord {
  pathWord: string = '';
  comicName: string = '';
  cover: string = '';
  chapterUuid: string = '';
  chapterName: string = '';
  /** 本章总页数（取到章节接口后才知道；之前为 0） */
  total: number = 0;
  /** 已完成的页数 */
  done: number = 0;
  /** 见 `Downloads.STATUS_*` */
  status: number = 0;
  updatedAt: number = 0;
  /**
   * 章节在**站点章节表**里的下标（入队时记下）。
   *
   * ★ 导出整本时靠它还原正确顺序：下载记录本身是"按加入先后"存的
   *   （`unshift`），跟作品的章节顺序没有关系；`-1` = 老记录（1.2.1 之前下的），
   *   导出时退化为按章节名的自然序排。
   */
  order: number = -1;

  static from(v: ESObject): DownloadRecord {
    const r: DownloadRecord = new DownloadRecord();
    r.pathWord = str(field(v, 'pathWord'));
    r.comicName = str(field(v, 'comicName'));
    r.cover = str(field(v, 'cover'));
    r.chapterUuid = str(field(v, 'chapterUuid'));
    r.chapterName = str(field(v, 'chapterName'));
    r.total = int(field(v, 'total'));
    r.done = int(field(v, 'done'));
    r.status = int(field(v, 'status'));
    r.updatedAt = int(field(v, 'updatedAt'));
    r.order = int(field(v, 'order'), -1);
    return r;
  }
}

/** 一本漫画的下载聚合（书架"下载"页按它渲染一行；点进去是本漫画的章节列表） */
export class DownloadGroup {
  pathWord: string = '';
  comicName: string = '';
  cover: string = '';
  /** 本漫画的章节记录（顺序 = `list()` 的加入顺序） */
  items: Array<DownloadRecord> = [];
  done: number = 0;
  running: number = 0;
  failed: number = 0;
  /** 本漫画最近一次变更时间（列表排序） */
  updatedAt: number = 0;
  /** true = "XX-超分"组（章节来自超分库，点进阅读器读超分图） */
  isSr: boolean = false;
}

/**
 * 章节下载（离线阅读）。
 *
 * ## 设计要点
 *
 * - **以"章"为单位**：一话 = 一个任务、一个目录、一条记录 —— 和阅读页的
 *   加载粒度一致（阅读页本来就是按章取图的），做"整部漫画"的队列反而要
 *   自己维护章节拓扑，没有必要。
 * - **队列串行、章内并发 3**：同时开多个章节的并发会把图床打疼（限流是按
 *   出口 IP 的），而章内 3 张并发已能把单章的吞吐跑满。
 * - **断点续传靠"文件在不在"**：每张图写成 `<index>.jpg`，重跑时已存在的
 *   跳过 —— 不做字节级续传（图片是整文件下载，字节级收益很小）。
 * - **删除 = 删记录 + 删目录**；下载中的删除走"取消标记"，工作协程自查退出。
 *
 * ## 本地文件布局
 *
 * `<filesDir>/downloads/<pathWord>/<chapterUuid>/<index>.jpg`
 *
 * 路径要拼进 `Image('file://' + abs)` 给系统图片加载器读（真机验证过沙箱
 * 文件可以直接渲染），所以**不要**改中间目录名。
 */
export class Downloads {
  /** 排队中 */
  static readonly STATUS_QUEUED: number = 0;
  /** 下载中 */
  static readonly STATUS_RUNNING: number = 1;
  /** 已完成 */
  static readonly STATUS_DONE: number = 2;
  /** 已失败（可重试） */
  static readonly STATUS_FAILED: number = 3;

  /** AppStorage 键：记录/进度一变就 +1，书架"下载"页据此刷新 */
  static readonly APP_KEY: string = 'downloadVersion';
  private static readonly KEY: string = 'downloads';
  /**
   * 章内并发（同时下载的图片数）。
   *
   * ★ 风控的正确理解：**真正决定 QPS 的是全局节流阀 `waitTurn()`，不是并发数。**
   *   并发数只是"同时有几个 worker 在排队等空档"——阀每 `gapMs` 放一个请求，
   *   开 4 个还是 8 个 worker，单位时间实际发出的网络请求数都是 1/gapMs。
   *   所以提高并发**不会放大风控风险**，只是让网络等待期间有更多 worker 能
   *   立刻顶上（图床 RTT 较长时尤其明显）。
   *
   *   对其他图源更是如此：它的 `file://` 复制根本不发 HTTP（已跳过节流），
   *   并发 8 就是 8 个本地文件复制协程，纯 CPU/磁盘操作，零网络风险。
   *
   * 历史：3 → 2（叠加 500ms 间隔，太慢）→ 4（连接复用后）→ 8（本次）。
   */
  private static readonly CONCURRENCY: number = 8;
  /** 两次图片请求之间的最小间隔（ms）——全局节流，限流防线第一层 */
  private static readonly GAP_MS: number = 120;
  /** 检测到限流后的减速档（ms）——命中一次就换这个节奏，稳定跑一阵再升回正常 */
  private static readonly GAP_SLOW_MS: number = 600;
  /** 连续成功多少张后把速率从"减速档"升回"正常档" */
  private static readonly OK_RECOVER: number = 30;
  /** 单张图失败后的重试次数（退避递增） */
  private static readonly RETRY_PER_IMAGE: number = 2;
  /** 单张重试的基础退避（第 n 次退避 = n × 该值） */
  private static readonly RETRY_BACKOFF_MS: number = 600;
  /** 连续失败到该值 → 疑似被限流，全队列冷静一段时间（第二层防线） */
  private static readonly STREAK_LIMIT: number = 10;
  /** 疑似限流时的冷静时长（ms） */
  private static readonly COOL_MS: number = 8000;
  /**
   * 章节接口被"服务端限流"时的最大重试次数。
   * 站点限流会回 `Request was throttled. Expected available in N seconds.` ——
   * 服务端都告诉你多久能用了，就该等 N 秒再来，而不是把整话判死。
   */
  private static readonly THROTTLE_RETRY: number = 3;

  private static records: Array<DownloadRecord> = [];
  /** 下载根目录（`init` 时落地） */
  private static root: string = '';
  /** 队列泵：同一时间只跑一个章节任务 */
  private static running: boolean = false;
  /** 正在取消的章节（工作协程每轮自查，命中即退出） */
  private static cancelling: Array<string> = [];
  /** 全局节流阀：上一次图片请求的时间戳 */
  private static lastReqAt: number = 0;
  /**
   * 当前生效的请求间隔（ms）。正常 `GAP_MS`；命中限流后换 `GAP_SLOW_MS`，
   * 连续成功 `OK_RECOVER` 张后回升 —— 简单版 AIMD。
   */
  private static gapMs: number = 120;
  /** 连续成功计数（回升速率用） */
  private static okStreak: number = 0;
  /** 连续失败计数（成功即清零）——到 `STREAK_LIMIT` 触发冷静 */
  private static streak: number = 0;
  private static version: number = 0;
  /**
   * 本批次（从队列空转有到队列清空）已完成的页数。
   *
   * ★ 通知栏进度不能用「所有记录的 done 之和」当分子：那会把历史上早就下完的
   *   章节也算进去（真机见过 23158/360 → 6433%）。分母也不能用 pendingPages
   *   那种"整章 total"：章节接口还没返回时 total=0，分母会先小后大。
   *   这里按批次单独计数，分子分母同口径且分母随 total 到位自动长大。
   */
  private static notifyDone: number = 0;

  /** 必须在 `EntryAbility.onCreate` 里、早于任何页面调用（拿 filesDir） */
  static init(ctx: common.UIAbilityContext): void {
    Downloads.root = `${ctx.filesDir}/downloads`;
    Downloads.ensureDir(Downloads.root);
    Downloads.records = Downloads.decode(Prefs.getString(Downloads.KEY, ''));
    /*
     * ★ 进程被杀时，正在下载的话状态停在 `STATUS_RUNNING` —— 但重启后**没有任何
     *   协程**在跑它了。`kick()` 只挑 `STATUS_QUEUED`，于是这条记录永远卡死：
     *   既不自动继续（init 从不 kick），点它又只提示"正在下载中"。
     *   这里把所有 RUNNING 复位成 QUEUED，再统一 kick —— 已下好的页会被 worker
     *   里的 `fileReady` 跳过，不会重复下，纯粹是从断点续上。
     */
    let resumed: number = 0;
    for (let i = 0; i < Downloads.records.length; i++) {
      if (Downloads.records[i].status === Downloads.STATUS_RUNNING) {
        Downloads.records[i].status = Downloads.STATUS_QUEUED;
        resumed++;
      }
    }
    if (resumed > 0) {
      Downloads.save();
      Logger.i(TAG, `进程重启：${resumed} 话下载从断点续传`);
    }
    Downloads.bump();
    Logger.i(TAG, `下载库：${Downloads.records.length} 条记录，目录 ${Downloads.root}`);
    // 延后一点再 kick： onCreate 阶段页面/隐藏 Web 宿主还没挂载，
    // 其他图源那一话可能要 `MhgBridge.probe` 找图床地址，等宿主起来再跑更稳。
    if (resumed > 0) {
      setTimeout(() => {
        Downloads.kick();
      }, 1500);
    }
  }

  static list(): Array<DownloadRecord> {
    return Downloads.records;
  }

  /**
   * 按漫画聚合（书架"下载"页的主列表）——同一本漫画的章节收归一行。
   * 排序：最近有变更的漫画在最上。
   */
  static grouped(): Array<DownloadGroup> {
    const groups: Array<DownloadGroup> = [];
    for (let i = 0; i < Downloads.records.length; i++) {
      const r: DownloadRecord = Downloads.records[i];
      let g: DownloadGroup | undefined = undefined;
      for (let j = 0; j < groups.length; j++) {
        if (groups[j].pathWord === r.pathWord) {
          g = groups[j];
          break;
        }
      }
      if (g === undefined) {
        g = new DownloadGroup();
        g.pathWord = r.pathWord;
        g.comicName = r.comicName;
        g.cover = r.cover;
        groups.push(g);
      }
      g.items.push(r);
      if (r.status === Downloads.STATUS_DONE) {
        g.done++;
      } else if (r.status === Downloads.STATUS_RUNNING || r.status === Downloads.STATUS_QUEUED) {
        g.running++;
      } else {
        g.failed++;
      }
      if (r.updatedAt > g.updatedAt) {
        g.updatedAt = r.updatedAt;
      }
    }
    groups.sort((a: DownloadGroup, b: DownloadGroup) => b.updatedAt - a.updatedAt);
    return groups;
  }

  /** 某本漫画的章节记录（已下载列表二级页用） */
  static itemsOf(pathWord: string): Array<DownloadRecord> {
    const out: Array<DownloadRecord> = [];
    for (let i = 0; i < Downloads.records.length; i++) {
      if (Downloads.records[i].pathWord === pathWord) {
        out.push(Downloads.records[i]);
      }
    }
    return out;
  }

  /**
   * 批量入队（"下载全部章节 / 下载范围章节"）：把 `list` 的 [from, to) 区间入队。
   * 返回一句面向用户的话（调用方直接 toast）。
   */
  static enqueueBatch(pathWord: string, comicName: string, cover: string,
    list: Array<Chapter>, from: number, to: number): string {
    if (Downloads.root.length === 0) {
      return '下载组件未初始化';
    }
    const start: number = Math.max(0, from);
    const end: number = Math.min(list.length, to);
    let added: number = 0;
    let dup: number = 0;
    for (let i = start; i < end; i++) {
      const c: Chapter = list[i];
      const msg: string = Downloads.enqueue(pathWord, comicName, cover, c.uuid, c.name, i);
      // enqueue 的返回文案自家定义：'已加入下载队列' / '已重新加入下载' = 新增，其余 = 已存在
      if (msg.indexOf('已加入') >= 0 || msg.indexOf('重新') >= 0) {
        added++;
      } else {
        dup++;
      }
    }
    if (added === 0 && dup === 0) {
      return '没有可下载的章节';
    }
    if (added === 0) {
      return `这 ${dup} 话都已经下过/在下载中`;
    }
    return `已加入 ${added} 话下载${dup > 0 ? `（${dup} 话已有）` : ''}`;
  }

  /**
   * 按**下标集合**批量入队（"下载未下载"用）。
   *
   * `enqueueBatch` 只能处理连续区间；而"还没下载的"在几百话的列表里
   * 往往是散的（用户跳过中间几话），所以这里按下标逐个入队。
   * `order` 仍然取章节表下标，导出顺序才不会乱。
   */
  static enqueueAt(pathWord: string, comicName: string, cover: string,
    list: Array<Chapter>, indexes: Array<number>): string {
    if (Downloads.root.length === 0) {
      return '下载组件未初始化';
    }
    let added: number = 0;
    let dup: number = 0;
    for (let k = 0; k < indexes.length; k++) {
      const i: number = indexes[k];
      if (i < 0 || i >= list.length) {
        continue;
      }
      const c: Chapter = list[i];
      const msg: string = Downloads.enqueue(pathWord, comicName, cover, c.uuid, c.name, i);
      if (msg.indexOf('已加入') >= 0 || msg.indexOf('重新') >= 0) {
        added++;
      } else {
        dup++;
      }
    }
    if (added === 0 && dup === 0) {
      return '没有可下载的章节';
    }
    if (added === 0) {
      return `这 ${dup} 话都已经下过/在下载中`;
    }
    return `已加入 ${added} 话下载${dup > 0 ? `（${dup} 话已有）` : ''}`;
  }

  static recordOf(chapterUuid: string): DownloadRecord | undefined {    for (let i = 0; i < Downloads.records.length; i++) {
      if (Downloads.records[i].chapterUuid === chapterUuid) {
        return Downloads.records[i];
      }
    }
    return undefined;
  }

  /** 这一章是否已经下完（阅读页据此走本地文件） */
  static isDone(chapterUuid: string): boolean {
    const r: DownloadRecord | undefined = Downloads.recordOf(chapterUuid);
    return r !== undefined && r.status === Downloads.STATUS_DONE && r.total > 0 && r.done >= r.total;
  }

  /**
   * 本地页面地址（`file://` + 沙箱绝对路径）；没下完返回 undefined。
   * 阅读页把这份列表直接喂给 `Image`。
   */
  static localPages(pathWord: string, chapterUuid: string, sr: boolean = false): Array<string> | undefined {
    if (sr) {
      // 超分版：以 `sr/` 目录为真相（与下载完成态无关 —— 超分版是独立作品）
      const dir: string = `${Downloads.filesRoot()}/sr/${pathWord}/${chapterUuid}`;
      let files: Array<string> = [];
      try {
        if (!fileIo.accessSync(dir)) {
          return undefined;
        }
        files = fileIo.listFileSync(dir);
      } catch (err) {
        return undefined;
      }
      const nums: Array<number> = [];
      for (let i = 0; i < files.length; i++) {
        const n: string = files[i];
        if (n.endsWith('.jpg')) {
          const idx: number = parseInt(n);
          if (!isNaN(idx)) {
            nums.push(idx);
          }
        }
      }
      if (nums.length === 0) {
        return undefined;
      }
      nums.sort((a: number, b: number) => a - b);
      const outSr: Array<string> = [];
      for (let i = 0; i < nums.length; i++) {
        outSr.push(`file://${dir}/${nums[i]}.jpg`);
      }
      return outSr;
    }
    if (!Downloads.isDone(chapterUuid)) {
      return undefined;
    }
    const rec: DownloadRecord | undefined = Downloads.recordOf(chapterUuid);
    if (rec === undefined) {
      return undefined;
    }
    const dir: string = Downloads.dirOf(pathWord, chapterUuid);
    const out: Array<string> = [];
    for (let i = 0; i < rec.total; i++) {
      out.push(`file://${dir}/${i}.jpg`);
    }
    return out;
  }

  /**
   * 加入下载队列。返回一句**面向用户的话**（调用方直接 toast），幂等：
   * - 已完成 → "已下载完成"
   * - 下载中/排队中 → "正在下载中"
   * - 失败过 → 重置重下
   *
   * `order` = 该章在章节表里的下标（导出整本时用来还原顺序）；
   * 拿不到章节表时传 -1，导出侧会退化为按章节名自然序排。
   */
  static enqueue(pathWord: string, comicName: string, cover: string,
    chapterUuid: string, chapterName: string, order: number = -1): string {
    if (Downloads.root.length === 0) {
      return '下载组件未初始化';
    }
    const exist: DownloadRecord | undefined = Downloads.recordOf(chapterUuid);
    if (exist !== undefined) {
      // 老记录没有 order：这次带了就补上，导出的章节顺序才是对的
      if (order >= 0) {
        exist.order = order;
      }
      if (exist.status === Downloads.STATUS_DONE) {
        return '这一话已经下载完成';
      }
      if (exist.status === Downloads.STATUS_RUNNING || exist.status === Downloads.STATUS_QUEUED) {
        return '这一话正在下载中';
      }
      exist.status = Downloads.STATUS_QUEUED;
      exist.done = 0;
      exist.updatedAt = Date.now();
      Downloads.save();
      Downloads.kick();
      return '已重新加入下载';
    }
    const rec: DownloadRecord = new DownloadRecord();
    rec.pathWord = pathWord;
    rec.comicName = comicName;
    rec.cover = cover;
    rec.chapterUuid = chapterUuid;
    rec.chapterName = chapterName;
    rec.order = order;
    rec.status = Downloads.STATUS_QUEUED;
    rec.updatedAt = Date.now();
    Downloads.records.unshift(rec);
    Downloads.save();
    Downloads.kick();
    return '已加入下载队列';
  }

  /** 失败的任务重新排队（= 再 enqueue 一次） */
  static retry(chapterUuid: string): void {
    const rec: DownloadRecord | undefined = Downloads.recordOf(chapterUuid);
    if (rec === undefined) {
      return;
    }
    rec.status = Downloads.STATUS_QUEUED;
    rec.done = 0;
    rec.updatedAt = Date.now();
    Downloads.save();
    Downloads.kick();
  }

  /**
   * 全部继续：把所有"没下完"的任务（失败 / 卡死的 RUNNING / 排队中）统一重排。
   *
   * 场景：连着下很多话时，个别话因限流被判失败、或进程被杀留下僵尸 RUNNING；
   * 用户不想一个个点重试，这里一键让它们全部回到队列。
   *
   * - `STATUS_DONE` 跳过（已完成，重下没有意义）；
   * - 失败的话**不重置 done**：worker 里的 `fileReady` 会跳过已下好的页，
   *   纯粹从断点续上（和重启续传是同一个机制）；
   * - 返回重新入队的话数，调用方据此 toast。
   */
  static resumeAll(pathWord: string = ''): number {
    let n: number = 0;
    for (let i = 0; i < Downloads.records.length; i++) {
      const rec: DownloadRecord = Downloads.records[i];
      if (rec.status === Downloads.STATUS_DONE) {
        continue;
      }
      // 传了作品号就只恢复这本（下载章节页用），空串 = 全部（书架下载页用）
      if (pathWord.length > 0 && rec.pathWord !== pathWord) {
        continue;
      }
      rec.status = Downloads.STATUS_QUEUED;
      rec.updatedAt = Date.now();
      n++;
    }
    if (n > 0) {
      Downloads.save();
      Downloads.kick();
    }
    Logger.i(TAG, `全部继续：${n} 话重新入队${pathWord.length > 0 ? `（${pathWord}）` : ''}`);
    return n;
  }

  /** 还有没下完的话吗（"全部继续"按钮的显示条件） */
  static hasPending(pathWord: string = ''): boolean {
    for (let i = 0; i < Downloads.records.length; i++) {
      const rec: DownloadRecord = Downloads.records[i];
      if (rec.status === Downloads.STATUS_DONE) {
        continue;
      }
      if (pathWord.length === 0 || rec.pathWord === pathWord) {
        return true;
      }
    }
    return false;
  }

  /**
   * 点"正在下载中"的格子时的续传处理。
   *
   * 正常在跑 → 什么都不做（返回 false，调用方提示"正在下载中"）；
   * 但进程重启/队列卡死留下的**僵尸 RUNNING**（其实没有协程在跑）→ 复位重排，
   * 返回 true（调用方提示"已继续下载"）。判据是"这一话不在当前 worker 手上"。
   */
  static resume(chapterUuid: string): boolean {
    const rec: DownloadRecord | undefined = Downloads.recordOf(chapterUuid);
    if (rec === undefined) {
      return false;
    }
    if (rec.status !== Downloads.STATUS_RUNNING && rec.status !== Downloads.STATUS_QUEUED) {
      return false;
    }
    // `running` 且这一话已经被某个 worker 接走 → 真的在跑，不动它
    if (Downloads.running && rec.status === Downloads.STATUS_RUNNING) {
      return false;
    }
    // 僵尸 RUNNING（重启残留）或一直没排上的 QUEUED → 强制重排
    rec.status = Downloads.STATUS_QUEUED;
    rec.updatedAt = Date.now();
    Downloads.save();
    Downloads.kick();
    return true;
  }

  /** 删除一条下载（记录 + 文件）；下载中的会先被取消 */
  static remove(chapterUuid: string): void {
    const rec: DownloadRecord | undefined = Downloads.recordOf(chapterUuid);
    if (rec === undefined) {
      return;
    }
    if (rec.status === Downloads.STATUS_RUNNING || rec.status === Downloads.STATUS_QUEUED) {
      if (Downloads.cancelling.indexOf(chapterUuid) < 0) {
        Downloads.cancelling.push(chapterUuid);
      }
    }
    Downloads.removeDir(Downloads.dirOf(rec.pathWord, rec.chapterUuid));
    Downloads.drop(chapterUuid);
    // 删掉排队任务后队列可能已空 → 让 kick 释放长时任务/常驻通知
    // （删运行中的任务时 running=true，kick 会直接返回，等 runOne 收尾再触发）
    Downloads.kick();
  }

  /** 删除整本（全部章节记录 + 本地文件目录）；下载中的会逐章取消 */
  static removeGroup(pathWord: string): void {
    const recs: Array<DownloadRecord> = Downloads.itemsOf(pathWord).slice();
    for (let i = 0; i < recs.length; i++) {
      Downloads.remove(recs[i].chapterUuid);
    }
    // 顺手清掉 pathWord 层的空壳目录（章节目录删完后它还在）
    try {
      const dir: string = `${Downloads.root}/${pathWord}`;
      if (fileIo.accessSync(dir) && fileIo.listFileSync(dir).length === 0) {
        fileIo.rmdirSync(dir);
      }
    } catch (err) {
      // 清壳失败不影响主流程
    }
    Logger.i(TAG, `整本下载已删除：${pathWord}（${recs.length} 话）`);
  }

  /** 已下载的字节数（用于列表展示） */
  static sizeText(rec: DownloadRecord): string {
    return rec.total > 0 ? `${rec.done} / ${rec.total}` : '…';
  }

  // ---------------------------------------------------------------- 队列

  /**
   * 事件循环外的任务入口：不 await（fire-and-forget），失败只记日志。
   *
   * ★ 后台保活：队列从"空"转"有活"时申请 dataTransfer 长时任务（切后台不被冻结），
   *   队列彻底清空时释放。放在这里而不是 `runOne`，是因为**跨章节连续下载**时
   *   `runOne` 会一个接一个跑、中间不该反复申请/释放；只有整条队列空了才算结束。
   *   `DlNotify.begin()` 幂等（内部 `active` 去重），重复调不会重复申请。
   */
  private static kick(): void {
    if (Downloads.running) {
      return;
    }
    let target: DownloadRecord | undefined = undefined;
    for (let i = 0; i < Downloads.records.length; i++) {
      if (Downloads.records[i].status === Downloads.STATUS_QUEUED) {
        target = Downloads.records[i];
        break;
      }
    }
    if (target === undefined) {
      // 队列空了：释放长时任务与常驻通知（不释放会被系统强杀）
      if (DlNotify.isActive()) {
        DlNotify.end(true, '所有下载任务已结束').then(() => {});
      }
      Downloads.notifyDone = 0;
      return;
    }
    // 有活：申请保活（内部幂等）。通知进度由 runOne 的 worker 驱动。
    // 只有"新一批"才重置计数；跨章节连续下载时 DlNotify 仍 active，不能清零。
    if (!DlNotify.isActive()) {
      Downloads.notifyDone = 0;
      DlNotify.begin(target.comicName, Downloads.notifyTotal()).then(() => {});
    }
    const uuid: string = target.chapterUuid;
    Downloads.running = true;
    Downloads.runOne(target).then(() => {
      Downloads.running = false;
      Downloads.kick();
    }).catch((err: ESObject) => {
      // ★ 兜底：runOne 里若有意外的 reject（比如某处 await 抛了没接住），
      //   少了这个 catch，`running` 会永远 true —— 之后再点任何任务都"没反应"。
      Downloads.running = false;
      const broken: DownloadRecord | undefined = Downloads.recordOf(uuid);
      if (broken !== undefined) {
        broken.status = Downloads.STATUS_FAILED;
        Downloads.save();
      }
      Logger.w(TAG, `下载任务异常终止：${Logger.errText(err)}`);
      Downloads.kick();
    });
  }

  /**
   * 本批次总页数 = 已完成页数 + 队列里还没下的页数。
   *
   * 用「剩余」而不是「整章 total」做分母：章节接口在 `runOne` 里才拿到真实
   * 页数，入队时 `total` 还是 0；用剩余页数能让分母在该值到位时自动长大，
   * 分子分母始终同口径，百分比不会先爆表再回落。
   */
  private static notifyTotal(): number {
    let left: number = 0;
    for (let i = 0; i < Downloads.records.length; i++) {
      const r: DownloadRecord = Downloads.records[i];
      if (r.status === Downloads.STATUS_QUEUED || r.status === Downloads.STATUS_RUNNING) {
        left += r.total > r.done ? r.total - r.done : 0;
      }
    }
    return Downloads.notifyDone + left;
  }

  private static async runOne(rec: DownloadRecord): Promise<void> {
    rec.status = Downloads.STATUS_RUNNING;
    rec.done = 0;
    Downloads.save();
    Logger.i(TAG, `开始下载：${rec.comicName} · ${rec.chapterName}`);
    try {
      let got: One<ChapterPages> = await Api.chapterPages(rec.pathWord, rec.chapterUuid);
      // ★ 章节接口的限流感知：站点回 "Request was throttled. Expected available in N seconds."
      //   时就等 N 秒重试（最多 THROTTLE_RETRY 次），而不是把整话直接判失败 ——
      //   "下载全部章节"要连打几十上百次章节接口，是最容易被限流盯上的那条线。
      let throttleTry: number = 0;
      while ((got.value === undefined || got.value.urls.length === 0)
        && throttleTry < Downloads.THROTTLE_RETRY
        && !Downloads.isCancelling(rec.chapterUuid)) {
        const sec: number = Downloads.throttleSeconds(got.fail);
        if (sec <= 0) {
          break;
        }
        throttleTry++;
        // 命中限流：图片侧也换慢档，并等足服务端给的秒数
        Downloads.gapMs = Downloads.GAP_SLOW_MS;
        Downloads.okStreak = 0;
        Logger.w(TAG, `章节接口被限流（第 ${throttleTry} 次）：${got.fail}，等 ${sec} 秒后重试`);
        await Downloads.sleep(sec * 1000 + 500);
        await Downloads.waitTurn();
        got = await Api.chapterPages(rec.pathWord, rec.chapterUuid);
      }
      const p: ChapterPages | undefined = got.value;
      if (p === undefined || p.urls.length === 0) {
        rec.status = Downloads.STATUS_FAILED;
        Downloads.save();
        Logger.w(TAG, `下载失败（章节接口）：${got.fail}`);
        return;
      }
      // 其他图源：`Mhg.pages` 只等前几页就直接返回，剩下在后台 `warm` 补齐 ——
      // 复制 `file://` 之前要等预热跑一会儿，否则 worker 会在预热还在下时
      // 就逐页 `fixPage` 抢着抓同一批页（重复流量，体感就是"下载比直接看慢"）。
      // ★ 等待时长按页数动态：短章（十几页）等预热基本下完、worker 纯本地复制，
      //   速度接近"直接看"；长章设 30 秒上限，避免几百页一直卡着没动静。
      //   超时后转"缺哪页现补哪页"（见下面的 worker），补到一页复制一页。
      const urls: Array<string> = p.urls;
      if (Mhg.isMhg(rec.pathWord)) {
        const warmWait: number = Math.min(30000, 3000 + urls.length * 500);
        Logger.i(TAG, `其他图源预热等待 ${Math.round(warmWait / 1000)}s（${urls.length} 页）`);
        await Mhg.settle(rec.pathWord, rec.chapterUuid, warmWait);
      }
      rec.total = urls.length;
      const dir: string = Downloads.dirOf(rec.pathWord, rec.chapterUuid);
      Downloads.ensureDir(dir);
      let next: number = 0;
      let failed: number = 0;
      const worker = async (): Promise<void> => {
        while (true) {
          const i: number = next;
          next++;
          if (i >= urls.length) {
            return;
          }
          if (Downloads.isCancelling(rec.chapterUuid)) {
            return;
          }
          const file: string = `${dir}/${i}.jpg`;
          if (Downloads.fileReady(file)) {
            rec.done++;
            Downloads.notifyDone++;
            Downloads.bump();
            continue;
          }
          /*
           * ★★ 先定来源，再决定要不要节流 —— 这次提速的关键。
           *
           * 其他图源的页本质是**本地缓存里的 `file://`**（下载队列只是把它从
           * `<filesDir>/mhg/...` 复制到 `<filesDir>/downloads/...`）。复制一份
           * 本地文件不发一个 HTTP 请求、零风控风险。可旧代码不管三七二十一，
           * 每页都先 `await waitTurn()` 过一遍 120ms 的全局节流阀 —— 19 页就
           * 白白等掉 2.3 秒，100 页等 12 秒，这正是"一页一页下好慢"的主因。
           *
           * 新逻辑：`file://` 是本地复制，**直接跳过节流**；只有真正的网络
           * 图源（拷贝漫画等）才过节流阀。这样其他图源整章几乎是瞬间复制完，
           * 网络图源的 QPS 上限则完全不变（节流阀还钉在那里）。
           */
          let src: string = urls[i];
          if (Mhg.isMhg(rec.pathWord)) {
            // 缓存缺这一页时**现补**（Mhg 自己管并发与退避），别拿不存在的路径去复制
            const local: string = Mhg.localPage(rec.pathWord, rec.chapterUuid, i);
            if (local.length === 0) {
              const fixed: string = await Mhg.fixPage(rec.pathWord, rec.chapterUuid, i);
              if (fixed.length > 0) {
                src = fixed;
              }
            } else {
              src = local;
            }
          }
          const localCopy: boolean = src.startsWith('file://');
          if (!localCopy) {
            // 限流防线第一层：仅网络请求做全局节流（两次请求间隔 ≥ GAP_MS）
            await Downloads.waitTurn();
          }
          let r: HttpResult = await Http.download(src, file);
          // 单张失败重试（退避）——图床偶发 5xx/超时不该毁掉整话
          let attempt: number = 0;
          while (!r.ok && attempt < Downloads.RETRY_PER_IMAGE
            && !Downloads.isCancelling(rec.chapterUuid)) {
            attempt++;
            await Downloads.sleep(Downloads.RETRY_BACKOFF_MS * attempt);
            if (!localCopy) {
              await Downloads.waitTurn();
            }
            r = await Http.download(src, file);
          }
          if (r.ok && Downloads.fileReady(file)) {
            rec.done++;
            Downloads.notifyDone++;
            Downloads.streak = 0;
            // 连续成功一阵 → 从减速档回升到正常档（AIMD 的"加"）
            Downloads.okStreak++;
            if (Downloads.okStreak >= Downloads.OK_RECOVER && Downloads.gapMs !== Downloads.GAP_MS) {
              Downloads.gapMs = Downloads.GAP_MS;
              Downloads.okStreak = 0;
              Logger.i(TAG, '限流已缓解，下载速率回到正常档');
            }
          } else {
            failed++;
            Downloads.streak++;
            Logger.w(TAG, `第${i + 1}张失败（重试 ${attempt} 次）：${r.err}，连续失败 ${Downloads.streak}`);
            // 限流防线第二层：连续失败到阈值 → 疑似被限流（图片侧的 4xx 拿不到原文，
            // 一律按限流保守处理）：降速 + 全队列冷静一段时间
            if (Downloads.streak >= Downloads.STREAK_LIMIT) {
              Downloads.gapMs = Downloads.GAP_SLOW_MS;
              Downloads.okStreak = 0;
              Logger.w(TAG, `连续失败 ${Downloads.streak} 张，疑似限流：减速到 ${Downloads.GAP_SLOW_MS}ms`
                + ` 并暂停 ${Downloads.COOL_MS / 1000} 秒`);
              await Downloads.sleep(Downloads.COOL_MS);
              Downloads.streak = 0;
            }
          }
          Downloads.bump();
          // 通知栏进度（内部节流：MIN_GAP 内不重复发；失败只记日志、不影响下载）
          if (DlNotify.isActive()) {
            DlNotify.progress(Downloads.notifyDone, Downloads.notifyTotal(),
              `${rec.comicName} · ${rec.chapterName}`).then(() => {});
          }
        }
      };
      const workers: Array<Promise<void>> = [];
      for (let w = 0; w < Downloads.CONCURRENCY; w++) {
        workers.push(worker());
      }
      await Promise.all(workers);
      if (Downloads.isCancelling(rec.chapterUuid)) {
        // 取消：目录已由 remove() 删除，这里只把自己从队列状态里摘干净
        Downloads.removeDir(dir);
        Downloads.drop(rec.chapterUuid);
        Logger.i(TAG, `已取消下载：${rec.comicName} · ${rec.chapterName}`);
        return;
      }
      rec.updatedAt = Date.now();
      rec.status = failed === 0 ? Downloads.STATUS_DONE : Downloads.STATUS_FAILED;
      Downloads.save();
      Logger.i(TAG, `下载结束：${rec.comicName} · ${rec.chapterName} ${rec.done}/${rec.total}，失败 ${failed}`);
    } catch (err) {
      rec.status = Downloads.STATUS_FAILED;
      Downloads.save();
      Logger.w(TAG, `下载异常：${Logger.errText(err as ESObject)}`);
    }
  }

  private static isCancelling(chapterUuid: string): boolean {
    return Downloads.cancelling.indexOf(chapterUuid) >= 0;
  }

  /**
   * 全局请求节流阀：保证两次图片请求的间隔 ≥ 当前档位（`gapMs`）。
   *
   * 无论几个 worker 并发、跑的是哪一话，都从这里排队 —— 图床限流看的是
   * "单位时间的请求数"（并发数只是表象、**请求节奏**才是真正被限的原因），
   * 所以节流必须做成全局的，而不是每章各限各的。
   *
   * ★ 必须是 **while 循环**：两个 worker 可能在同一个 `sleep` 上"同时醒来"，
   *   谁先醒来谁抢到名额、另一个**重新检查后接着等** —— 实测过 v1（单次 if）
   *   的竞态：日志里请求发起时刻成对出现（+320ms 紧跟 +2ms），等于两个并发
   *   在抢免费名额，实际速率是设计值的两倍。
   */
  private static async waitTurn(): Promise<void> {
    while (true) {
      const now: number = Date.now();
      const wait: number = Downloads.lastReqAt + Downloads.gapMs - now;
      if (wait <= 0) {
        Downloads.lastReqAt = Date.now();
        return;
      }
      await Downloads.sleep(wait);
    }
  }

  /**
   * 从服务端限流文案里解析"还要等几秒"。
   *
   * 站点（DRF）的原文形如：
   * `Request was throttled. Expected available in 4 seconds.`
   * 是限流但解析不出数字时保守等 4 秒；完全不是限流返回 0（调用方据此判真失败）。
   */
  private static throttleSeconds(text: string): number {
    const low: string = text.toLowerCase();
    if (low.indexOf('throttl') < 0 && low.indexOf('限流') < 0
      && low.indexOf('too many') < 0) {
      return 0;
    }
    const key: string = 'available in ';
    const i: number = low.indexOf(key);
    if (i < 0) {
      return 4;
    }
    const tail: string = low.substring(i + key.length);
    let digits: string = '';
    for (let k = 0; k < tail.length; k++) {
      const ch: string = tail.charAt(k);
      if (ch >= '0' && ch <= '9') {
        digits += ch;
      } else {
        break;
      }
    }
    const n: number = digits.length > 0 ? int(digits) : 0;
    // 合理范围之外的值不采信（服务端偶发乱数不至于把队列钉死）
    return n > 0 && n <= 120 ? n : 4;
  }

  private static sleep(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(() => {
        resolve();
      }, ms);
    });
  }

  private static drop(chapterUuid: string): void {
    for (let i = Downloads.records.length - 1; i >= 0; i--) {
      if (Downloads.records[i].chapterUuid === chapterUuid) {
        Downloads.records.splice(i, 1);
      }
    }
    const k: number = Downloads.cancelling.indexOf(chapterUuid);
    if (k >= 0) {
      Downloads.cancelling.splice(k, 1);
    }
    Downloads.save();
  }

  // ---------------------------------------------------------------- 文件

  /** 下载记录对应的目录（绝对路径） */
  private static dirOf(pathWord: string, chapterUuid: string): string {
    return `${Downloads.root}/${pathWord}/${chapterUuid}`;
  }

  // ---------------------------------------------------------------- 外部模块共用的路径

  /** 某章节下载目录的绝对路径（超分模块等外部调用方用） */
  static dirOfRecord(rec: DownloadRecord): string {
    return Downloads.dirOf(rec.pathWord, rec.chapterUuid);
  }

  /** 某页源文件的绝对路径（下载固定存 `N.jpg`） */
  static pagePath(rec: DownloadRecord, index: number): string {
    return `${Downloads.dirOf(rec.pathWord, rec.chapterUuid)}/${index}.jpg`;
  }

  /** 沙箱 files 根目录（`downloads` 的上一级；超分输出等外部模块共用） */
  static filesRoot(): string {
    const suffix: string = '/downloads';
    return Downloads.root.endsWith(suffix)
      ? Downloads.root.substring(0, Downloads.root.length - suffix.length)
      : Downloads.root;
  }

  private static ensureDir(path: string): void {
    try {
      if (!fileIo.accessSync(path)) {
        fileIo.mkdirSync(path, true);
      }
    } catch (err) {
      Logger.w(TAG, `建目录失败 ${path}：${Logger.errText(err as ESObject)}`);
    }
  }

  /** 递归删除目录（`rmdirSync` 只吃一个参数、且只删空目录，所以手动下钻） */
  private static removeDir(path: string): void {
    try {
      if (path.length === 0 || !fileIo.accessSync(path)) {
        return;
      }
      const names: Array<string> = fileIo.listFileSync(path);
      for (let i = 0; i < names.length; i++) {
        const child: string = `${path}/${names[i]}`;
        if (fileIo.statSync(child).isDirectory()) {
          Downloads.removeDir(child);
        } else {
          fileIo.unlinkSync(child);
        }
      }
      fileIo.rmdirSync(path);
    } catch (err) {
      Logger.w(TAG, `删目录失败 ${path}：${Logger.errText(err as ESObject)}`);
    }
  }

  /** 文件存在且非空 = 这张图已经下好 */
  private static fileReady(path: string): boolean {
    try {
      return fileIo.accessSync(path) && fileIo.statSync(path).size > 0;
    } catch (err) {
      return false;
    }
  }

  // ---------------------------------------------------------------- 持久化

  private static save(): void {
    Prefs.putString(Downloads.KEY, JSON.stringify(Downloads.records));
    Downloads.bump();
  }

  /** 版本号 +1：UI（书架"下载"页）用 `@StorageProp(APP_KEY)` 监听刷新 */
  private static bump(): void {
    Downloads.version++;
    AppStorage.setOrCreate<number>(Downloads.APP_KEY, Downloads.version);
  }

  private static decode(raw: string): Array<DownloadRecord> {
    if (raw.length === 0) {
      return [];
    }
    const v: ESObject | undefined = parse(raw);
    const a: Array<ESObject> = arr(v);
    const out: Array<DownloadRecord> = [];
    for (let i = 0; i < a.length; i++) {
      const r: DownloadRecord = DownloadRecord.from(a[i]);
      if (r.chapterUuid.length > 0) {
        out.push(r);
      }
    }
    return out;
  }
}
