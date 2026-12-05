import { webview } from '@kit.ArkWeb';
import { MhgBridge, MhgJob, MhgProbe } from '../logic/MhgBridge';
import { Logger } from '../common/Logger';
import { parse, str, int, field, arr } from '../common/Json';

const TAG: string = 'MhgWeb';

/**
 * 隐藏的 Web 宿主 —— 只干一件事：把其他图源章节页跑一遍，读回前两页图片地址与总页数。
 *
 * ## 为什么非要有它
 *
 * 章节页的图片地址是**混淆脚本 + 外链 JS 运行时**才算出来的：
 *   - 原始 HTML 6KB，搜不到任何图床域名；
 *   - 里面只有一段 packer 混淆的 `T.K({...}).5()`，参数（页数、路径、密钥）全是变量，
 *     变量由 `cf.mhgui.com/scripts/*.js` 定义。
 * 所以"纯 Http + 正则"这条路根本走不通 —— 逆那套 JS 换个版本就废，让页面自己跑最稳。
 *
 * ## 几个刻意的取舍
 *
 * - **尺寸 360×640、透明度 0**：1×1 会让页面按极窄视口排版，懒加载/预加载可能不触发；
 *   完全不可见（visibility:none / 0 尺寸）又可能被内核判定为"不需要渲染"而暂停脚本。
 *   `opacity(0)` 只是合成阶段把整棵子树画成全透明 —— ArkWeb 内核照常渲染、脚本照跑，
 *   但肉眼绝对看不见。★ 曾经用 0.01，结果在透明背景的 Tab 内容下把网页里的 Banner
 *   轮播透了出来（搜索页左下角一块会自己翻页的暗淡画面），改成 0 根治。
 * - **`hitTestBehavior(None)`**：它浮在最上层，不关掉会吞掉阅读器的点击。
 * - **串行**：一个实例、一次一个任务（见 `MhgBridge`）。
 * - **桌面 UA → 移动 UA 两轮**：站点对两种 UA 走不同模板，桌面那套若被反爬挡掉，
 *   移动那套有时还能出（结构不同，靠扫 `<img>` 兜底）。
 * - **忽略证书错误**：用户挂代理时，`cf.mhgui.com` 的外链 JS 常因中间人证书被拒，
 *   表现正好是"页面能开、图永远不出来"。这里直接放行（只影响这个隐藏页）。
 */
@Component
export struct MhgWebHost {
  @StorageProp(MhgBridge.KEY_TICK) @Watch('onTick') tick: number = 0;

  private static readonly UA_PC: string =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
    + '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';
  private static readonly UA_MOBILE: string =
    'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 '
    + '(KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1';
  /** 每轮最多读几次 DOM（400ms 一次 ≈ 8.8 秒；翻页那一轮要多给几拍） */
  private static readonly ROUND: number = 22;
  /** 翻到第 2 页后，留给站点脚本重写 `#mangaFile` 的时间（毫秒） */
  private static readonly JUMP_MS: number = 650;

  @State private src: string = 'about:blank';

  private ctrl: webview.WebviewController = new webview.WebviewController();
  private attached: boolean = false;
  private busy: boolean = false;
  private job: MhgJob | undefined = undefined;
  private tries: number = 0;
  /** 是否已经在读 DOM（`onPageEnd` 与"加载后 2.6 秒"两条路只允许一条在跑） */
  private extracting: boolean = false;
  /** 是否已经切到移动 UA 重试过 */
  private mobile: boolean = false;
  private timer: number = -1;
  private watchdog: number = -1;
  private kickoff: number = -1;
  /** 最近一次拿到的探测结果（失败时用它拼诊断文案） */
  private last: MhgProbe | undefined = undefined;
  /**
   * 采集阶段：0 = 还没翻页；1 = 已经跳到第 2 页、等它把地址写出来。
   *
   * 站点是**单页翻页模式**：DOM 里永远只有当前页和下一张预加载图。
   * 所以"第 2 页地址"要么来自 `#imgPreLoad` / 全页扫描，要么就自己去翻一页。
   * 两页地址一到手就能反推文件名步长（`000001`→`001002` 步长 1001），
   * 后面几十页不用逐页翻。
   */
  private phase: number = 0;
  private firstA: string = '';
  /**
   * 翻页**之前**显示的图片地址。
   *
   * ★ 定位第 N 页时不能拿 `firstA`（进任务时第 1 页）来判断地址有没有换：
   *   从第 3 页翻到第 4 页，`#mangaFile` 还是第 3 页的图，它当然不等于第 1 页，
   *   旧逻辑就误判"翻页成功"，把第 3 页的地址写成第 4 页 —— 两页显示同一张，
   *   后面越翻越乱。必须跟"翻页前那一刻的地址"比。
   */
  private beforeJump: string = '';
  private firstN: number = 0;
  private firstT: string = '';
  /** 是否已经尝试过翻页催地址（避免在单页章节里空转） */
  private jumped: boolean = false;
  /**
   * 任务世代号。
   *
   * ★ 每个任务加载新 URL 时 +1；`runJavaScript` 的回调里比对它。
   *   没有这个号时，上一页（甚至上一部漫画）迟到的脚本结果会被当成
   *   **当前任务**的结果消费掉 —— 真机现场：先开《久留美》没加载完就退出，
   *   再开《JOJO》，画面里显示的却是《久留美》的页。根因就是这里：
   *   `.then()` 只判断了 `busy` 和 `job !== undefined`，而新任务恰好满足这两条。
   */
  private gen: number = 0;
  /** `kind = 1`（定位）时的目标页（1-based） */
  private target: number = 0;

