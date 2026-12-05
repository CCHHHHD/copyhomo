import { Logger } from '../common/Logger';

const TAG: string = 'MhgBridge';

/**
 * 一次"章节页探测"的结果。
 *
 * 其他图源把整章的图片地址藏在混淆脚本里，原始 HTML 里搜不到任何图床域名
 * （实测：章节页 38KB，最终由脚本 `document.write` 出 `#mangaFile` 与 `#imgPreLoad`）。
 * 所以只能让页面脚本自己跑一遍，再从 DOM 里读回这三个值：
 *
 * - `a`：第 1 页地址（`#mangaFile` 的 src）
 * - `b`：第 2 页地址（`#imgPreLoad` 的 src，页面为翻页预加载的那张）
 * - `n`：总页数（`#pageSelect` 的 option 数）
 *
 * 有了 `a`/`b` 就能反推出文件名步长，往后每一页都能拼出来 —— 不必逐页翻。
 */
export class MhgProbe {
  a: string = '';
  b: string = '';
  n: number = 0;
  title: string = '';
  /**
   * 页面里扫到的全部图床地址（去重，最多 8 条）。
   *
   * ★ 为什么需要它：章节页 DOM 里**只有当前页 + 下一张预加载**（站点是单页翻页模式，
   *   不是长条滚动），`#imgPreLoad` 偶尔会因为懒加载没触发而为空。这时 `al` 就是
   *   "第二页地址"的最后来源；再拿不到才需要真的去翻页。
   */
  al: Array<string> = [];
  /**
   * 站点脚本里**完整的图片清单**（按页码顺序，已是完整 URL）。
   *
   * ★ 关键：其他图源的图名不保证连续！实测 JOJO 第九部第 41 话 19 页对应的
   *   文件是 `001,002,004,005,006,008,…,025`（缺 003/007/011/015/017/021）。
   *   用「第 1 页 + 步长」推算会把第 3 页的图写到第 4 格 —— 正是用户看到的
   *   "3、4 页同一张、越往后越乱"。这份清单直接来自站点初始化脚本，
   *   是唯一可信的页码↔文件映射。
   */
  fl: Array<string> = [];
  /** 当前 `#mangaFile` 对应第几页（`#pageSelect.selectedIndex + 1`，没有选择器时为 0） */
  cur: number = 0;
  /**
   * 逐页定位时，站点在那一页给出的真实地址（`a` 就是它）。
   *
   * ★ 为什么需要"定位"而不是继续推算：图片名并不总是等差 ——
   *   有的章节第 1 页是汉化组声明图（`notice_1.jpg`），第 2 页起才是 `000001`；
   *   有的长章节中途换目录。推算出来的第 N 页会 404，而站点自己的翻页器
   *   永远知道正确答案。定位一次约 1–2 秒，只在"这一页推错了"时才用。
   */
  locPage: number = 0;
  /**
   * 读到这份 DOM 时页面自己的地址（`location.href`）。
   *
   * ★ 用来做"这一章到底是哪一章"的最后校验：隐藏 Web 只有一个实例，
   *   上一章的迟到回调 / 302 到别处都可能让 DOM 与请求的章节对不上。
   *   上层比对 `/comic/<作品>/<章节>.html` 不一致就整份丢弃 —— 宁可不显示，
   *   也不能把别的漫画的页当成这一话（"打开 JOJO 显示久留美"）。
   */
  pageUrl: string = '';
  /**
   * 诊断串（`has=true imgs=3 rs=complete html=38412`）。
   *
   * 真机上"页面跑没跑出图片地址"是黑盒：可能是脚本没执行、可能是站点换了模板、
   * 也可能是被拦成了验证页。把这几项带回来，失败提示才说得清是哪种。
   */
  dbg: string = '';
}

/** 探测结果 + 失败原因（ArkTS 没有 out 参数，一起带回来） */
export class MhgProbeResult {
  value: MhgProbe | undefined = undefined;
  error: string = '';
}

/** 排队中的一个探测任务（组件侧从队列里取） */
export class MhgJob {
  url: string = '';
  seq: number = 0;
  settled: boolean = false;
  index: number = 0;
  /**
   * 任务类型：
   * - `0` 普通探测：读第 1 页 + 第 2 页 + 总页数；
   * - `1` 定位：翻到 `page` 页，把那**一页**的真实地址读回来。
   */
  kind: number = 0;
  /** `kind = 1` 时的目标页（1-based） */
  page: number = 0;
  resolve: (r: MhgProbeResult) => void = () => {};

  constructor(url: string, seq: number, index: number) {
    this.url = url;
    this.seq = seq;
    this.index = index;
  }
}

/**
 * 隐藏 Web 宿主与业务代码之间的桥。
 *
 * ## 为什么要桥
 *
 * `Web` 是 UI 组件，只能在组件树里；而"取图片地址"是数据层的事
 * （下载队列、离线预取都要用）。所以：
 *
 * - 数据层调 `probe(url)` → 任务入队 → bump `KEY_TICK`
 * - 挂在根页面的 `MhgWebHost` 监听到 tick → 取任务 → 加载 → `runJavaScript` 提取
 * - 完成后 `complete()` 把 Promise 兑现，宿主接着取下一个任务
 *
 * **串行**：只有一个 Web 实例，同时只跑一个任务。探测一次约 1–3 秒，
 * 下载时逐话探测，串行足够，也避免被站点当异常流量。
 */