  aboutToAppear(): void {
    MhgBridge.markMounted(true);
  }

  aboutToDisappear(): void {
    this.clearTimers();
    MhgBridge.markMounted(false);
  }

  /** 队列有新任务时被唤醒 */
  private onTick(): void {
    this.pump();
  }

  private pump(): void {
    if (!this.attached || this.busy) {
      return;
    }
    const job: MhgJob | undefined = MhgBridge.next();
    if (job === undefined) {
      return;
    }
    this.busy = true;
    this.job = job;
    this.gen++;
    this.tries = 0;
    this.mobile = false;
    this.extracting = false;
    this.last = undefined;
    this.phase = 0;
    this.firstA = '';
    this.beforeJump = '';
    this.firstN = 0;
    this.firstT = '';
    this.jumped = false;
    this.target = job.kind === 1 ? job.page : 0;
    this.applyUa(MhgWebHost.UA_PC);
    Logger.i(TAG, job.kind === 1
      ? `加载章节页定位第 ${job.page} 页 ${job.url}`
      : `加载章节页 ${job.url}`);
    try {
      this.ctrl.loadUrl(job.url);
    } catch (err) {
      this.finish(undefined, `加载章节页失败：${Logger.errText(err as ESObject)}`);
      return;
    }
    // 兜底看门狗：页面卡住时不要让调用方等到天荒地老（探测层还有一层超时）
    this.watchdog = setTimeout(() => {
      if (this.busy && this.job !== undefined && this.job.seq === job.seq) {
        this.finish(undefined, '章节页加载超时');
      }
    }, 40000);
    // ★ `onPageEnd` 不是万能的：页面里有长连接/大图时它可能迟迟不来。
    //   1 秒后就开始自己读（`extracting` 保证两条路不会同时跑）。
    //   ★ 原来是 2.6 秒 —— 章节页脚本通常 0.6–1.2 秒就写完 `#mangaFile`，
    //   硬等 2.6 秒纯粹是在给"打开一话要等特别久"添砖。读早了只是空转一拍，
    //   400ms 后接着读，不会误判成功。
    this.kickoff = setTimeout(() => {
      this.extract();
    }, 1000);
  }

  private applyUa(ua: string): void {
    try {
      this.ctrl.setCustomUserAgent(ua);
    } catch (err) {
      Logger.w(TAG, `设置 UA 失败：${Logger.errText(err as ESObject)}`);
    }
  }

  private onEnd(url: string): void {
    if (!this.busy || this.job === undefined) {
      return;
    }
    // 站点会 302 到其它镜像域名，所以不比对完整 URL，认"章节页"路径即可。
    // ★ 但必须比对**是哪一章**：`onPageEnd` 会迟到，上一章的结束事件落在
    //   新任务身上时，读到的还是上一章的 DOM（"开 JOJO 看到久留美"的另一半原因）。
    if (url.indexOf('/comic/') < 0 && url.indexOf('manhua' + 'gui') < 0 && url.indexOf('mhgui') < 0) {
      return;
    }
    if (!MhgWebHost.sameChapter(this.job.url, url)) {
      Logger.w(TAG, `忽略上一章迟到的 onPageEnd：${MhgWebHost.chapterKey(url)}`);
      return;
    }
    this.extract();
  }

  /** `/comic/1031/9148.html` → `1031/9148` */
  private static chapterKey(u: string): string {
    const m: RegExpExecArray | null = new RegExp('/comic/([0-9]+)/([0-9]+)').exec(u);
    return m !== null ? `${m[1]}/${m[2]}` : '';
  }

  /**
   * 两个 URL 是不是同一章（作品号 + 章节号都要一致）。
   *
   * ★ 旧版"任一侧解析不出就放行"是串台漏洞：移动版 URL 换了形态、或
   *   `onPageEnd` 报的是域名根，都会让上一章的事件通过校验、读走上一章的 DOM。
   *   现在解析不出就一律不认（宁可多等一拍，也绝不读错章）。
   */
  private static sameChapter(jobUrl: string, loaded: string): boolean {
    const a: string = MhgWebHost.chapterKey(jobUrl);
    const b: string = MhgWebHost.chapterKey(loaded);
    return a.length > 0 && a === b;
  }

  /** 启动（或在重试前重启）DOM 读取链 */
  private extract(): void {
    if (!this.busy || this.job === undefined || this.extracting) {
      return;
    }
    this.extracting = true;
    this.step();
  }

  /**
   * 读一次 DOM。页面脚本是异步写 `#mangaFile` 的，`onPageEnd` 时未必已经写完，
   * 所以拿不到就等一拍再试。
   */
  private step(): void {
    if (!this.busy || this.job === undefined) {
      this.extracting = false;
      return;
    }
    const gen: number = this.gen;
    // ★ 站点的真实结构（DOM 存档 E:/work2026/tmpwork/dom.html）：
    //   1. `#mangaFile` 是 <img> 本身，src 已是完整图床地址；
    //   2. `#imgPreLoad` 是**包着 <img> 的 div**，直接读 div.src 是 undefined；
    //   3. `#pageSelect` 是 <select>，option 数即总页数；
    //   4. **DOM 里只有当前页 + 下一张预加载** —— 站点是单页翻页，不是长条滚动，
    //      所以"拿到第 1 页就等于拿到全章"是错的，必须再搞到第 2 页才能推步长。
    this.ctrl.runJavaScript(MhgWebHost.JS_PROBE).then((raw: string) => {
      // ★ 世代号不匹配 = 这是上一次加载（甚至上一部漫画）的结果，直接丢弃。
      //   不比对的话新任务的 `busy`/`job` 检查都能通过，旧页面的地址会被当成本章的。
      if (gen !== this.gen) {
        return;
      }
      if (!this.busy || this.job === undefined) {
        this.extracting = false;
        return;
      }
      const probe: MhgProbe | undefined = MhgWebHost.decode(raw);
      if (probe !== undefined) {
        this.last = probe;
      }
      if (probe !== undefined && probe.a.length > 0 && this.consume(probe)) {
        return;
      }
      this.tries++;
      // 连第 1 页都没出来：不用把 22 拍全耗完 —— 4 秒还是一片空白，
      // 基本就是桌面模板被拦/脚本没跑，直接换移动视图更划算。
      if (this.firstA.length === 0 && this.tries >= 10 && !this.mobile) {
        this.retryMobile();
        return;
      }
      if (this.tries >= MhgWebHost.ROUND) {
        this.giveUp();
        return;
      }
      // 翻页那几拍多等一会儿：站点要把新图写进 `#mangaFile` 才算数
      this.wait(this.phase === 1 || this.phase === 12 ? MhgWebHost.JUMP_MS : 400);
    }).catch((err: ESObject) => {
      if (gen !== this.gen) {
        return;
      }
      this.tries++;
      if (this.tries >= MhgWebHost.ROUND) {
        this.giveUp();
        return;
      }
      this.wait(400);
    });
  }

  /**
   * 消化一次读取结果；返回 `true` 表示任务已经定案（成功或已放弃）。
   *
   * 分两个阶段：
   * - `phase 0`：读当前页；能顺手拿到第 2 页就收工，拿不到就翻页去"催"；
   * - `phase 1`：已经跳到第 2 页，等 `#mangaFile` 换成新地址 —— 那就是第 2 页。
   */
  private consume(p: MhgProbe): boolean {
    if (this.job !== undefined && this.job.kind === 1) {
      return this.consumeLocate(p);
    }
    // 已经翻到第 2 页：当前页就是我们要的"第二页"
    if (this.phase === 1) {
      if (p.a.length > 0 && p.a !== this.firstA) {
        this.jump(1);
        this.emit(this.firstA, p.a, Math.max(this.firstN, p.n), this.firstT);
        return true;
      }
      // ★ 还没翻过去时必须原地等：翻页后 DOM 里除了当前页还会有"第 3 页预加载"，
      //   这时候去读 `p.b` 会把第 3 页当成第 2 页，步长直接翻倍、整章错位。
      return false;
    }
    if (this.firstA.length === 0) {
      this.firstA = p.a;
      this.firstN = p.n;
      this.firstT = p.title;
      Logger.i(TAG, `第 1 页到手（共 ${p.n} 页）：${p.dbg}`);
    } else {
      this.firstN = Math.max(this.firstN, p.n);
    }
    // 第 2 页：优先站点预加载，其次全页扫描里的第二张
    let b: string = p.b;
    if (b === this.firstA) {
      b = '';
    }
    if (b.length === 0) {
      for (let i = 0; i < p.al.length; i++) {
        if (p.al[i] !== this.firstA) {
          b = p.al[i];
          break;
        }
      }
    }
    if (b.length > 0) {
      this.emit(this.firstA, b, this.firstN, this.firstT);
      return true;
    }
    // 页数 > 1 却没有第 2 页地址 → 自己翻一页，把地址催出来
    if (p.n > 1 && !this.jumped) {
      this.jumped = true;
      this.phase = 1;
      Logger.i(TAG, `只拿到第 1 页（共 ${p.n} 页），翻到第 2 页取地址`);
      this.jump(2);
      return false;
    }
    // 没有页码选择器：可能是滚动加载模板，滚一屏再看会不会追加图
    if (p.n === 0 && !this.jumped) {
      this.jumped = true;
      this.jump(2);
      return false;
    }
    // 真的只有一页（单页短篇/四格）
    if (p.n <= 1 && this.tries >= 3) {
      this.emit(this.firstA, '', 1, this.firstT);
      return true;
    }
    return false;
  }