export class MhgBridge {
  /** 任务队列版本号（AppStorage 键）；宿主 `@StorageProp` 监听它来取活 */
  static readonly KEY_TICK: string = 'mhgBridgeTick';
  /**
   * 是否该把隐藏 Web 挂起来（AppStorage 键）。
   *
   * ★ **按需挂载**：`Web` 一旦创建就会拉起内核。首页永远用不到其他图源时不该为它付这份开销；
   *   更重要的是——万一某台设备上 Web 内核不可用，也只会让其他图源功能失败，
   *   而不是把整个应用启动搞成白屏。
   */
  static readonly KEY_HOST: string = 'mhgHostOn';

  private static tick: number = 0;
  private static seq: number = 0;
  private static queue: Array<MhgJob> = [];
  private static mounted: boolean = false;
  private static waiting: number = 0;

  /** 宿主挂载/卸载时调用 */
  static markMounted(on: boolean): void {
    MhgBridge.mounted = on;
    Logger.i(TAG, `网页宿主 ${on ? '已挂载' : '已卸载'}`);
    if (on) {
      MhgBridge.wake();
    }
  }

  /** 请求把隐藏 Web 挂起来（幂等；Index 监听 `KEY_HOST` 决定是否渲染） */
  static ensureHost(): void {
    if (MhgBridge.mounted) {
      return;
    }
    try {
      AppStorage.setOrCreate<boolean>(MhgBridge.KEY_HOST, true);
    } catch (err) {
      // AppStorage 未就绪：交给超时兜底
    }
  }

  static isMounted(): boolean {
    return MhgBridge.mounted;
  }

  /** 把任务推进队列并唤醒宿主 */
  static probe(url: string, timeoutMs: number = 30000): Promise<MhgProbeResult> {
    return MhgBridge.enqueue(url, 0, 0, timeoutMs);
  }

  /**
   * 让站点翻到第 `page` 页，把**那一页**的真实图片地址读回来。
   *
   * 只在"按命名规律推算的地址打不开"时使用（推算错的章节、中途换目录的长章）。
   * 一次约 1–3 秒（加载页面 + 切一页 + 等 DOM 重写），比整章猜错强得多。
   */
  static locate(url: string, page: number): Promise<MhgProbeResult> {
    return MhgBridge.enqueue(url, 1, page, 18000);
  }

  private static enqueue(url: string, kind: number, page: number,
    timeoutMs: number): Promise<MhgProbeResult> {
    return new Promise<MhgProbeResult>((resolve: (r: MhgProbeResult) => void) => {
      // 宿主是**按需挂载**的：第一次用到其他图源时这里把它叫起来
      MhgBridge.ensureHost();
      MhgBridge.seq++;
      const job: MhgJob = new MhgJob(url, MhgBridge.seq, MhgBridge.seq);
      job.kind = kind;
      job.page = page;
      job.resolve = resolve;
      MhgBridge.queue.push(job);
      MhgBridge.waiting++;
      MhgBridge.wake();
      // 宿主一直没起来（Web 内核不可用）时别让调用方干等 30 秒
      setTimeout(() => {
        if (!job.settled && !MhgBridge.mounted) {
          MhgBridge.complete(job, undefined, '内置网页组件没能启动（这台设备可能不支持）');
        }
      }, 8000);
      setTimeout(() => {
        if (!job.settled) {
          MhgBridge.complete(job, undefined, `章节页解析超时（${Math.round(timeoutMs / 1000)} 秒）`);
        }
      }, timeoutMs);
    });
  }

  /** 宿主取下一个任务（没有就返回 undefined） */
  static next(): MhgJob | undefined {
    const job: MhgJob | undefined = MhgBridge.queue.shift();
    return job;
  }

  /** 队列里还有多少任务 */
  static pending(): number {
    return MhgBridge.queue.length;
  }

  /** 任务定案（成功或失败都走这里，保证调用方的 Promise 一定兑现） */
  static complete(job: MhgJob, value: MhgProbe | undefined, error: string = ''): void {
    if (job.settled) {
      return;
    }
    job.settled = true;
    if (MhgBridge.waiting > 0) {
      MhgBridge.waiting--;
    }
    const r: MhgProbeResult = new MhgProbeResult();
    r.value = value;
    r.error = error;
    if (value === undefined) {
      Logger.w(TAG, `探测失败 ${MhgBridge.tail(job.url)}：${error}`);
    } else {
      Logger.i(TAG, `探测成功 ${MhgBridge.tail(job.url)}：${value.n} 页 ${value.title}`);
    }
    job.resolve(r);
  }

  /** 清空队列（页面销毁时不用调；这里给"卡死自救"留的口子） */
  static reset(): void {
    MhgBridge.queue = [];
  }

  private static wake(): void {
    MhgBridge.tick++;
    try {
      AppStorage.setOrCreate<number>(MhgBridge.KEY_TICK, MhgBridge.tick);
    } catch (err) {
      // AppStorage 在极早期可能还没就绪，忽略：宿主挂载时会自己 pump 一次
    }
  }

  private static tail(url: string): string {
    const i: number = url.indexOf('/comic/');
    return i >= 0 ? url.substring(i) : url;
  }
}