  /** 组装结果并定案 */
  private emit(a: string, b: string, n: number, title: string): void {
    const p: MhgProbe = new MhgProbe();
    p.a = a;
    p.b = b === a ? '' : b;
    p.n = n;
    p.title = title;
    p.al = [];
    p.al.push(a);
    if (p.b.length > 0) {
      p.al.push(p.b);
    }
    p.dbg = this.last !== undefined ? this.last.dbg : '';
    p.pageUrl = this.last !== undefined ? this.last.pageUrl : '';
    /*
     * ★ 把页面扫到的**全部**图床地址一并带回去，而不是只给 a/b 两条。
     *   `#imgPreLoad` 偶尔装的不是第 2 页（可能是广告位/推荐封面/上一页），
     *   数据层要用整张候选表按命名规律挑出真正的下一页；只给两条的话
     *   一旦 b 选错就没有备选，整章步长直接错掉（页码混乱 + 重复画面）。
     */
    if (this.last !== undefined) {
      for (let i = 0; i < this.last.al.length; i++) {
        if (p.al.indexOf(this.last.al[i]) < 0) {
          p.al.push(this.last.al[i]);
        }
      }
      for (let i = 0; i < this.last.fl.length; i++) {
        if (p.fl.indexOf(this.last.fl[i]) < 0) {
          p.fl.push(this.last.fl[i]);
        }
      }
    }
    Logger.i(TAG, `探测定案：${n} 页，第 2 页${p.b.length > 0 ? '有' : '无'}，候选 ${p.al.length} 张，站点清单 ${p.fl.length} 张`);
    this.finish(p, '');
  }

  /**
   * 定位任务：翻到目标页，把那一页的地址读回来。
   *
   * 与普通探测的区别只在"什么时候算成功"：
   * 普通探测拿到第 1 页 + 第 2 页就收工；定位必须**确实落在第 `target` 页**上，
   * 否则返回失败（上层会保留原来的地址，不会把第 1 页当成第 N 页）。
   */
  private consumeLocate(p: MhgProbe): boolean {
    if (p.n > 0) {
      this.firstN = Math.max(this.firstN, p.n);
    }
    if (p.title.length > 0 && this.firstT.length === 0) {
      this.firstT = p.title;
    }
    // cur=0 表示模板没有 `#pageSelect`，不能当"第 0 页"使
    const cur: number = p.cur > 0 ? p.cur : 0;
    if (this.beforeJump.length === 0 && p.a.length > 0) {
      this.beforeJump = p.a;
    }
    /*
     * ★★ 必须确认真的落在目标页（JOJO 第九部 41 话：第 3、4 页同一张图的教训）
     *
     * 1. `cur === target`：页码选择器必须真的翻到位（设置 selectedIndex 是同步的，
     *    但站点换图是异步的，光看 cur 会在图还没换时就误判）；
     * 2. `p.a !== beforeJump`：图必须相对**翻页前**换了。旧版拿 `firstA`（任务
     *    开始时第 1 页）当基准，从第 3 页翻到第 4 页时旧图当然 ≠ 第 1 页，
     *    于是第 3 页的图被当成第 4 页写进地址表 —— 两页同图、越往后越乱。
     */
    if (p.a.length > 0 && this.target > 0 && cur === this.target
      && (this.target === 1 || this.beforeJump.length === 0 || p.a !== this.beforeJump)) {
      this.emitOne(p.a, this.target);
      return true;
    }
    // 没有选择器的移动模板：图换了**且文件名页码对得上**才算数
    if (this.phase === 12 && p.a.length > 0 && this.beforeJump.length > 0
      && p.a !== this.beforeJump && cur === 0) {
      const from: number = MhgWebHost.tailNum(this.beforeJump);
      const now: number = MhgWebHost.tailNum(p.a);
      const want: number = this.target - 1;
      if (from > 0 && (now - from === want || now - from === want * 1001
        || now - from === want * 2)) {
        this.emitOne(p.a, this.target);
        return true;
      }
      Logger.w(TAG, `定位第 ${this.target} 页：地址变了但页码对不上（${from}→${now}），继续等`);
    }
    if (this.firstA.length === 0 && p.a.length > 0) {
      this.firstA = p.a;
    }
    // 目标不是第 1 页 → 让页面自己翻过去（页码下拉 / 站点跳页函数 / 滚到底）
    if (this.target > 1 && !this.jumped) {
      this.jumped = true;
      this.phase = 12;
      // 以"发出翻页指令这一刻"显示的图为基准，而不是任务开始时的第 1 页
      if (p.a.length > 0) {
        this.beforeJump = p.a;
      }
      Logger.i(TAG, `定位第 ${this.target} 页（当前第 ${cur} 页）→ 翻页`);
      this.jump(this.target);
    }
    return false;
  }

  /** 定位结果：只带一个地址（`locPage` 标明它属于第几页） */
  private emitOne(u: string, page: number): void {
    const p: MhgProbe = new MhgProbe();
    p.a = u;
    p.b = '';
    p.n = this.firstN;
    p.title = this.firstT;
    p.cur = page;
    p.locPage = page;
    p.al = [];
    p.al.push(u);
    p.dbg = this.last !== undefined ? this.last.dbg : '';
    p.pageUrl = this.last !== undefined ? this.last.pageUrl : '';
    Logger.i(TAG, `定位成功：第 ${page} 页 ${u}`);
    this.finish(p, '');
  }

  /** 轮次用尽 */
  private giveUp(): void {
    // 定位任务：**只有确实落在目标页**才算成功，否则宁可失败
    //（把第 1 页的地址当第 N 页返回，会让上层把错图存成正式页）
    if (this.job !== undefined && this.job.kind === 1) {
      if (this.target <= 1 && this.firstA.length > 0) {
        this.emitOne(this.firstA, 1);
        return;
      }
      this.finish(undefined, `没能翻到第 ${this.target} 页`);
      return;
    }
    // 第 1 页有了：交给数据层按命名规律猜第 2 页（`Mhg.expand`）
    if (this.firstA.length > 0) {
      this.emit(this.firstA, '', this.firstN, this.firstT);
      return;
    }
    if (!this.mobile) {
      this.retryMobile();
      return;
    }
    const d: MhgProbe | undefined = this.last;
    const tail: string = d !== undefined && d.dbg.length > 0 ? `｜${d.dbg}` : '';
    this.finish(undefined, `章节页没有写出图片地址${tail}`);
  }

  private wait(ms: number): void {
    if (this.timer >= 0) {
      clearTimeout(this.timer);
      this.timer = -1;
    }
    this.timer = setTimeout(() => {
      this.step();
    }, ms);
  }

  /** 让页面跳页：优先页码下拉，其次站点暴露的全局函数，最后滚一屏 */
  private jump(page: number): void {
    this.ctrl.runJavaScript(MhgWebHost.jumpScript(page)).then((r: string) => {
      Logger.i(TAG, `翻页 → 第 ${page} 页：${r}`);
    }).catch((err: ESObject) => {
      Logger.w(TAG, `翻页失败：${Logger.errText(err)}`);
    });
  }

  /**
   * 桌面视图拿不到 → 换**移动视图**（`移动站点` + iPhone UA）再来一轮。
   *
   * 移动版页面没有侧栏、推荐位、广告位，DOM 干净得多；而且它的章节页通常是
   * **滚动加载**（往下拉才追加图），一次 `runJavaScript` 就能扫到多张图，
   * 正好补上桌面版"DOM 里只有当前页 + 预加载"的短板。
   *
   * 前两条路（`#mangaFile` / 全页扫描）是两种模板都适用的，所以这轮不用改脚本。
   */
  private retryMobile(): void {
    const job: MhgJob | undefined = this.job;
    if (job === undefined) {
      return;
    }
    const url: string = MhgWebHost.mobileUrl(job.url);
    Logger.i(TAG, `桌面视图没读到地址，改用移动视图重试 ${url}`);
    this.mobile = true;
    this.gen++;
    this.tries = 0;
    this.extracting = false;
    this.phase = 0;
    this.firstA = '';
    this.beforeJump = '';
    this.jumped = false;
    this.applyUa(MhgWebHost.UA_MOBILE);
    // 旧的那条"1 秒后开读"的定时器必须清掉：不清会在移动视图还没加载完时
    // 抢先读一次桌面页的残留 DOM
    if (this.kickoff >= 0) {
      clearTimeout(this.kickoff);
      this.kickoff = -1;
    }
    try {
      this.ctrl.loadUrl(url);
    } catch (err) {
      this.finish(undefined, `改用移动视图重试失败：${Logger.errText(err as ESObject)}`);
      return;
    }
    this.kickoff = setTimeout(() => {
      this.extract();
    }, 1000);
  }

  /** `https://示例站点/comic/1031/9148.html` → `https://移动站点/...` */
  private static mobileUrl(u: string): string {
    if (u.indexOf('://m.manhua' + 'gui.com/') >= 0) {
      return u;
    }
    if (u.indexOf('://www.manhua' + 'gui.com/') >= 0) {
      return u.replace('://www.manhua' + 'gui.com/', '://m.manhua' + 'gui.com/');
    }
    if (u.indexOf('://manhua' + 'gui.com/') >= 0) {
      return u.replace('://manhua' + 'gui.com/', '://m.manhua' + 'gui.com/');
    }
    return u;
  }

  /**
   * 读取当前页的全部线索。
   *
   * 返回值里 `al` 是"扫全页图床图"的结果：即使站点换了 id、预加载没触发，
   * 只要页面里还有别的图床 <img>，就还能捞到第 2 页。
   */
  private static readonly JS_PROBE: string = '(function(){try{'
    // ★ 取图地址的优先级：**懒加载原图 → srcset 里最大的一档 → src**
    //   （旧版把 src 放第一位，而站点常用小尺寸占位图当 src、真正的原图在
    //   `data-src`/`srcset` 里 —— 那样抓下来存进相册就会"比原图糊"。）
    + 'var seg=function(s){var a=s.split(" ");var u="";var w=1;'
    + 'for(var i=0;i<a.length;i++){var x=a[i];if(x.length===0)continue;'
    + 'if(u.length===0)u=x;else{w=parseFloat(x)||1;}}return [u,w];};'
    + 'var srcOf=function(el){if(!el)return "";'
    + 'var g=el.getAttribute?el.getAttribute.bind(el):null;'
    + 'if(g){var d=g("data-src")||g("data-original")||g("data-lazy-src")||g("data-echo");'
    + 'if(d&&d.length>10)return d;'
    + 'var ss=g("srcset");'
    + 'if(ss&&ss.length>0){var parts=ss.split(",");var best="";var bw=-1;'
    + 'for(var i=0;i<parts.length;i++){var t=seg(parts[i]);'
    + 'if(t[0].length>8&&t[1]>=bw){bw=t[1];best=t[0];}}'
    + 'if(best.length>0)return best;}}'
    + 'return el.src||"";};'
    + 'var pick=function(el){if(!el)return null;if(el.tagName==="IMG")return el;'
    + 'var a=el.getElementsByTagName?el.getElementsByTagName("img"):null;'
    + 'return a&&a.length>0?a[0]:null;};'
    + 'var ok=function(u){return !!u&&u.indexOf("http")===0'
    + '&&(u.indexOf("hamreus")>=0||u.indexOf("/ps1/")>=0||u.indexOf("/ps2/")>=0);};'
    + 'var imgs=document.getElementsByTagName("img");var al=[];'
    + 'for(var i=0;i<imgs.length;i++){var u=srcOf(imgs[i]);'
    + 'if(ok(u)&&al.indexOf(u)<0)al.push(u);}'
    + 'var m=pick(document.getElementById("mangaFile"));'
    + 'var p=pick(document.getElementById("imgPreLoad"));'
    + 'var a=srcOf(m);var b=srcOf(p);'
    + 'if(!ok(a)&&al.length>0)a=al[0];'
    + 'if(!ok(b)&&al.length>1)b=al[1];'
    + 'var s=document.getElementById("pageSelect");'
    + 'var n=s?s.options.length:0;var cur=s?s.selectedIndex+1:0;'
    // ★ 第三重页数来源：站点在服务端就写了 `(<span id="page">1</span>/24)`。
    //   pageSelect 由脚本异步填充，脚本被拦/模板换版时它是空的（离线存档
    //   ch.html 正是 `<select id="pageSelect"></select>`），这时 n 会是 0 →
    //   上层只能猜成 1 页 —— 这就是"有的话/卷只有一页"的根因。
    //   #page 的父节点文本是 "(1/24)"，不受脚本影响，最可靠。
    + 'var pg=document.getElementById("page");'
    + 'var nt=pg&&pg.parentNode?pg.parentNode.textContent||"":"";'
    + 'var pm=/\\/([0-9]{1,4})\\s*\\)?/.exec(nt);'
    + 'var pn=pm?parseInt(pm[1],10):0;'
    // ★ 服务端写死的 `(1/19)` 优先于脚本填充的 pageSelect。
    //   旧版取两者最大值：pageSelect 一旦被脚本塞进"上一话/下一话"选项，
    //   n 就会偏大，阅读器页码整体错乱。服务端标记不会受脚本污染。
    + 'if(pn>0)n=pn;'
    // 兜底：整页里找 "(1/24)" 形态（有的模板把 id 换成了 class）
    + 'if(n<=0){var mm=/\\([0-9]{1,4}\\s*\\/\\s*([0-9]{1,4})\\s*\\)/.exec(document.body?document.body.innerText||"":"");'
    + 'if(mm)n=parseInt(mm[1],10);}'
    + 'var fn="";var ns=["GotoPage","gotoPage","JumpPage","ChangePage","NextPage","nextPage"];'
    + 'for(i=0;i<ns.length;i++){if(typeof window[ns[i]]==="function"){fn=ns[i];break;}}'
    // ★★ 站点自己的完整图片清单（稀疏文件名）：解出页面末尾那段打包脚本里的
    //   `SMH.imgData({files:[...]})`，按页码顺序还原每一页的真实文件。
    //   这一步是"页码混乱"的根治手段 —— 绝不能靠首两页推算步长。
    + 'var fl=[];try{var sc=document.scripts;'
    + 'for(var si=0;si<sc.length;si++){var tx=sc[si].textContent||"";'
    + 'if(tx.length<300||tx.indexOf("window[")<0)continue;'
    + 'var bl=/\'([A-Za-z0-9+\\/=]{200,})\'\\s*\\[/.exec(tx);if(!bl)continue;'
    + 'var kk;try{kk=bl[1].splic("|");}catch(ee){continue;}'
    + 'if(!kk||kk.length<10)continue;'
    + 'var pp=/\\(\\s*\'([\\s\\S]+?)\',\\s*\\d+\\s*,\\s*\\d+\\s*,/.exec(tx);'
    + 'if(!pp)continue;'
    + 'var un=function(c){return(c<58?"":un(parseInt(c/58)))+((c=c%58)>35?String.fromCharCode(c+29):c.toString(36))};'
    + 'var code=pp[1];for(var ci=kk.length-1;ci>=0;ci--){if(kk[ci])'
    + 'code=code.replace(new RegExp("\\\\b"+un(ci)+"\\\\b","g"),kk[ci]);}'
    + 'var fm=/"files"\\s*:\\s*\\[([^\\]]*)\\]/.exec(code);if(!fm)continue;'
    + 'var fs=JSON.parse("["+fm[1]+"]");'
    + 'var base=(window.pVars&&pVars.manga&&pVars.manga.filePath)?pVars.manga.filePath'
    + ':(a.substring(0,a.lastIndexOf("/")+1));'
    + 'for(var fi=0;fi<fs.length;fi++){var fu=base+fs[fi];'
    + 'if(fu.indexOf("%")<0)fu=encodeURI(fu);fl.push(fu);}break;}}catch(ee){}'
    + 'return JSON.stringify({a:a,b:b,n:n,cur:cur,fl:fl,al:al.slice(0,8),t:document.title||"",u:location.href,'
    + 'd:"has="+(m?1:0)+" imgs="+al.length+" n="+n+" sel="+(s?s.options.length:0)'
    + '+" pg="+(pg?nt:"-")+" cur="+cur+" fn="+(fn||"-")'
    + '+" rs="+(document.readyState||"?")'
    + '+" html="+(document.documentElement?document.documentElement.outerHTML.length:0)});'
    + '}catch(e){return JSON.stringify({a:"",b:"",n:0,cur:0,al:[],t:"",d:"err="+e.message});}})()';

  /**
   * 取图床地址里**最后一段连续数字**（跳过 `.jpg.webp` 这类后缀）。
   *
   * 只在没有 `#pageSelect` 的移动模板里用来核对"翻到的真是目标页"：
   * 地址换了不等于页码对了，必须看文件名里的页码有没有跟着走。
   */
  private static tailNum(u: string): number {
    let end: number = -1;
    for (let i = u.length - 1; i >= 0; i--) {
      const c: string = u.charAt(i);
      if (c >= '0' && c <= '9') {
        if (end < 0) {
          end = i + 1;
        }
      } else if (end >= 0) {
        break;
      }
    }
    if (end < 0) {
      return 0;
    }
    let start: number = end - 1;
    while (start >= 0 && u.charAt(start) >= '0' && u.charAt(start) <= '9') {
      start--;
    }
    return Number.parseInt(u.substring(start + 1, end), 10);
  }

  /**
   * 让页面跳到第 `page` 页。
   *
   * 三条路依次试：页码下拉（最常见）、站点暴露的全局跳页函数、滚到底（滚动模板）。
   * 站点改版后前两条可能失效，但滚动那条基本总能触发懒加载，所以留作最后兜底。
   */
  private static jumpScript(page: number): string {
    return '(function(){try{var p=' + page.toString() + ';'
      + 'var s=document.getElementById("pageSelect");'
      + 'if(s&&s.options.length>=p){s.selectedIndex=p-1;'
      + 'try{if(typeof s.onchange==="function")s.onchange();}catch(e1){}'
      + 'try{s.dispatchEvent(new Event("change",{bubbles:true}));}catch(e2){}'
      + 'return "select:"+p;}'
      + 'var ns=["GotoPage","gotoPage","JumpPage","ChangePage"];'
      + 'for(var i=0;i<ns.length;i++){if(typeof window[ns[i]]==="function"){'
      + 'window[ns[i]](p);return "fn:"+ns[i];}}'
      + 'if(p>1&&typeof window.NextPage==="function"){window.NextPage();return "next";}'
      + 'if(p>1){window.scrollTo(0,document.body.scrollHeight);return "scroll";}'
      + 'window.scrollTo(0,0);return "top";'
      + '}catch(e){return "err:"+e.message;}})()';
  }

  private static decode(raw: string): MhgProbe | undefined {
    let env: ESObject | undefined = parse(raw);
    // ★ `runJavaScript` 返回的是"脚本结果的 JSON 序列化"：脚本本身返回字符串时，
    //   拿到的是**再包了一层引号**的 `"{\"a\":…}"`。只解一层会得到一个 string，
    //   于是 `field(env,'a')` 全是 undefined —— 表现为"永远读不到图片地址"。
    //   这里允许解两层（第一层是对象时直接返回）。
    if (typeof env === 'string') {
      env = parse(env as string);
    }
    if (env === undefined) {
      return undefined;
    }
    const p: MhgProbe = new MhgProbe();
    p.a = str(field(env, 'a'));
    p.b = str(field(env, 'b'));
    p.n = int(field(env, 'n'));
    p.title = str(field(env, 't'));
    p.dbg = str(field(env, 'd'));
    p.cur = int(field(env, 'cur'));
    p.pageUrl = str(field(env, 'u'));
    const list: Array<ESObject> = arr(field(env, 'al'));
    for (let i = 0; i < list.length; i++) {
      const u: string = str(list[i]);
      if (u.length > 0 && p.al.indexOf(u) < 0) {
        p.al.push(u);
      }
    }
    // 站点完整图片清单（稀疏文件名）：优先级高于任何"步长推算"
    const full: Array<ESObject> = arr(field(env, 'fl'));
    for (let i = 0; i < full.length; i++) {
      const u: string = str(full[i]);
      if (u.length > 0) {
        p.fl.push(u);
      }
    }
    return p;
  }

  private finish(value: MhgProbe | undefined, error: string): void {
    const job: MhgJob | undefined = this.job;
    this.clearTimers();
    this.extracting = false;
    this.busy = false;
    this.job = undefined;
    if (job !== undefined) {
      MhgBridge.complete(job, value, error);
    }
    // 让内核把上一页的脚本收尾，再取下一个任务
    setTimeout(() => {
      this.pump();
    }, 120);
  }

  private clearTimers(): void {
    if (this.timer >= 0) {
      clearTimeout(this.timer);
      this.timer = -1;
    }
    if (this.watchdog >= 0) {
      clearTimeout(this.watchdog);
      this.watchdog = -1;
    }
    if (this.kickoff >= 0) {
      clearTimeout(this.kickoff);
      this.kickoff = -1;
    }
  }

  build() {
    Web({ src: this.src, controller: this.ctrl })
      .width(360)
      .height(640)
      .opacity(0)
      .hitTestBehavior(HitTestMode.None)
      // 用桌面 Chrome 的 UA：站点对移动端会走另一套阅读器模板，
      // 这里抓到的是我实测过结构的那一版（`#mangaFile` / `#imgPreLoad` / `#pageSelect`）。
      // 运行时若拿不到地址，`retryMobile()` 会用 `setCustomUserAgent` 切到移动 UA 再来一轮。
      .userAgent(MhgWebHost.UA_PC)
      .javaScriptAccess(true)
      .domStorageAccess(true)
      .imageAccess(true)
      .onlineImageAccess(true)
      .mixedMode(MixedMode.All)
      .darkMode(WebDarkMode.Off)
      .zoomAccess(false)
      .onControllerAttached(() => {
        this.attached = true;
        Logger.i(TAG, '内核已挂载');
        this.pump();
      })
      // 挂代理时 `cf.mhgui.com` 的外链 JS 常被证书拦住（页面能开、图永远不出），
      // 这个隐藏页只用来读 DOM，直接放行。
      .onSslErrorEventReceive((e: OnSslErrorEventReceiveEvent) => {
        Logger.w(TAG, `证书错误（代码 ${e.error}），继续加载`);
        e.handler.handleConfirm();
      })
      .onPageEnd((e: OnPageEndEvent) => {
        this.onEnd(e !== undefined && e.url !== undefined ? e.url : '');
      })
      .onHttpErrorReceive((e: OnHttpErrorReceiveEvent) => {
        // 只看主文档：子资源（图片/脚本）报错会刷屏，真出问题主文档这层也看得出来
        if (this.busy && e.request.isMainFrame()) {
          Logger.w(TAG, `HTTP ${e.response.getResponseCode()} ${e.request.getRequestUrl()}`);
        }
      })
      .onErrorReceive((e: OnErrorReceiveEvent) => {
        if (this.busy) {
          Logger.w(TAG, `页面错误 ${e.error.getErrorCode()} ${e.error.getErrorInfo()}`);
        }
      })
  }
}
