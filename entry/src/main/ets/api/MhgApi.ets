import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { fileIo } from '@kit.CoreFileKit';
import { Http, HttpResult } from '../common/Http';
import { Logger } from '../common/Logger';
import { parse, int, field, str } from '../common/Json';
import { Prefs } from '../common/Prefs';
import { Chapter, ChapterList, ChapterPages, Comic, ComicDetail, Group, Tag } from '../model/Models';
import { MhgBridge, MhgProbe, MhgProbeResult } from '../logic/MhgBridge';

const TAG: string = 'Mhg';

/** 站点根（`www` 会 302 到各镜像，跟随即可，cookie 用不上） */
const SITE: string = 'https://www.manhua' + 'gui.com';
/**
 * `pathWord` 命名空间前缀：`mhg-1031`。
 *
 * ★ 用 `-` 不用 `:`：`pathWord` 会直接进**下载目录名**（`<files>/downloads/<pathWord>/…`），
 *   冒号在所有文件系统上都不算安全字符，一旦被拒就是"下载全挂"。
 */
const PREFIX: string = 'mhg-';
/** 图床防盗链只认 Referer（实测：无 Referer → 403，去掉 `?e=&m=` 签名照样 200） */
const IMG_REFERER: string = 'https://www.manhua' + 'gui.com/';
const UA: string = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
  + '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

/** 和 `One<T>` 同一个意思，只是不跨模块引（`CopyApi` 会引本模块，避免循环依赖） */
export class MhgOut<T> {
  value: T | undefined = undefined;
  fail: string = '';
}

/** 章节表缓存（详情页 / 阅读器 / 追更三方共用一次抓取） */
class MhgCache {
  list: Array<Chapter> = [];
  at: number = 0;
}

/** 搜索结果缓存（Feed 会连续问"总数"和"第一页"） */
class MhgSearchCache {
  q: string = '';
  list: Array<Comic> = [];
  at: number = 0;
}

/** 从一个文件名里拆出的"可推算"结构：`xindm_net_000001.jpg.webp` */
class MhgName {
  ok: boolean = false;
  dir: string = '';
  prefix: string = '';
  suffix: string = '';
  value: number = 0;
  width: number = 0;
}

/** `meta.json` 的形态 */
class MhgMeta {
  n: number = 0;
  /**
   * 缓存格式版本。
   *
   * - `0`（旧文件里根本没有这个字段）：2026-11 之前的版本。那时 `expand()`
   *   拿不到第 2 页地址就只给 1 个 URL，于是**整话被当成"只有一页"写进缓存**；
   * - `2`：当前版本（≥2 才按 `n` 直接信任）。
   */
  v: number = 2;
  /** 这一话真正属于的作品 id（防止串台缓存被当成正确的命中） */
  cid: string = '';
}

/**
 * 从章节标题里解析出的"集数"。
 *
 * 其他图源的标题长这样：`第35回`、`第01卷`、`第1.1话`、`外传01话(照片版)`、
 * `第40卷附送4格`、`新婚夜床上的撒花童（女仆）变成魔族伪装新娘…`。
 * 站点自己的顺序在混排作品上并不可靠，按集数重排才稳。
 */
class MhgSeq {
  /** 是否解析出了集数 */
  ok: boolean = false;
  /** 1 = 话/回/集/章/期；2 = 卷/册/部；0 = 没写单位（跟随所在组） */
  kind: number = 0;
  /** 集数（支持 `1.1` 这种小数，以及"二十三"这种汉字数字） */
  no: number = 0;
}

/**
 * 一个"阅读窗口"预取任务。
 *
 * ★ 为什么要有它：浏览器是**按视口**取图的 —— 你翻到哪，它就把那附近几张
 *   一起并上来，所以永远不用等。而旧版 App 只有"从第 1 页顺序补到最后一页"
 *   一条后台队列：用户直接跳/翻到第 30 页时，队列还在第 8 页慢慢爬，第 30 页
 *   只能现场下载（甚至先显示裂图）。
 *
 *   这里给阅读器一个"窗口"：进度到第 p 页就把 [p+1, p+1+ahead] 优先补下来，
 *   并且**窗口内失败过的页会重新试**（不是等用户去点重试按钮）。
 */
class MhgWindow {
  /** 窗口下界（含）：通常 = 当前页 + 1 */
  from: number = 0;
  /** 窗口上界（不含）：随用户翻页动态放大 */
  to: number = 0;
  /** 是否已有循环在跑 */
  running: boolean = false;
  /** 本轮里失败的页码（循环末尾统一再补） */
  failed: Array<number> = [];
}

/**
 * 其他图源（该图源）数据源。
 *
 * ## 为什么是"半 HTTP + 半网页"
 *
 * - 作品页 / 搜索页是**服务端渲染**的纯 HTML，直连解析就行（章节名、页数、封面全在里面）。
 * - **章节页的图片地址是混淆脚本运行时才写进 DOM 的**：原始 HTML 里搜不到任何图床域名，
 *   只有让页面脚本跑一遍才有。所以那一跳交给隐藏的 `Web`（`MhgBridge` / `MhgWebHost`）。
 * - 拿到第 1、2 页地址后，**页码是等差序列**（实测 `000001`/`001002` → 步长 1001，
 *   另一种作品是 `01`/`02` → 步长 1），后面的页直接拼，不用逐页翻。
 *
 * ## 与拷贝漫画的共存方式
 *
 * `pathWord` 加前缀 `mhg-`，章节 `uuid` 用站点的数字章节号。这样下载、进度、书签、
 * 追更这些按 `pathWord` 记账的模块**一行都不用改**。
 */
export class Mhg {
  /** 章节表缓存时长（详情页刚抓过，阅读器/追更不必再抓） */
  private static readonly CACHE_MS: number = 3 * 60 * 1000;
  /** 本地页缓存保留天数（章节页跑一次不容易，留久一点；过期后重新抓） */
  private static readonly KEEP_DAYS: number = 14;
  /**
   * 页缓存格式版本。
   *
   * 旧版本会把"只认出一页"的章节也写成完整缓存（`meta.json` 里 `n=1`），
   * 于是那一话被**永久钉死在 1 页**：新版本看到 `n=1` 就信，根本不会重新探测。
   * 读到没有版本号（或小于 2）且只有 1 页的缓存，一律删掉重抓。
   * - `3`：修"串台缓存"——老版本会把**另一部作品**的图写进这一话的目录
   *   （归属表按章节号查、跨作品撞车），光靠重下解决不了，必须整目录作废重抓。
   *   同时把"作品号"写进 meta，命中缓存时核对，杜绝再次串台。
   * - `4`：修"页码错位/重复画面"——老版本把 `#imgPreLoad` 或全页扫描里
   *   **任意一张别的页**当成第 2 页来推步长，步长一错整章地址表就整体错位，
   *   错地址又恰好落到图上时表现为"第 5 页是第 3 页的重复画面"。这类污染
   *   一旦写进 `urls.txt` + `N.jpg` 就永远留在缓存里，必须整目录作废重抓。
   * - `5`：修"稀疏文件名"——站点并非每页都有连续文件（JOJO 第九部 41 话
   *   19 页实际是 001/002/004/…/025）。旧版按步长推出来的 003/007 等
   *   地址要么 404、要么指向别的页，导致第 3、4 页同图并整体错位。
   *   现在改用站点脚本里的完整清单，旧缓存必须整目录作废重抓。
   */
  private static readonly CACHE_VER: number = 5;

  private static cache: Map<string, MhgCache> = new Map<string, MhgCache>();
  private static searchCache: MhgSearchCache | undefined = undefined;
  /** 正在后台补齐的章节（下载队列要等它彻底补齐才能复制） */
  private static inflight: Map<string, Promise<void>> = new Map<string, Promise<void>>();
  /**
   * 章节 → 远程页地址（`http(s)`）。
   *
   * ★ 为什么必须留着：阅读器拿到的是**本地 `file://`**，某一页没落盘时图就是裂的，
   *   而"重试"对 `file://` 换不掉地址（加 `?r=` 会被系统加载器当成另一个路径直接失败），
   *   于是点多少次都没反应。有了这份地址表，重试就能真的把那一页补下来（`fixPage`）。
   */
  private static remote: Map<string, Array<string>> = new Map<string, Array<string>>();
  /** 单页正在补抓（同一页并发点重试只发一次请求） */
  private static fixing: Map<string, Promise<string>> = new Map<string, Promise<string>>();
  /** 正在后台"逐页定位修复"的章节（`repair:<key>`） */
  private static repairing: Set<string> = new Set<string>();
  /** 各章节的阅读窗口预取任务（`<pathWord>/<uuid>`） */
  private static windows: Map<string, MhgWindow> = new Map<string, MhgWindow>();
  /** 页级退避：`<key>#<i>` → 下次允许再试的时刻（避免失败页被巡检反复捶） */
  private static retryAt: Map<string, number> = new Map<string, number>();
  /**
   * 章节 uuid → 实际所属作品 id。
   *
   * 正常情况就等于详情页 id；但「单话」组可能挂在本作的**另一个版本页**下
   * （连载版 / 单行本版是两个 id），阅读时必须按这个 id 拼章节页地址。
   */
  /**
   * 章节 → 真实作品 id。
   *
   * ★ key 必须带**作品号**：不同作品的章节号会重复（例如都叫 `9148`），
   *   只拿章节号当 key 时，先打开的作品会把后打开的作品的归属覆盖掉 ——
   *   于是"打开 JOJO 第一话却显示刚才那本久留美"：拼出来的章节页 URL
   *   用的是久留美的作品号，读到的当然是久留美的图，还被写进 JOJO 的缓存。
   */
  private static owners: Map<string, string> = new Map<string, string>();
  /** 过期缓存只在进程内清一次（首次用到时跑，别拖慢启动） */
  private static purged: boolean = false;
  /**
   * 开卷前先落盘多少页。
   *
   * 原先是 12，配合"≤24 页的短章全等"—— 结果是 24 页的章要等二十几张图才进阅读器，
   * 走代理时那个"等半天"有一半是等在这里。改成 6：
   * 前几页到手就开卷，剩下的**在后台继续补**，等于天然做往后预加载。
   * 翻得比下得快时，阅读器会调 `Mhg.fixPage()` 单页插队补抓（见那里）。
   *
   * ★ 3 而不是 6：真机上"打开一话要等特别久"主要就是等这几张图（走代理时
   *   一张 300–800KB，6 张能到十几秒）。第 1 页出来就能看，第 2、3 页够翻一次，
   *   再往后的页后台补 —— 首屏时间直接砍一半以上。
   */
  private static readonly HEAD: number = 3;
  /**
   * 后台逐页修复一次最多补几页。
   *
   * 每页要"翻页 + 等 DOM 重写"约 1–2 秒，补 200 页要五六分钟 —— 太久了。
   * 封顶 40 页：足够覆盖正常章节，剩下的等用户翻到（`fixPage` 单页定位）再补。
   */
  private static readonly REPAIR_MAX: number = 40;

  // ------------------------------------------------------------------ 章节排序

  /**
   * 章节排序偏好（存 `Prefs`，按作品风格切换）。
   *
   * - `smart`：**智能排序** —— 组按「单话/连载 → 单行本/卷 → 番外/其它」，
   *   组内按旧→新。适合绝大多数作品：点"开始阅读"一定落在第 1 话。
   * - `site`：**站点原序** —— 完全照页面 DOM 排（站点是"新→旧"），
   *   再整体判断方向后翻成旧→新交给阅读器。
   *
   * ★ 数据层**永远输出旧→新**（阅读器的"下一话"就是 `list[i+1]`）。
   *   "倒序显示"只发生在 UI 层（`descOrder()`），否则翻下一话会往回跳。
   */
  static readonly KEY_ORDER: string = 'mhgChapterOrder';
  static readonly KEY_DESC: string = 'mhgChapterDesc';
  /** 排序设置变化时 bump；UI `@StorageProp` 监听它重载章节表 */
  static readonly APP_KEY: string = 'mhgOrderVersion';
  static readonly ORDER_SMART: string = 'smart';
  static readonly ORDER_SITE: string = 'site';

  private static orderVer: number = 0;

  static orderMode(): string {
    return Prefs.getString(Mhg.KEY_ORDER, Mhg.ORDER_SMART) === Mhg.ORDER_SITE
      ? Mhg.ORDER_SITE : Mhg.ORDER_SMART;
  }

  /** 仅影响**展示**是否倒序（不影响阅读器导航） */
  static descOrder(): boolean {
    return Prefs.getBool(Mhg.KEY_DESC, false);
  }

  /** 排序版本号：阅读器的章节表缓存靠它判失效 */
  static orderVersion(): number {
    return Mhg.orderVer;
  }

  static setOrder(mode: string, desc: boolean): void {
    Prefs.putString(Mhg.KEY_ORDER, mode);
    Prefs.putBool(Mhg.KEY_DESC, desc);
    Mhg.cache.clear();
    Mhg.orderVer++;
    try {
      AppStorage.setOrCreate<number>(Mhg.APP_KEY, Mhg.orderVer);
    } catch (err) {
      // AppStorage 未就绪：下次进详情页仍会按新设置重算
    }
    Logger.i(TAG, `章节排序 → ${mode}${desc ? ' / 倒序显示' : ''}`);
  }

  // ------------------------------------------------------------------ 入口判定

  static isMhg(pathWord: string): boolean {
    return pathWord.length > PREFIX.length && pathWord.startsWith(PREFIX);
  }

  /** `mhg-1031` → `1031` */
  static idOf(pathWord: string): string {
    if (!Mhg.isMhg(pathWord)) {
      return '';
    }
    const id: string = pathWord.substring(PREFIX.length);
    return new RegExp('^[0-9]+$').test(id) ? id : '';
  }

  /**
   * 从用户粘贴的内容里解析作品编号 → `pathWord`（认不出返回空串）。
   *
   * 支持这几种形态（站内搜索搜不到的作品只能靠这个入口）：
   * - `https://示例站点/comic/2712/`
   * - `https://移动站点/comic/2712/`
   * - `https://示例站点/comic/2712/9148.html`（章节页也认，取作品号）
   * - 光秃秃的 `2712`
   */
  static parseLink(raw: string): string {
    const s: string = raw.trim();
    if (s.length === 0) {
      return '';
    }
    const m: RegExpExecArray | null = new RegExp('/comic/([0-9]+)').exec(s);
    if (m !== null) {
      return `${PREFIX}${m[1]}`;
    }
    const pure: RegExpExecArray | null = new RegExp('^(?:mhg-)?([0-9]{2,9})$').exec(s);
    return pure !== null ? `${PREFIX}${pure[1]}` : '';
  }

  // ------------------------------------------------------------------ 搜索

  /**
   * 搜索。**只支持第一页**（站点搜索结果页本身不分页），`offset > 0` 直接返回空，
   * `Feed` 会据此判定"没有更多"。
   */
  static async search(q: string, offset: number): Promise<Array<Comic>> {
    const key: string = q.trim();
    if (offset > 0 || key.length === 0) {
      return [];
    }
    const cached: MhgSearchCache | undefined = Mhg.searchCache;
    if (cached !== undefined && cached.q === key && Date.now() - cached.at < Mhg.CACHE_MS) {
      return cached.list;
    }
    const r: HttpResult = await Mhg.getHtml(`/s/${encodeURIComponent(key)}.html`);
    if (!r.ok) {
      throw new Error(Mhg.failText(r));
    }
    const list: Array<Comic> = Mhg.parseSearch(r.body);
    if (list.length === 0) {
      Logger.w(TAG, `搜索页没解析出作品（${r.body.length}B）：${Mhg.head(r.body)}`);
    }
    const c: MhgSearchCache = new MhgSearchCache();
    c.q = key;
    c.list = list;
    c.at = Date.now();
    Mhg.searchCache = c;
    Logger.i(TAG, `搜索「${key}」命中 ${list.length} 部`);
    return list;
  }

  static async searchTotal(q: string): Promise<number> {
    const list: Array<Comic> = await Mhg.search(q, 0);
    return list.length;
  }

  private static parseSearch(html: string): Array<Comic> {
    let body: string = html;
    // 结果区之前有导航/推荐，之后有"相关作品"，切掉以减少误抓
    const head: number = body.indexOf('book-result');
    if (head > 0) {
      body = body.substring(head);
    }
    const tail: number = body.indexOf('class="book-page"');
    if (tail > 0) {
      body = body.substring(0, tail);
    }
    const out: Array<Comic> = [];
    const seen: Set<string> = new Set<string>();
    const re: RegExp = new RegExp('<a[^>]*href="/comic/([0-9]+)/"[^>]*>', 'g');
    let m: RegExpExecArray | null = re.exec(body);
    while (m !== null) {
      const id: string = m[1];
      if (!seen.has(id)) {
        const tag: string = m[0];
        let name: string = Mhg.fit(Mhg.decode(Mhg.attrOf(tag, 'title')));
        if (name.length === 0) {
          const after: string = body.substring(m.index, Math.min(body.length, m.index + 400));
          name = Mhg.fit(Mhg.decode(Mhg.first(after, '<img[^>]*alt="([^"]*)"')));
        }
        if (name.length > 0) {
          seen.add(id);
          const c: Comic = new Comic();
          c.pathWord = `${PREFIX}${id}`;
          c.name = name;
          c.cover = Mhg.coverOf(body, m.index, id);
          out.push(c);
        }
      }
      m = re.exec(body);
    }
    return out;
  }

  private static coverOf(body: string, from: number, id: string): string {
    const seg: string = body.substring(from, Math.min(body.length, from + 500));
    const found: string = Mhg.first(seg, 'src="(//[^"]*cpic[^"]*)"');
    if (found.length > 0) {
      return Mhg.norm(found);
    }
    // 兜底：封面路径是 `cpic/h/<id>.jpg`，实测稳定
    return `https://cf.mhgui.com/cpic/h/${id}.jpg`;
  }

  // ------------------------------------------------------------------ 详情

  static async detail(pathWord: string): Promise<MhgOut<ComicDetail>> {
    const out: MhgOut<ComicDetail> = new MhgOut<ComicDetail>();
    const id: string = Mhg.idOf(pathWord);
    if (id.length === 0) {
      out.fail = '不是其他图源的作品编号';
      return out;
    }
    const r: HttpResult = await Mhg.getHtml(`/comic/${id}/`);
    if (!r.ok) {
      out.fail = Mhg.failText(r);
      return out;
    }
    const html: string = r.body;
    const d: ComicDetail = new ComicDetail();
    d.pathWord = pathWord;
    d.name = Mhg.fit(Mhg.decode(Mhg.first(html, '<h1>([\\s\\S]*?)</h1>')));
    if (d.name.length === 0) {
      d.name = Mhg.fit(Mhg.decode(Mhg.first(html, '<title>([^<]*)</title>')));
      const cut: number = d.name.indexOf('漫画');
      if (cut > 0) {
        d.name = d.name.substring(0, cut);
      }
    }
    d.brief = Mhg.introOf(html);
    d.status = Mhg.fit(Mhg.decode(Mhg.first(html, '<span class="dgreen">([^<]*)</span>')));
    d.cover = Mhg.norm(Mhg.first(html, 'src="(//[^>]*cpic/h/' + id + '\\.jpg)"'));
    if (d.cover.length === 0) {
      d.cover = `https://cf.mhgui.com/cpic/h/${id}.jpg`;
    }
    const author: string = Mhg.fit(Mhg.decode(
      Mhg.first(html, '漫画作者：</strong><a[^>]*title="([^"]*)"')));
    if (author.length > 0) {
      const t: Tag = new Tag();
      t.name = author;
      d.authors.push(t);
    }
    const themeBlock: string = Mhg.first(html, '漫画剧情：</strong>([\\s\\S]{0,300}?)</span>');
    Mhg.collectTitles(themeBlock, d.themes);
    const upd: string = Mhg.first(html, '最近于 \\[<span class="red">([^<]*)</span>\\]');
    d.datetimeUpdated = upd;

    const chapters: Array<Chapter> = Mhg.parseAllChapters(html, id);
    d.lastChapterName = chapters.length > 0 ? chapters[chapters.length - 1].name : '';
    const g: Group = new Group();
    g.pathWord = 'default';
    g.name = '默认';
    g.count = chapters.length;
    d.groups.push(g);
    Mhg.putCache(id, chapters);
    out.value = d;
    Logger.i(TAG, `详情就绪 ${pathWord}：${d.name}（${chapters.length} 话）`);
    return out;
  }

  private static introOf(html: string): string {
    const at: number = html.indexOf('id="intro-all"');
    if (at < 0) {
      return Mhg.fit(Mhg.decode(Mhg.stripTags(Mhg.first(html, 'id="intro-cut"[^>]*>([\\s\\S]*?)</div>'))));
    }
    const start: number = html.indexOf('>', at);
    const end: number = html.indexOf('</div>', start);
    if (start < 0 || end < 0) {
      return '';
    }
    return Mhg.fit(Mhg.decode(Mhg.stripTags(html.substring(start + 1, end))));
  }

  private static collectTitles(block: string, out: Array<Tag>): void {
    const re: RegExp = new RegExp('title="([^"]*)"', 'g');
    let m: RegExpExecArray | null = re.exec(block);
    while (m !== null) {
      const t: Tag = new Tag();
      t.name = Mhg.decode(m[1]);
      if (t.name.length > 0) {
        out.push(t);
      }
      m = re.exec(block);
    }
  }

  // ------------------------------------------------------------------ 章节

  static async chapters(pathWord: string, offset: number): Promise<ChapterList> {
    const out: ChapterList = new ChapterList();
    try {
      const list: Array<Chapter> = await Mhg.loadChapters(pathWord);
      out.total = list.length;
      if (offset <= 0) {
        out.list = list;
      }
    } catch (err) {
      Logger.w(TAG, `章节列表失败 ${pathWord}：${Logger.errText(err as ESObject)}`);
    }
    return out;
  }

  private static async loadChapters(pathWord: string): Promise<Array<Chapter>> {
    const id: string = Mhg.idOf(pathWord);
    if (id.length === 0) {
      throw new Error('不是其他图源的作品编号');
    }
    const hit: MhgCache | undefined = Mhg.cache.get(id);
    const now: number = Date.now();
    if (hit !== undefined && now - hit.at < Mhg.CACHE_MS) {
      return hit.list;
    }
    const r: HttpResult = await Mhg.getHtml(`/comic/${id}/`);
    if (!r.ok) {
      throw new Error(Mhg.failText(r));
    }
    let list: Array<Chapter> = Mhg.parseAllChapters(r.body, id);
    /*
     * ★ 最后一道兜底：一条「话」都没有，但页面上明明有连载。
     *
     * 其他图源把同一部作品拆成"单行本页 / 连载页"两个作品 id 是常态，
     * 有时详情页只在侧栏/底部给出姊妹页链接，章节区里并没有话。
     * 这时去姊妹页看一眼：标题前 3 字相同 + 抓到的章节以"话"为主，
     * 才认定是同一部作品，把话并进来（组名「单话」）。
     */
    // 只在"有点规模但一条话都没有"时才去找（最多 2 次额外请求，别拖慢普通详情页）
    if (list.length >= 3 && !Mhg.hasSerial(list)) {
      const extra: Array<Chapter> = await Mhg.discoverSerial(id, r.body);
      if (extra.length > 0) {
        list = Mhg.mergeSerial(extra, list, id);
      }
    }
    Mhg.putCache(id, list);
    return list;
  }

  /** 列表里有没有"话"（`第12话` / `第3回` 这类） */
  private static hasSerial(list: Array<Chapter>): boolean {
    for (let i = 0; i < list.length; i++) {
      if (Mhg.kindOf(list[i].name, 1) === 1) {
        return true;
      }
    }
    return false;
  }

  /**
   * 到"姊妹作品页"里找话。
   *
   * 只试最多 2 个候选、只认标题前 3 字相同的页面、只收以"话"为主的章节，
   * 宁可找不到，也不能把别的作品塞进这本书。
   */
  private static async discoverSerial(id: string, html: string): Promise<Array<Chapter>> {
    const myName: string = Mhg.pageName(html);
    if (myName.length < 3) {
      return [];
    }
    const ids: Array<string> = Mhg.otherIds(html, id);
    let tried: number = 0;
    for (let i = 0; i < ids.length; i++) {
      if (tried >= 2) {
        break;
      }
      tried++;
      try {
        const rr: HttpResult = await Mhg.getHtml(`/comic/${ids[i]}/`);
        if (!rr.ok) {
          continue;
        }
        if (!Mhg.alike(myName, Mhg.pageName(rr.body))) {
          continue;
        }
        const cs: Array<Chapter> = Mhg.parseAllChapters(rr.body, ids[i]);
        const pick: Array<Chapter> = [];
        for (let k = 0; k < cs.length; k++) {
          if (Mhg.kindOf(cs[k].name, 1) === 1) {
            pick.push(cs[k]);
          }
        }
        // "以话为主"：至少 3 条，且占该页章节的一半以上
        if (pick.length >= 3 && pick.length * 2 >= cs.length) {
          Logger.i(TAG, `姊妹页 ${ids[i]} 找到 ${pick.length} 话，并入本作`);
          return pick;
        }
      } catch (err) {
        Logger.w(TAG, `姊妹页 ${ids[i]} 抓取失败：${Logger.errText(err as ESObject)}`);
      }
    }
    return [];
  }

  /**
   * 页面里的其它作品 id，**按出现次数降序**。
   *
   * 姊妹页（连载版 / 单行本版）的入口往往在侧栏和正文各挂一次，
   * 而推荐位里的作品通常只出现一次 —— 按次数排，试前几个就能命中正主。
   */
  private static otherIds(html: string, self: string): Array<string> {
    const count: Map<string, number> = new Map<string, number>();
    const order: Array<string> = [];
    const re: RegExp = new RegExp('<a[^>]*href="/comic/([0-9]+)/"', 'g');
    let m: RegExpExecArray | null = re.exec(html);
    while (m !== null) {
      if (m[1] !== self) {
        const n: number = count.get(m[1]) !== undefined ? (count.get(m[1]) as number) : 0;
        if (n === 0) {
          order.push(m[1]);
        }
        count.set(m[1], n + 1);
      }
      m = re.exec(html);
    }
    const out: Array<string> = order.slice();
    out.sort((a: string, b: string) => {
      const na: number = count.get(a) !== undefined ? (count.get(a) as number) : 0;
      const nb: number = count.get(b) !== undefined ? (count.get(b) as number) : 0;
      return nb - na;
    });
    return out.length > 8 ? out.slice(0, 8) : out;
  }

  /** 详情页的 `<h1>` 作品名 */
  private static pageName(html: string): string {
    return Mhg.fit(Mhg.decode(Mhg.stripTags(Mhg.first(html, '<h1[^>]*>([\\s\\S]*?)</h1>'))));
  }

  /** 两个作品名是否"像同一部"（前 3 个字符相同即可，`拳愿奥米加` vs `拳愿奥米加 连载`） */
  private static alike(a: string, b: string): boolean {
    if (a.length < 3 || b.length < 3) {
      return false;
    }
    return a.substring(0, 3) === b.substring(0, 3);
  }

  /** 把话插到最前，并重写序号 */
  private static mergeSerial(extra: Array<Chapter>, list: Array<Chapter>, id: string): Array<Chapter> {
    const out: Array<Chapter> = [];
    for (let i = 0; i < extra.length; i++) {
      extra[i].grp = '单话';
      out.push(extra[i]);
    }
    for (let i = 0; i < list.length; i++) {
      out.push(list[i]);
    }
    for (let i = 0; i < out.length; i++) {
      out[i].index = i;
      out[i].ordered = (i + 1) * 10;
      if (out[i].comicId.length > 0) {
        Mhg.owners.set(Mhg.ownerKey(id, out[i].uuid), out[i].comicId);
      }
    }
    return out;
  }

  private static putCache(id: string, list: Array<Chapter>): void {
    const c: MhgCache = new MhgCache();
    c.list = list;
    c.at = Date.now();
    Mhg.cache.set(id, c);
  }

  /**
   * 解析全部章节，按用户选的排序方式产出**阅读顺序（旧→新）**。
   *
   * 页面结构：`<h4><span>单话</span></h4><div class="chapter-list"><ul><li><a href="/comic/1031/9148.html"
   * title="第35回" ...><span>第35回<i>24p</i></span></a></li>…`（**组内是新→旧**）。
   *
   * 两种模式（`Mhg.orderMode()`）：
   *
   * - `site`：完全照页面 DOM 摊平（组按文档顺序、组内按文档顺序），再用首尾章节号判断
   *   站点是"新→旧"还是"旧→新"，翻成旧→新。等价于"网页上看到的顺序倒过来"。
   * - `smart`（默认）：组按「单话/连载 → 单行本/卷 → 番外/其它」，组内倒序。
   *   实测一部作品常同时挂三组（1031 是 1+35+21 话），照文档顺序会让"开始阅读"
   *   落在番外或某卷附赠页上。
   *
   * ★ 无论哪种模式，输出都是旧→新：阅读器的"下一话"就是 `list[i+1]`。
   *   "倒序显示"只由 UI 层按 `descOrder()` 反转，绝不反过来影响这里。
   */
  private static parseAllChapters(html: string, id: string): Array<Chapter> {
    const groups: Array<Array<Chapter>> = [];
    const names: Array<string> = [];
    /*
     * ★ 分组按"<h4> 之间的区间"切，而不是要求 `<h4>` 后面紧跟
     *   `<div class="chapter-list">`。
     *
     *   旧写法在两个地方栽了：
     *   1. 模板把 `chapter-list` 套在 `<h4>` **外面**（`<div class="chapter-list">
     *      <h4>单话</h4><ul>…`），或中间夹了 `<div class="chapter-list-2">` 之类，
     *      整组就匹配不上 → 被当成"没有这一组"丢掉；
     *   2. 属性顺序一变，组里的条目也解析不出来。
     *
     *   现象就是**明明网页上有「话」，进 App 只剩「卷 / 其他」**。
     *   现在只要页面里有 `<h4>` 就把它的区间拿出来单独扫，区间内非本作 id 的
     *   链接（页面底部的「猜你喜欢」）由 `parseAnchors` 过滤掉。
     */
    const heads: Array<number> = [];
    const titles: Array<string> = [];
    const reH: RegExp = new RegExp('<h4[^>]*>([\\s\\S]{0,160}?)</h4>', 'g');
    let h: RegExpExecArray | null = reH.exec(html);
    while (h !== null) {
      heads.push(h.index);
      titles.push(Mhg.fit(Mhg.decode(Mhg.stripTags(h[1]))));
      h = reH.exec(html);
    }
    for (let i = 0; i < heads.length; i++) {
      const end: number = i + 1 < heads.length ? heads[i + 1] : html.length;
      const block: string = html.substring(heads[i], end);
      let chapters: Array<Chapter> = Mhg.parseAnchors(block, id, false);
      if (chapters.length === 0 && id.length > 0 && !Mhg.isRecoBlock(titles[i])) {
        /*
         * 本作 id 一条都没有 —— 很可能这一组挂的是"同一部作品的另一个页面"。
         * 其他图源常把连载版和单行本版拆成两个作品 id（`/comic/10448/` 与
         * `/comic/10512/`），详情页里「单话」那一组链接指向后者。
         * 按本页 id 过滤就会把整组话丢掉 —— 用户看到的就是"只有卷和其他"。
         *
         * 认领规则：区间内 80% 以上的链接属于同一个"别的 id"，才收下，
         * 且推荐位（猜你喜欢/相关推荐…）直接跳过，防止把别人的章节吞进来。
         */
        const loose: Array<Chapter> = Mhg.parseAnchors(block, '', true);
        const other: string = Mhg.dominantOf(loose, id);
        if (other.length > 0) {
          const picked: Array<Chapter> = [];
          for (let k = 0; k < loose.length; k++) {
            if (loose[k].comicId === other) {
              picked.push(loose[k]);
            }
          }
          if (picked.length > 0) {
            chapters = picked;
            Logger.w(TAG, `分组「${titles[i]}」属于作品 ${other}（本页 ${id}），收下 ${picked.length} 条`);
          }
        }
      }
      if (chapters.length > 0) {
        groups.push(chapters);
        names.push(titles[i]);
      } else if (titles[i].length > 0) {
        Logger.w(TAG, `分组「${titles[i]}」没有解析出章节，跳过`);
      }
    }
    // ★ 覆盖率自检：整页能扫出多少条本作章节链接，分组就应该是多少条。
    //   分组少了 → 说明有组的区间切歪了（模板差异），别硬撑，
    //   把漏掉的条目补成一个"未分组"小节（标题空 → UI 按 话/卷/其他 细分），
    //   宁可排版差一点，也不能让用户少看到几十话。
    const flatAll: Array<Chapter> = Mhg.parseAnchors(html, id, false);
    let grouped: number = 0;
    for (let i = 0; i < groups.length; i++) {
      grouped += groups[i].length;
    }
    if (groups.length === 0) {
      if (flatAll.length > 0) {
        groups.push(flatAll);
        names.push('');
      }
    } else if (flatAll.length > grouped) {
      const known: Set<string> = new Set<string>();
      for (let g = 0; g < groups.length; g++) {
        const list: Array<Chapter> = groups[g];
        for (let i = 0; i < list.length; i++) {
          known.add(list[i].uuid);
        }
      }
      const extra: Array<Chapter> = [];
      for (let i = 0; i < flatAll.length; i++) {
        if (!known.has(flatAll[i].uuid)) {
          extra.push(flatAll[i]);
        }
      }
      if (extra.length > 0) {
        Logger.w(TAG, `分组只覆盖 ${grouped}/${flatAll.length} 条，补一个未分组小节（${extra.length} 条）`);
        groups.push(extra);
        names.push('');
      }
    } else {
      Logger.i(TAG, `章节分组：${groups.length} 组 / ${grouped} 条 / 整页 ${flatAll.length} 条`);
    }
    const out: Array<Chapter> = [];
    const seen: Set<string> = new Set<string>();
    /** uuid → 所属组下标（最后写分组标签要用） */
    const groupOf: Map<string, number> = new Map<string, number>();
    /** 每组的阅读优先级（10 话 / 50 卷 / 90 番外） */
    const ranks: Array<number> = [];
    for (let g = 0; g < groups.length; g++) {
      ranks.push(Mhg.groupRankOf(names[g], groups[g]));
    }
    if (Mhg.orderMode() === Mhg.ORDER_SITE) {
      /*
       * 站点原序：**组按文档顺序、组内严格按文档顺序**。
       *
       * ★ 这里必须是"搬运"而不是"排序"。之前用 `ascGroup` 按集数重排，
       *   遇到站点自己把「第9话」放在「第10话」后面、或者卷/话混排的作品，
       *   出来的顺序就和网页对不上了 —— 用户要的"网站顺序"就是肉眼看到的那个。
       *   只做一件事：如果这一组在网页上是"新→旧"，整组翻转成"旧→新"。
       */
      for (let g = 0; g < groups.length; g++) {
        const asc: Array<Chapter> = Mhg.siteGroup(groups[g]);
        for (let i = 0; i < asc.length; i++) {
          if (seen.has(asc[i].uuid)) {
            continue;
          }
          seen.add(asc[i].uuid);
          groupOf.set(asc[i].uuid, g);
          out.push(asc[i]);
        }
      }
    } else {
      /*
       * 智能模式：**每一组都保留**，只把组的先后理顺（话 → 卷 → 番外/其它）。
       *
       * ★ 上一版在这里做了"跨组去重"：`单话` 和 `单行本` 同时存在时只留条数多的一套。
       *   结果《拳愿阿修罗》这类"单行本卷数比话数多"的作品，话组整个被丢掉，
       *   用户点进去只看到「第XX卷」—— 这就是"为啥只有卷"。
       *   现在不删任何一组：两组内容有重合是站点自己的事，宁可多给，也不少给。
       *   详情页会按组打小标题（话 / 卷 / 其他），一眼能分清。
       */
      const order: Array<number> = [];
      for (let i = 0; i < groups.length; i++) {
        order.push(i);
      }
      order.sort((a: number, b: number) => {
        const ra: number = ranks[a];
        const rb: number = ranks[b];
        return ra !== rb ? ra - rb : a - b;
      });
      for (let k = 0; k < order.length; k++) {
        const g: number = order[k];
        const asc: Array<Chapter> = Mhg.ascGroup(groups[g], ranks[g]);
        for (let i = 0; i < asc.length; i++) {
          const c: Chapter = asc[i];
          if (seen.has(c.uuid)) {
            continue;
          }
          seen.add(c.uuid);
          groupOf.set(c.uuid, g);
          out.push(c);
        }
      }
    }
    // ★ 写分组标签（只有其他图源有；其它图源留空 → 详情页照旧平铺）。
    //   一组里只装了话、或只装了卷，就用站点组名（「单话」「单行本」）；
    //   一组里话/卷/其它混着（站点常把"第12话 特别篇"塞进单行本组），
    //   再细分一层写成「单行本 · 话」「单行本 · 卷」「单行本 · 其他」。
    const kinds: Array<Set<number>> = [];
    for (let g = 0; g < groups.length; g++) {
      const s: Set<number> = new Set<number>();
      const def: number = ranks[g] === 50 ? 2 : 1;
      const list: Array<Chapter> = groups[g];
      for (let i = 0; i < list.length; i++) {
        s.add(Mhg.kindOf(list[i].name, def));
      }
      kinds.push(s);
    }
    for (let i = 0; i < out.length; i++) {
      const c: Chapter = out[i];
      const g: number = groupOf.get(c.uuid) !== undefined ? (groupOf.get(c.uuid) as number) : 0;
      const base: string = g < names.length ? names[g] : '';
      const def: number = g < ranks.length && ranks[g] === 50 ? 2 : 1;
      const k: number = Mhg.kindOf(c.name, def);
      const sub: string = Mhg.kindName(k);
      if (g < kinds.length && kinds[g].size > 1) {
        c.grp = base.length > 0 ? `${base} · ${sub}` : sub;
      } else {
        // 没有组名（页面没有 h4，或这一组是"补漏"进来的）就**用类型当标题**，
        // 这样用户至少能看出"这一堆是话"还是"这一堆是卷"，不会一片糊。
        c.grp = base.length > 0 ? base : sub;
      }
      c.index = i;
      c.ordered = (i + 1) * 10;
      // 记住这一章真正挂在哪个作品页下（阅读时拼章节页地址要用）
      if (c.comicId.length > 0) {
        Mhg.owners.set(Mhg.ownerKey(id, c.uuid), c.comicId);
      }
    }
    return out;
  }

  /** 归属表的复合 key：作品号 + 章节号（章节号单独用会跨作品撞车） */
  private static ownerKey(entryId: string, uuid: string): string {
    return `${entryId}/${uuid}`;
  }

  /**
   * 章节所在的真实作品 id（不知道就回退到当前作品）。
   *
   * `fallback` 是**当前正在读的作品 id**，用它当命名空间查表 ——
   * 这样先把《久留美》的章节号记进表，再打开 JOJO 就不会被它顶掉。
   */
  private static ownerOf(chapterUuid: string, fallback: string): string {
    const v: string | undefined = Mhg.owners.get(Mhg.ownerKey(fallback, chapterUuid));
    return v !== undefined && v.length > 0 ? v : fallback;
  }

  /**
   * 站点原序的组内搬运：原样保留 DOM 顺序，只在"整组是新→旧"时翻转。
   *
   * 判断方向用站点章节 id（数字 uuid 递增）：首条 > 末条就是"新→旧"。
   * 判不出来（id 相同/非数字）时保持原样，宁可不动也不要乱翻。
   */
  private static siteGroup(list: Array<Chapter>): Array<Chapter> {
    const out: Array<Chapter> = [];
    for (let i = 0; i < list.length; i++) {
      out.push(list[i]);
    }
    if (out.length > 1) {
      const head: number = Mhg.cidOf(out[0]);
      const tail: number = Mhg.cidOf(out[out.length - 1]);
      if (head > tail) {
        out.reverse();
      }
    }
    return out;
  }

  /** 集数类型 → 中文名（用于没有组名时的小节标题） */
  private static kindName(kind: number): string {
    if (kind === 2) {
      return '卷';
    }
    return kind === 1 ? '话' : '其他';
  }

  /** 章节标题 → 集数类型（1 话 / 2 卷 / 3 认不出） */
  private static kindOf(name: string, defKind: number): number {
    const q: MhgSeq = Mhg.seqOf(name);
    if (!q.ok) {
      return 3;
    }
    return q.kind === 0 ? defKind : q.kind;
  }

  /**
   * 把一组章节排成**旧→新**。
   *
   * 用标题里的集数排（`第35回` / `第1.1话` / `第二十三话` / `第01卷`），
   * 而不是信站点的 DOM 顺序 —— 混排作品里站点自己也是乱的。
   * 解析不出集数的（"XX特别篇""新婚夜床上的…"）按站点方向翻成旧→新后追加到末尾。
   *
   * @param rank 组优先级（10 话 / 50 卷 / 90 番外），用来给"没写单位"的标题定类型
   */
  private static ascGroup(list: Array<Chapter>, rank: number): Array<Chapter> {
    const out: Array<Chapter> = [];
    if (list.length === 0) {
      return out;
    }
    const defKind: number = rank === 50 ? 2 : 1;
    const parsed: Array<Chapter> = [];
    const rest: Array<Chapter> = [];
    const pos: Map<string, number> = new Map<string, number>();
    for (let i = 0; i < list.length; i++) {
      pos.set(list[i].uuid, i);
      if (Mhg.seqOf(list[i].name).ok) {
        parsed.push(list[i]);
      } else {
        rest.push(list[i]);
      }
    }
    parsed.sort((x: Chapter, y: Chapter) => {
      const a: MhgSeq = Mhg.seqOf(x.name);
      const b: MhgSeq = Mhg.seqOf(y.name);
      const ka: number = a.kind === 0 ? defKind : a.kind;
      const kb: number = b.kind === 0 ? defKind : b.kind;
      if (ka !== kb) {
        return ka - kb;
      }
      if (a.no !== b.no) {
        return a.no - b.no;
      }
      const ia: number | undefined = pos.get(x.uuid);
      const ib: number | undefined = pos.get(y.uuid);
      return (ia === undefined ? 0 : ia) - (ib === undefined ? 0 : ib);
    });
    // 站点方向：新→旧（绝大多数）还是旧→新 —— 用组内首尾章节号判断
    const desc: boolean = list.length > 1
      ? Mhg.cidOf(list[0]) >= Mhg.cidOf(list[list.length - 1]) : true;
    if (desc) {
      rest.reverse();
    }
    for (let i = 0; i < parsed.length; i++) {
      out.push(parsed[i]);
    }
    for (let i = 0; i < rest.length; i++) {
      out.push(rest[i]);
    }
    return out;
  }

  /** 章节标题 → 集数（支持繁体、汉字数字、小数、带副标题） */
  private static seqOf(name: string): MhgSeq {
    const r: MhgSeq = new MhgSeq();
    const len: number = name.length;
    if (len === 0) {
      return r;
    }
    // 归一：全角数字→半角、繁体字→简体、去掉空白
    let s: string = '';
    for (let i = 0; i < len; i++) {
      const ch: string = name.charAt(i);
      const code: number = name.charCodeAt(i);
      if (code >= 0xFF10 && code <= 0xFF19) {
        s += String.fromCharCode(code - 0xFF10 + 48);
      } else if (ch === '話') {
        s += '话';
      } else if (ch === '巻') {
        s += '卷';
      } else if (ch === '冊') {
        s += '册';
      } else if (ch === '回' || ch === '迴') {
        s += '回';
      } else if (ch === ' ' || ch === '\u3000') {
        continue;
      } else {
        s += ch;
      }
    }
    const re: RegExp = new RegExp(
      '(?:第)?([0-9]+(?:\\.[0-9]+)?|[零〇一二三四五六七八九十百千两]+)\\s*(话|回|集|期|章|卷|册|部|季)?');
    const m: RegExpExecArray | null = re.exec(s);
    if (m === null) {
      return r;
    }
    const raw: string = m[1];
    let no: number = 0;
    const head: string = raw.charAt(0);
    if (head >= '0' && head <= '9') {
      no = Number.parseFloat(raw);
    } else {
      no = Mhg.cnNum(raw);
    }
    if (!isFinite(no)) {
      return r;
    }
    const unit: string = m[2] === undefined ? '' : m[2];
    if (unit.length === 0) {
      // 没写单位时**只认"整串就是个页码"**（`01` / `1.5`）。
      // 否则「蜘蛛女侠V9」「…本该是1年的契约却变成100年」这种带数字的其它作品名/副标题
      // 也会被当成章节号，排出来就是一团乱。
      const only: RegExp = new RegExp('^第?[0-9]+(?:\\.[0-9]+)?$');
      if (!only.test(s)) {
        return r;
      }
    }
    r.ok = true;
    r.no = no;
    if (unit === '卷' || unit === '册' || unit === '部') {
      r.kind = 2;
    } else if (unit.length > 0) {
      r.kind = 1;
    } else {
      r.kind = 0;
    }
    return r;
  }

  /** 汉字数字 → 阿拉伯数字（`二十三` → 23、`一百零五` → 105、`两` → 2） */
  private static cnNum(s: string): number {
    const DIG: string = '零一二三四五六七八九';
    let total: number = 0;
    let section: number = 0;
    let cur: number = 0;
    let seen: boolean = false;
    for (let i = 0; i < s.length; i++) {
      const ch: string = s.charAt(i);
      const d: number = DIG.indexOf(ch);
      if (d >= 0) {
        cur = d;
        seen = true;
        continue;
      }
      if (ch === '〇') {
        cur = 0;
        seen = true;
        continue;
      }
      if (ch === '两') {
        cur = 2;
        seen = true;
        continue;
      }
      if (ch === '万') {
        total += (section + cur) * 10000;
        section = 0;
        cur = 0;
        seen = true;
        continue;
      }
      let mul: number = 0;
      if (ch === '十') {
        mul = 10;
      } else if (ch === '百') {
        mul = 100;
      } else if (ch === '千') {
        mul = 1000;
      }
      if (mul > 0) {
        section += (cur === 0 ? 1 : cur) * mul;
        cur = 0;
        seen = true;
      }
    }
    return seen ? total + section + cur : 0;
  }

  /** 章节号（站点数字 uuid）—— 只用来判断页面是"新→旧"还是"旧→新" */
  private static cidOf(c: Chapter): number {
    const n: number = Number.parseInt(c.uuid, 10);
    return isFinite(n) ? n : 0;
  }

  /** 组名 → 阅读优先级（小的先读） */
  private static groupRank(name: string): number {
    if (name.indexOf('番外') >= 0 || name.indexOf('外传') >= 0 || name.indexOf('其它') >= 0
      || name.indexOf('其他') >= 0) {
      return 90;
    }
    if (name.indexOf('单行本') >= 0 || name.indexOf('卷') >= 0) {
      return 50;
    }
    return 10;
  }

  /**
   * 组优先级：先看组名，组名给不出结论时**看组内标题**。
   *
   * 站点有的作品组名就叫「连载」「章节」，光看名字分不出话/卷；
   * 这时统计标题里带"卷/册"的比例，过半就当卷组。
   */
  private static groupRankOf(name: string, list: Array<Chapter>): number {
    const byName: number = Mhg.groupRank(name);
    if (byName !== 10 || name.length === 0) {
      return byName;
    }
    let vol: number = 0;
    const n: number = list.length;
    for (let i = 0; i < n; i++) {
      if (Mhg.seqOf(list[i].name).kind === 2) {
        vol++;
      }
    }
    return n > 0 && vol * 2 > n ? 50 : 10;
  }

  /**
   * 从一个 HTML 块里抽章节链接。
   *
   * ★ 以前是一个"必须 href 在前、title 在后"的整段正则：
   *   `<a[^>]*href="…" [^>]*?title="…"…>`。其他图源不同模板的属性顺序并不统一，
   *   「话」列表常写成 `<a title="第1话" href="…">`（title 在前），
   *   于是整组解析出 0 条、被当成"没有这一组"丢掉 —— 现象就是**只剩卷**。
   *
   * 现在先切 `<a ...>…</a>`，再分别取 href / title，属性顺序无关、title 可有可无
   * （没有就用内文）。作品 id 仍然强制校验，页面下方的「猜你喜欢」不会混进来。
   */
  private static parseAnchors(block: string, id: string, allowOther: boolean): Array<Chapter> {
    const out: Array<Chapter> = [];
    const re: RegExp = new RegExp('<a\\s([^>]{0,600})>([\\s\\S]{0,220}?)</a>', 'g');
    const seen: Set<string> = new Set<string>();
    let m: RegExpExecArray | null = re.exec(block);
    while (m !== null) {
      const attrs: string = m[1];
      const href: string = Mhg.attrOf(attrs, 'href');
      // 兼容 `/comic/1031/9148.html` 与分页形态 `/comic/1031/9148/1.html`
      const hm: RegExpExecArray | null = new RegExp('/comic/([0-9]+)/([0-9]+)(?:/[0-9]+)?\\.html').exec(href);
      if (hm !== null && !seen.has(hm[2]) && (allowOther || id.length === 0 || hm[1] === id)) {
        const inner: string = m[2];
        let name: string = Mhg.fit(Mhg.decode(Mhg.attrOf(attrs, 'title')));
        if (name.length === 0) {
          name = Mhg.fit(Mhg.decode(Mhg.stripTags(inner)));
        }
        const c: Chapter = new Chapter();
        c.uuid = hm[2];
        c.comicId = hm[1];
        c.name = name.length > 0 ? name : `第 ${hm[2]} 话`;
        const pm: RegExpExecArray | null = new RegExp('<i>([0-9]+)p</i>').exec(inner);
        c.size = pm !== null ? Number.parseInt(pm[1], 10) : 0;
        seen.add(hm[2]);
        out.push(c);
      }
      m = re.exec(block);
    }
    return out;
  }

  /** 一眼看出是"推荐位"而不是章节区的标题 */
  private static isRecoBlock(title: string): boolean {
    const bad: Array<string> = ['猜你喜欢', '推荐', '相关', '热门', '排行', '评论', '标签', '同类'];
    for (let i = 0; i < bad.length; i++) {
      if (title.indexOf(bad[i]) >= 0) {
        return true;
      }
    }
    return false;
  }

  /**
   * 区间内出现最多的作品 id（且不是本页 id、占比 ≥80%）。
   *
   * 用来认领"挂在本作详情页里、但链接指向另一个作品 id"的章节组。
   */
  private static dominantOf(list: Array<Chapter>, self: string): string {
    const stat: Map<string, number> = new Map<string, number>();
    for (let i = 0; i < list.length; i++) {
      const k: string = list[i].comicId;
      const n: number = stat.get(k) !== undefined ? (stat.get(k) as number) : 0;
      stat.set(k, n + 1);
    }
    let best: string = '';
    let bestN: number = 0;
    stat.forEach((n: number, k: string) => {
      if (n > bestN) {
        bestN = n;
        best = k;
      }
    });
    if (best.length === 0 || best === self) {
      return '';
    }
    return bestN * 5 >= list.length * 4 ? best : '';
  }

  // ------------------------------------------------------------------ 章节图片

  /**
   * 一话的页面地址 → **本地文件**（`file://`）。
   *
   * 为什么不直接把远程地址给阅读器：图床要 `Referer`，而 ArkUI 的 `Image` 组件
   * 发的请求带不了自定义头（会 403）。所以这里先用 `Http` 把每页抓到
   * `<files>/mhg/<作品>/<话>/N.jpg`，再交给阅读器 —— 顺带就有了"看过即离线"。
   *
   * 命中缓存时**一个网络请求都不发**，断网也能翻已读过的章节。
   */
  static async pages(pathWord: string, chapterUuid: string): Promise<MhgOut<ChapterPages>> {
    const out: MhgOut<ChapterPages> = new MhgOut<ChapterPages>();
    const id: string = Mhg.idOf(pathWord);
    if (id.length === 0) {
      out.fail = '不是其他图源的作品编号';
      return out;
    }
    const root: string = Mhg.root();
    if (root.length === 0) {
      out.fail = '应用文件目录不可用';
      return out;
    }
    if (!Mhg.purged) {
      Mhg.purged = true;
      Mhg.init();
    }
    const dir: string = `${root}/${id}/${chapterUuid}`;
    const key: string = `${pathWord}/${chapterUuid}`;
    /*
     * ① 本地优先，而且要**宽松命中**。
     *
     * 旧逻辑是"少一页就整话重来"：只要有一页没落盘，就丢掉缓存、重新跑一遍
     * 章节页探测（2–6 秒）+ 重新等前几页 —— 这就是"打开一话要等特别久"里
     * 最难受的一段（明明 23 页都在本地，只缺第 24 页）。
     * 现在：有 meta、第 1 页在，就直接开卷；缺的页在后台补，用户点到时
     * 还能用重试单页插队补抓（`fixPage`）。
     */
    const n: number = Mhg.metaN(dir);
    if (n > 0 && Mhg.fileOk(`${dir}/0.jpg`)) {
      // 旧版"只有 1 页"的残废缓存仍然不可信：详情页写着多页就重抓
      if (n === 1) {
        const want: number = await Mhg.sizeOf(pathWord, chapterUuid);
        if (want <= 1) {
          out.value = Mhg.asPages(pathWord, [`${dir}/0.jpg`]);
          Logger.i(TAG, `命中本地页缓存 ${id}/${chapterUuid}：1 页（详情页也是 1 页）`);
          return out;
        }
        Logger.i(TAG, `缓存只有 1 页、详情页却是 ${want} 页，判定缓存残废，重抓 ${id}/${chapterUuid}`);
        Mhg.deleteDir(dir);
      } else {
        const urls: Array<string> = Mhg.urlsOf(dir, key);
        /*
         * ★ 命中缓存也要体检：只要有两页存了同一张图就说明这一话的
         *   地址表被污染过。错图一旦留下，用户翻到那里就永远是重复的。
         *   （定位逻辑已在上一轮修好，这里清掉后逐页重取就能得到正确页。）
         */
        const dupHit: number = Mhg.purgeDuplicates(dir, urls, key);
        if (dupHit > 0) {
          Mhg.startRepair(pathWord, chapterUuid, dir, urls, key);
          await Mhg.warmHead(dir, urls, false);
        }
        const files: Array<string> = [];
        let miss: number = 0;
        for (let i = 0; i < n; i++) {
          const f: string = `${dir}/${i}.jpg`;
          if (!Mhg.fileOk(f)) {
            miss++;
          }
          files.push(f);
        }
        if (miss > 0 && urls.length >= n) {
          /*
           * 缺得太多（连第 2 页都不在）就先补前几页再开卷 —— 否则一进去满屏裂图，
           * 比多等一两秒糟得多。只缺零星几页则直接开卷、后台补。
           */
          if (!Mhg.fileOk(`${dir}/1.jpg`)) {
            Logger.i(TAG, `缓存缺 ${miss}/${n} 页且第 2 页不在，先补前几页再开卷`);
            await Mhg.warmHead(dir, urls, urls.length <= Mhg.HEAD);
            // 补完还是没第 2 页 → 地址表多半是"推算错"的那一版，逐页定位重修
            if (!Mhg.fileOk(`${dir}/1.jpg`)) {
              Mhg.startRepair(pathWord, chapterUuid, dir, urls, key);
            }
          } else {
            Logger.i(TAG, `缓存命中但有 ${miss}/${n} 页缺失，后台补：${id}/${chapterUuid}`);
          }
          Mhg.startWarm(dir, urls, key, pathWord, chapterUuid);
        } else if (miss > 0) {
          // 升级前落盘的章节没有 `urls.txt`：后台补一次探测，再补齐缺页
          Logger.i(TAG, `缓存缺 ${miss}/${n} 页且没有页面地址表，后台补探测`);
          Mhg.probeUrls(pathWord, chapterUuid, dir).then((u: Array<string>) => {
            if (u.length > 0) {
              Mhg.remote.set(key, u);
              Mhg.startWarm(dir, u, key, pathWord, chapterUuid);
            }
          });
        }
        out.value = Mhg.asPages(pathWord, files);
        Logger.i(TAG, `命中本地页缓存 ${id}/${chapterUuid}：${n} 页（缺 ${miss}）`);
        return out;
      }
    }
    /*
     * ② 探测结果也落盘（`urls.json`）。
     *
     * 章节页那一步要开隐藏 Web、等脚本跑、必要时还翻一页催地址（2–6 秒），
     * 而图片地址在一话内是**稳定**的。存一份，下次（哪怕图片缓存被清了）
     * 就能跳过探测直接下载 —— 二次打开同一话基本是秒开。
     */
    let urls: Array<string> = Mhg.urlsOf(dir, key);
    if (urls.length === 0) {
      // ★ 用章节**自己**所属的作品 id：本页 id 只代表"你从哪个详情页点进来"，
      //   而「单话」组可能挂在同一作品的另一个版本页下（连载版 / 单行本版是两个 id）。
      const owner: string = Mhg.ownerOf(chapterUuid, id);
      const url: string = `${SITE}/comic/${owner}/${chapterUuid}.html`;
      const pr: MhgProbeResult = await MhgBridge.probe(url);
      if (pr.value === undefined) {
        out.fail = pr.error.length > 0 ? pr.error : '章节页解析失败';
        return out;
      }
      /*
       * ★ 最后一道校验：**页面自己报的地址**必须是这一章。
       *
       * 隐藏 Web 只有一个实例，上一章的迟到回调一旦被当成新任务的结果，
       * 就会把别的漫画的图片地址写进这一话的缓存 —— 现象是"打开 JOJO，
       * 画面却是刚才那本《久留美》"，而且之后一直错（缓存被污染）。
       * 这里拿 `location.href` 再核对一次章节号，不一致就整份丢弃。
       */
      if (!Mhg.sameChapter(pr.value.pageUrl, chapterUuid, owner)) {
        Logger.w(TAG, `探测结果来自另一章（${Mhg.tailOf(pr.value.pageUrl)}），丢弃：期望 ${chapterUuid}`);
        out.fail = '章节页加载串了，重开这一话再试';
        return out;
      }
      // ★ 第二道保险：章节页偶尔跑不出 `#pageSelect`（脚本被拦/模板换版），
      //   这时 n=0，光靠探测结果就只能拼出 1 页。详情页里的 `<i>24p</i>` 是
      //   **服务端渲染**的页数，不受脚本影响，正好拿来兜底。
      // ★ 详情页的 `<i>Np</i>` 是服务端渲染，比脚本填充的 pageSelect 更可靠。
      //   两者不一致时以详情页为准（pageSelect 里偶尔混进别的分组，页数会偏大，
      //   阅读器页码随之错乱）。取章节表有 3 分钟缓存，不会拖慢开卷。
      const want: number = await Mhg.sizeOf(pathWord, chapterUuid);
      if (want > 0 && (pr.value.n <= 0 || pr.value.n !== want)) {
        Logger.i(TAG, `页数以详情页为准：探测=${pr.value.n} 详情页=${want}`);
        pr.value.n = want;
      }
      urls = Mhg.expand(pr.value);
      if (urls.length > 0) {
        Mhg.writeUrls(dir, urls);
      }
    } else {
      Logger.i(TAG, `命中页面地址缓存（跳过章节页探测）：${id}/${chapterUuid} ${urls.length} 页`);
    }
    if (urls.length === 0) {
      out.fail = '章节页里没有图片地址';
      return out;
    }
    Mhg.remote.set(key, urls);
    // 短章（≤HEAD 页）**等全部落盘**再开卷；长章节只等前几页，其余后台补 ——
    // 后台补齐本身就是"往后预加载"，翻页时图大多已经在本地了，不会一格一格等。
    const full: boolean = urls.length <= Mhg.HEAD;
    await Mhg.warmHead(dir, urls, full);
    /*
     * ★ 体检：地址表错位时，错地址也可能恰好指向一张真图，
     *   于是第 5 页存的是第 3 页的画面（用户看到的"重复画面"）。
     *   重复页在这里被清空并转逐页定位，不把错图交出去。
     */
    const dup: number = Mhg.purgeDuplicates(dir, urls, key);
    if (dup > 0) {
      Mhg.startRepair(pathWord, chapterUuid, dir, urls, key);
      await Mhg.warmHead(dir, urls, false);
    }
    // 用"目录里真的有哪些页"来判断（warmHead 返回的是**应有**的页数，
    // 缺页时它也会给满，直接拿它判断会漏掉"只下来第 1 页"这种状态）
    let local: Array<string> = Mhg.localOf(dir, urls.length);
    /*
     * ★★ 算术推算失灵的章节（第 1 页下来、第 2 页起全打不开）。
     *
     * 图片名并不总是等差：常见两种真实情况 ——
     *   · 第 1 页是汉化组声明图（`notice.jpg`），第 2 页起才是 `000001`；
     *   · 长章节中途换了图床目录 / 换了命名段。
     * 这时 `expand()` 推出来的地址全是 404，旧版的做法是"整话只留 1 页"，
     * 于是 JOJO 这类作品永远只显示第一页。
     *
     * 现在改成：**问站点自己**。让隐藏 Web 翻到第 2、3 页，把它写进
     * `#mangaFile` 的真实地址读回来（一次 1–2 秒），补进地址表再下载。
     * 首屏最多多等两三秒，但换来的是"这一话真的能看"。
     */
    if (local.length <= 1 && urls.length > 1 && Mhg.fileOk(`${dir}/0.jpg`)) {
      Logger.w(TAG, `页面地址推算失灵（只下来第 1 页，共 ${urls.length} 页），改为逐页定位`);
      await Mhg.repair(pathWord, chapterUuid, dir, urls, key, 1,
        urls.length < Mhg.HEAD ? urls.length : Mhg.HEAD);
      local = Mhg.localOf(dir, urls.length);
      Logger.i(TAG, `逐页定位后本话可读 ${local.length}/${urls.length} 页`);
      /*
       * ★ 只有"推算确实错了"才在后台继续逐页定位。
       *   正常的长章节（前 3 页下来了、后面还在下）**绝不能**走这条 ——
       *   那会为每一话额外跑四十次网页翻页，白白拖慢也费流量。
       */
      if (local.length < urls.length) {
        Mhg.startRepair(pathWord, chapterUuid, dir, urls, key);
      }
    }
    if (local.length === 0) {
      // 第 1 页都没下来：报错比铺一墙裂图好（用户能重开，也不会把脏目录写成缓存）
      out.fail = '这一话的图片没下下来，检查网络后再试';
      return out;
    }
    if (!full) {
      Mhg.startWarm(dir, urls, key, pathWord, chapterUuid);
    }
    /*
     * ★ 交给阅读器的仍是**整章 n 个位置**（缺的页也在里面）。
     *   只把"已经下好的页"交出去会让页码整体前移（第 3 页显示成第 2 页），
     *   而缺页本身在阅读器里是"可点重试"的（重试会走 `fixPage` 单页定位）。
     */
    out.value = Mhg.asPages(pathWord, Mhg.allPaths(dir, urls.length));
    return out;
  }

  /** 统一写 meta：把作品号一并记下，命中缓存时可核对（防串台） */
  private static writeMeta(dir: string, n: number): void {
    const meta: MhgMeta = new MhgMeta();
    meta.n = n;
    meta.v = Mhg.CACHE_VER;
    // 目录就是 `<root>/<作品号>/<章节号>`，倒数第二段即作品号
    const parts: Array<string> = dir.split('/');
    meta.cid = parts.length >= 2 ? parts[parts.length - 2] : '';
    Mhg.writeText(`${dir}/meta.json`, JSON.stringify(meta));
  }

  /**
   * 手动重载本章：清掉这一话的全部本地缓存（页图 / 地址表 / meta），
   * 让下一次 `pages()` 强制重新探测页数与图片地址。
   *
   * 用途：站点分页结构变了、缓存被串台污染、或早期版本把这一话钉死在 1 页 ——
   * 用户点一下就能重来，不必去清整个 App 的数据。
   */
  static reloadChapter(pathWord: string, chapterUuid: string): void {
    const id: string = Mhg.idOf(pathWord);
    if (id.length === 0 || chapterUuid.length === 0) {
      return;
    }
    const root: string = Mhg.root();
    const dir: string = `${root}/${id}/${chapterUuid}`;
    const key: string = `${pathWord}/${chapterUuid}`;
    Logger.i(TAG, `手动重载本章，清缓存：${id}/${chapterUuid}`);
    Mhg.deleteDir(dir);
    Mhg.remote.delete(key);
    Mhg.inflight.delete(key);
    Mhg.repairing.delete(`repair:${key}`);
    Mhg.fixing.forEach((v: Promise<string>, k: string) => {
      if (k.indexOf(`${key}#`) === 0) {
        Mhg.fixing.delete(k);
      }
    });
    Mhg.windows.delete(key);
  }

  /**
   * 一页图片的轻量指纹：文件体积 + 头部 64 字节的滚动哈希。
   *
   * 用途是发现"两页其实存的是同一张图"（地址表错位时最典型的症状）。
   * 不读整张图：图片有几百 KB，开卷时逐页读一遍会拖慢首屏；
   * 同一张图必然体积完全相同，不同页体积恰好相同的概率极低，
   * 加上头部 64 字节后误判基本不可能。
   */
  private static fingerprint(file: string): string {
    try {
      const st: fileIo.Stat = fileIo.statSync(file);
      if (st.size < 128) {
        return '';
      }
      const f: fileIo.File = fileIo.openSync(file, fileIo.OpenMode.READ_ONLY);
      try {
        const buf: ArrayBuffer = new ArrayBuffer(64);
        const n: number = fileIo.readSync(f.fd, buf);
        const b: Uint8Array = new Uint8Array(buf, 0, n > 0 ? n : 0);
        let h: number = 2166136261;
        h = (h + st.size * 31) >>> 0;
        h = (h + (st.size >>> 16) * 31) >>> 0;
        for (let i = 0; i < b.length; i++) {
          h = (h + b[i] * 31) >>> 0;
        }
        return `${st.size}:${h}`;
      } finally {
        fileIo.closeSync(f);
      }
    } catch (err) {
      return '';
    }
  }

  /**
   * 缓存体检：把"地址重复"或"图片内容重复"的页清空，交给逐页定位重取。
   *
   * ★ 为什么必须有这一步：地址表一旦错位，错图会被当成正确的第 N 页
   *   落盘并写进 meta，之后每次打开都命中这份脏缓存 —— 用户点手动重载
   *   之外没有任何自愈机会。这里在开卷时做一次 O(n) 检查（只读每页 64 字节），
   *   发现重复就把地址置空、删掉错图，再启动逐页定位把真相拿回来。
   *
   * @returns 被清空的页数
   */
  private static purgeDuplicates(dir: string, urls: Array<string>, key: string): number {
    const seenUrl: Map<string, number> = new Map<string, number>();
    const seenImg: Map<string, number> = new Map<string, number>();
    let bad: number = 0;
    for (let i = 0; i < urls.length; i++) {
      let dup: number = -1;
      const u: string = urls[i];
      if (u.length > 0) {
        const prev: number | undefined = seenUrl.get(u);
        if (prev !== undefined) {
          dup = prev;
        } else {
          seenUrl.set(u, i);
        }
      }
      const file: string = `${dir}/${i}.jpg`;
      if (dup < 0 && Mhg.fileOk(file)) {
        const sig: string = Mhg.fingerprint(file);
        if (sig.length > 0) {
          const prev: number | undefined = seenImg.get(sig);
          if (prev !== undefined) {
            dup = prev;
          } else {
            seenImg.set(sig, i);
          }
        }
      }
      if (dup >= 0) {
        bad++;
        Logger.w(TAG, `第 ${i + 1} 页与第 ${dup + 1} 页重复（地址或图片内容），清空后逐页重定位`);
        urls[i] = '';
        try {
          if (fileIo.accessSync(file)) {
            fileIo.unlinkSync(file);
          }
        } catch (err) {
          // 删不掉也无妨：地址已清空，下一轮 warmHead 会覆盖它
        }
      }
    }
    if (bad > 0) {
      Mhg.writeUrls(dir, urls);
      Mhg.remote.set(key, urls);
      Logger.w(TAG, `缓存体检清掉 ${bad} 页重复画面：${key}`);
    }
    return bad;
  }

  /** 0..n-1 的标准页路径（不检查文件在不在，见 `pages()` 的说明） */
  private static allPaths(dir: string, n: number): Array<string> {
    const out: Array<string> = [];
    for (let i = 0; i < n; i++) {
      out.push(`${dir}/${i}.jpg`);
    }
    return out;
  }

  /**
   * 单页插队补抓（阅读器的"重试"用它）。
   *
   * ★ 阅读器手上的地址是 `file://`，而 `UrlSource.urlOf()` 对本地路径**不能加
   *   任何查询参数**（加了会被系统加载器当成另一个路径，直接失败）。所以
   *   "重试"对缺图的页以前是空操作 —— 文件还是不存在，地址也没变，图框照样裂。
   *   这里的做法是：真去把这一页下下来，成功后**换一个文件名**（`N.f123.jpg`）
   *   交给阅读器 —— 地址变了，`Image` 才会真的重新加载。
   *
   * @returns 可用地址（`file://…`）；补不到返回空串
   */
  static async fixPage(pathWord: string, chapterUuid: string, index: number): Promise<string> {
    const id: string = Mhg.idOf(pathWord);
    const root: string = Mhg.root();
    if (id.length === 0 || root.length === 0 || index < 0) {
      return '';
    }
    const dir: string = `${root}/${id}/${chapterUuid}`;
    const key: string = `${pathWord}/${chapterUuid}`;
    const plain: string = `${dir}/${index}.jpg`;
    /*
     * ★ 这里刻意**不再**"文件存在就直接返回"。
     *
     * 旧版：`if (fileOk(plain) && looksImage(plain)) return file://plain;`
     * —— 用户点重试，结果返回的还是那个打不开的文件，图当然还是裂的
     * （"重试几乎没用"就是这条）。用户点重试表达的是"这个文件读不出来，
     * 再下一遍"，所以这里一律真去重下。
     */
    if (Mhg.fileOk(plain) && !Http.looksImage(plain)) {
      Logger.w(TAG, `第 ${index + 1} 页本地文件不是图片，删掉重下`);
      try {
        fileIo.unlinkSync(plain);
      } catch (err) {
        // 删不掉就换个文件名写，不影响本次
      }
    }
    const running: Promise<string> | undefined = Mhg.fixing.get(`${key}#${index}`);
    if (running !== undefined) {
      return running;
    }
    const job: Promise<string> = Mhg.fetchOne(pathWord, chapterUuid, dir, key, index).then((r: string) => {
      Mhg.fixing.delete(`${key}#${index}`);
      return r;
    }).catch(() => {
      Mhg.fixing.delete(`${key}#${index}`);
      return '';
    });
    Mhg.fixing.set(`${key}#${index}`, job);
    return job;
  }

  /**
   * 把第 `index` 页下下来，返回**换了名字**的本地地址。
   *
   * 两条候选地址：
   * 1. 地址表里的（算术推算或上次定位的结果）—— 绝大多数页走这条；
   * 2. 1 打不开时，让隐藏 Web 翻到这一页，读站点自己写出的真实地址
   *    （`MhgBridge.locate`）—— 专治"推算错了所以永远打不开"。
   */
  private static async fetchOne(pathWord: string, chapterUuid: string, dir: string,
    key: string, index: number): Promise<string> {
    Mhg.ensureDir(dir);
    let urls: Array<string> = Mhg.urlsOf(dir, key);
    if (index >= urls.length) {
      // 老缓存没有 `urls.txt`（升级前落盘的章节）：重新探测一次，把地址表补出来
      Logger.i(TAG, `第 ${index + 1} 页没有远程地址，重新探测章节页`);
      urls = await Mhg.probeUrls(pathWord, chapterUuid, dir);
      if (urls.length > 0) {
        Mhg.remote.set(key, urls);
      }
    }
    if (index < urls.length && urls[index].length > 0) {
      const got: string = await Mhg.grab(urls[index], dir, index);
      if (got.length > 0) {
        return got;
      }
      Logger.w(TAG, `第 ${index + 1} 页按推算地址下不下来，改用站点定位`);
    }
    // —— 站点定位：翻到那一页，读它自己写出来的地址 ——
    const loc: string = await Mhg.locateAt(pathWord, chapterUuid, index + 1);
    if (loc.length === 0) {
      Logger.w(TAG, `补抓失败：站点也没给出第 ${index + 1} 页的地址（${key}）`);
      return '';
    }
    if (index < urls.length ? urls[index] !== loc : true) {
      while (urls.length <= index) {
        urls.push('');
      }
      urls[index] = loc;
      Mhg.writeUrls(dir, urls);
      Mhg.remote.set(key, urls);
      Logger.i(TAG, `第 ${index + 1} 页地址已修正并记入地址表`);
    }
    const got: string = await Mhg.grab(loc, dir, index);
    if (got.length === 0) {
      Logger.w(TAG, `站点点位给出的第 ${index + 1} 页也下不下来：${loc}`);
    }
    return got;
  }

  // ------------------------------------------------------------ 阅读窗口预取
  //
  // 目标：**每一页都不用等、也不用用户自己按重试**。
  //
  // 浏览器能做到是因为它按视口取图（翻到哪就并哪几张），而且连接是热的。
  // 这里做同样的事：
  //   · 进度到第 p 页 → 立刻把 [p+1, p+5] 排进高优先级队列（ahead = 5 次翻页）；
  //   · 窗口里"之前失败过"的页也一并重试（带退避，不会把失败页捶爆）；
  //   · 地址表里是空位的页（推算失败）走站点定位补真地址，再下。

  /**
   * 这一页如果已经在本地，返回 `file://` 地址；否则空串。
   *
   * 阅读器靠它判断"后台已经把这一页补好了，可以换地址重载了" ——
   * 换地址才会让 `Image` 丢掉"这个路径打不开"的旧结果。
   */
  static localPage(pathWord: string, chapterUuid: string, index: number): string {
    const id: string = Mhg.idOf(pathWord);
    const root: string = Mhg.root();
    if (id.length === 0 || root.length === 0 || index < 0) {
      return '';
    }
    const dir: string = `${root}/${id}/${chapterUuid}`;
    const f: string = `${dir}/${index}.jpg`;
    if (Mhg.fileOk(f) && Http.looksImage(f)) {
      return `file://${f}`;
    }
    return '';
  }

  /**
   * "文件已经在本地、但阅读器手上那个地址打不开"时的救急：**复制一份换名的**。
   *
   * ★ 为什么不能直接把原路径再给一次：`Image` 是按 URL 记结果的，同一个
   *   `file://…/7.jpg` 一旦失败过，再喂一遍就还是失败（系统加载器缓存了）。
   *   后台补齐写的又正好是标准名 —— 于是"图明明已经下好了，页面上还是裂的"。
   *   这里本地复制一份（`7.f123.jpg`），不花一点网络，地址变了就能重读。
   *
   * @returns 可用的新地址；文件不可用时为空串（调用方再走真正的补抓）
   */
  static adoptPage(pathWord: string, chapterUuid: string, index: number): string {
    const id: string = Mhg.idOf(pathWord);
    const root: string = Mhg.root();
    if (id.length === 0 || root.length === 0 || index < 0) {
      return '';
    }
    const dir: string = `${root}/${id}/${chapterUuid}`;
    const plain: string = `${dir}/${index}.jpg`;
    if (!Mhg.fileOk(plain) || !Http.looksImage(plain)) {
      return '';
    }
    const file: string = `${dir}/${index}.f${Date.now() % 1000000}.jpg`;
    try {
      fileIo.copyFileSync(plain, file);
    } catch (err) {
      return `file://${plain}`;
    }
    Mhg.dropOld(dir, index, file);
    return `file://${file}`;
  }

  /**
   * 阅读窗口预取：把 `[from+1, from+1+ahead]` 里的缺页补下来。
   *
   * 不阻塞调用方（阅读器翻页时直接调，返回即走）。同一话只跑一个循环，
   * 再次调用只是把窗口往前推 —— 用户连续快速翻页时不会堆出十个并发队列。
   */
  static prefetch(pathWord: string, chapterUuid: string, from: number, ahead: number): void {
    const id: string = Mhg.idOf(pathWord);
    const root: string = Mhg.root();
    if (id.length === 0 || root.length === 0) {
      return;
    }
    const key: string = `${pathWord}/${chapterUuid}`;
    const dir: string = `${root}/${id}/${chapterUuid}`;
    const urls: Array<string> = Mhg.urlsOf(dir, key);
    if (urls.length === 0) {
      // 连地址表都没有：说明这一话还没探测过，交给 `pages()` 自己的流程
      return;
    }
    const start: number = from + 1;
    let end: number = from + 1 + (ahead > 0 ? ahead : 1);
    if (end > urls.length) {
      end = urls.length;
    }
    if (start >= end) {
      return;
    }
    let win: MhgWindow | undefined = Mhg.windows.get(key);
    if (win === undefined) {
      win = new MhgWindow();
      win.from = start;
      win.to = end;
      Mhg.windows.set(key, win);
    } else {
      // 窗口只往前推，不回退：用户往回翻时没必要把已看过的页再抢一遍
      if (start < win.from) {
        win.from = start;
      }
      if (end > win.to) {
        win.to = end;
      }
    }
    if (win.running) {
      return;
    }
    const job: MhgWindow = win;
    job.running = true;
    Mhg.runWindow(pathWord, chapterUuid, dir, key, job).then(() => {
      job.running = false;
    }).catch(() => {
      job.running = false;
    });
  }

  /** 窗口预取的执行体（并发 3，失败的页退避后再补两轮） */
  private static async runWindow(pathWord: string, chapterUuid: string, dir: string,
    key: string, win: MhgWindow): Promise<void> {
    Mhg.ensureDir(dir);
    const urls: Array<string> = Mhg.urlsOf(dir, key);
    win.failed = [];
    let next: number = win.from;
    const worker = async (): Promise<void> => {
      while (true) {
        const i: number = next;
        next++;
        // `win.to` 每轮重读：用户翻页会把它往前推，循环自然跟着走
        if (i >= win.to || i >= urls.length) {
          return;
        }
        if (Mhg.fileOk(`${dir}/${i}.jpg`)) {
          continue;
        }
        const got: boolean = await Mhg.pullOne(pathWord, chapterUuid, dir, key, i, urls);
        if (!got) {
          win.failed.push(i);
        }
      }
    };
    const jobs: Array<Promise<void>> = [];
    const lanes: number = 3;
    for (let k = 0; k < lanes; k++) {
      jobs.push(worker());
    }
    await Promise.all(jobs);
    /*
     * 失败页再补两轮（退避 700 / 1800ms）。
     * ★ 这一步就是"不用手动按重试"的实现：图床偶发 5xx、或者上一轮刚好赶上
     *   连接重建，缓一拍基本都能过。地址本身错（404）的页则在 `pullOne`
     *   里已经走过站点定位，不会在这里无意义地重试。
     */
    for (let round = 0; round < 2 && win.failed.length > 0; round++) {
      const bag: Array<number> = win.failed;
      win.failed = [];
      await Mhg.sleep(round === 0 ? 700 : 1800);
      for (let k = 0; k < bag.length; k++) {
        const i: number = bag[k];
        if (i >= urls.length || Mhg.fileOk(`${dir}/${i}.jpg`)) {
          continue;
        }
        const got: boolean = await Mhg.pullOne(pathWord, chapterUuid, dir, key, i, urls);
        if (!got) {
          win.failed.push(i);
        }
      }
    }
    if (win.failed.length > 0) {
      Logger.w(TAG, `窗口预取：第 ${win.failed.length} 页仍没下来（下次巡检/翻到再补）`);
    }
  }

  /**
   * 窗口预取里下载**一页**：先按地址表，再不行让站点定位。
   *
   * 与 `fixPage` 的区别：不换文件名（阅读器还没显示过这一页，不需要强制重载），
   * 只保证"文件落到了标准路径"；落盘成功顺带清掉页级退避。
   */
  private static async pullOne(pathWord: string, chapterUuid: string, dir: string,
    key: string, index: number, urls: Array<string>): Promise<boolean> {
    const plain: string = `${dir}/${index}.jpg`;
    let r: HttpResult = new HttpResult();
    let addr: string = index < urls.length ? urls[index] : '';
    if (addr.length > 0) {
      r = await Http.download(addr, plain, Mhg.imgHeaders());
      if (r.ok && Mhg.fileOk(plain)) {
        Mhg.retryAt.delete(`${key}#${index}`);
        return true;
      }
      Logger.w(TAG, `窗口第 ${index + 1} 页没下来（${r.err}），地址可能失效`);
    }
    // 地址空 / 下载失败 → 让站点翻到这一页，把它自己写出的真实地址读回来
    const loc: string = await Mhg.locateAt(pathWord, chapterUuid, index + 1);
    if (loc.length === 0 || loc === addr) {
      return false;
    }
    while (urls.length <= index) {
      urls.push('');
    }
    urls[index] = loc;
    Mhg.remote.set(key, urls);
    Mhg.writeUrls(dir, urls);
    r = await Http.download(loc, plain, Mhg.imgHeaders());
    if (r.ok && Mhg.fileOk(plain)) {
      Mhg.retryAt.delete(`${key}#${index}`);
      Logger.i(TAG, `窗口第 ${index + 1} 页改用站点地址后下来了`);
      return true;
    }
    return false;
  }

  /**
   * 阅读器巡检调用：窗口内**已经失败过的页**要不要现在再试一次。
   *
   * 用页级退避（`retryAt`）避免巡检每 4 秒就把同一页捶一遍 —— 那会把图床
   * 越捶越慢（限流就是这么触发的）。
   */
  static canRetry(pathWord: string, chapterUuid: string, index: number): boolean {
    const k: string = `${pathWord}/${chapterUuid}#${index}`;
    const at: number = Mhg.retryAt.get(k) !== undefined ? Mhg.retryAt.get(k) as number : 0;
    return Date.now() >= at;
  }

  static markRetry(pathWord: string, chapterUuid: string, index: number, ms: number): void {
    Mhg.retryAt.set(`${pathWord}/${chapterUuid}#${index}`, Date.now() + ms);
  }

  /**
   * 下载一页并落到**换过名的文件**上（`N.f123.jpg`）。
   *
   * 换名是给 `Image` 看的：同一个 `file://` 地址重试，系统加载器会一直复用
   * "这个路径打不开"的旧结果。
   */
  private static async grab(url: string, dir: string, index: number): Promise<string> {
    if (url.length === 0) {
      return '';
    }
    const file: string = `${dir}/${index}.f${Date.now() % 1000000}.jpg`;
    for (let t = 0; t < 2; t++) {
      if (t > 0) {
        await Mhg.sleep(300);
      }
      const r: HttpResult = await Http.download(url, file, Mhg.imgHeaders());
      if (r.ok && Mhg.fileOk(file) && Http.looksImage(file)) {
        Logger.i(TAG, `补抓第 ${index + 1} 页成功：${r.body} 字节`);
        // 顺手补一份标准名，让"缺页"这个状态也一起消失（下次打开不必再补）
        const plain: string = `${dir}/${index}.jpg`;
        // 复制完成后再替换，避免阅读器巡检把写到一半的文件当成完整页。
        const tmp: string = file + '.tmp';
        try {
          // 无条件覆盖：旧的标准名可能是升级前留下的**截断文件**
          //（`looksImage` 只看文件头，会把它当好的），不覆盖下次还会裂
          await fileIo.copyFile(file, tmp);
          await fileIo.rename(tmp, plain);
        } catch (err) {
          // 复制失败不影响本次显示（换名那份已经能读了）
          try {
            await fileIo.unlink(tmp);
          } catch (cleanupErr) {
            // 临时文件可能尚未创建
          }
        }
        Mhg.dropOld(dir, index, file);
        return `file://${file}`;
      }
      Logger.w(TAG, `补抓第 ${index + 1} 页失败（第 ${t + 1} 次）：${r.err}`);
      // 失败留下的半截文件要清掉，否则下一轮 `fileOk` 又会把它当成好文件
      if (Mhg.fileOk(file) && !Http.looksImage(file)) {
        try {
          fileIo.unlinkSync(file);
        } catch (err) {
          // 忽略
        }
      }
    }
    return '';
  }

  /** 清掉同一页以前留下的 `N.f*.jpg`（换名重下会产生副本，不清理会越积越多） */
  private static dropOld(dir: string, index: number, keep: string): void {
    const pre: string = `${index}.f`;
    try {
      const files: Array<string> = fileIo.listFileSync(dir);
      for (let i = 0; i < files.length; i++) {
        if (files[i].startsWith(pre) && files[i].endsWith('.jpg')) {
          const full: string = `${dir}/${files[i]}`;
          if (full !== keep) {
            fileIo.unlinkSync(full);
          }
        }
      }
    } catch (err) {
      // 清理失败不影响阅读
    }
  }

  /** 让隐藏 Web 翻到章节的第 `page` 页（1-based），返回站点写出的图片地址 */
  private static async locateAt(pathWord: string, chapterUuid: string, page: number): Promise<string> {
    const id: string = Mhg.idOf(pathWord);
    if (id.length === 0 || page <= 0) {
      return '';
    }
    const owner: string = Mhg.ownerOf(chapterUuid, id);
    const pr: MhgProbeResult = await MhgBridge.locate(`${SITE}/comic/${owner}/${chapterUuid}.html`, page);
    if (pr.value === undefined) {
      Logger.w(TAG, `定位第 ${page} 页失败：${pr.error}`);
      return '';
    }
    if (!Mhg.sameChapter(pr.value.pageUrl, chapterUuid, owner)) {
      Logger.w(TAG, `定位结果来自另一章（${Mhg.tailOf(pr.value.pageUrl)}），丢弃`);
      return '';
    }
    return pr.value.a;
  }

  /** 页面地址是不是这一章（地址为空时放行：老模板可能拿不到 `location.href`） */
  private static sameChapter(pageUrl: string, chapterUuid: string, comicId: string): boolean {
    if (pageUrl.length === 0) {
      // ★ 地址拿不到 ≠ 同一章。旧版这里放行，正是"上一章迟到的空地址结果
      //   被当成新章"的入口之一。宁可报错重开，也绝不拿错图的地址写进缓存。
      Logger.w(TAG, `探测结果没有页面地址，无法确认属于 ${comicId}/${chapterUuid}`);
      return false;
    }
    const m: RegExpExecArray | null = new RegExp('/comic/([0-9]+)/([0-9]+)').exec(pageUrl);
    if (m === null) {
      // 解析不出（站点换了 URL 形态）时退一步：只认章节号，但要求必须一致
      const u: RegExpExecArray | null = new RegExp('/([0-9]+)\\.html').exec(pageUrl);
      return u !== null && u[1] === chapterUuid;
    }
    // ★ 双号都比对：只比章节号时，两部作品的"第 1 话"会互相顶（JOJO 显示久留美）
    if (m[2] !== chapterUuid) {
      return false;
    }
    return comicId.length === 0 || m[1] === comicId;
  }

  private static tailOf(u: string): string {
    const i: number = u.indexOf('/comic/');
    return i >= 0 ? u.substring(i) : u;
  }

  /** 目录里实际存在的页（按 0..n-1 顺序，缺的跳过） */
  private static localOf(dir: string, n: number): Array<string> {
    const out: Array<string> = [];
    for (let i = 0; i < n; i++) {
      const f: string = `${dir}/${i}.jpg`;
      if (Mhg.fileOk(f)) {
        out.push(f);
      }
    }
    return out;
  }

  /**
   * 逐页定位 + 下载：把 `[from, to)` 里缺的页补出来。
   *
   * 只在"页面地址推算失灵"时用（见 `pages()` / `startRepair`）。每页要点
   * 1–2 秒（翻页 + 等 DOM 重写），所以：
   * - 首屏只补前几页（`pages()` 里传 1..HEAD）；
   * - 剩下的封顶 `REPAIR_MAX` 页，在后台慢慢来，不挡阅读。
   */
  private static async repair(pathWord: string, chapterUuid: string, dir: string,
    urls: Array<string>, key: string, from: number, to: number): Promise<void> {
    const n: number = urls.length;
    for (let i = from; i < to && i < n; i++) {
      if (Mhg.fileOk(`${dir}/${i}.jpg`)) {
        continue;
      }
      /*
       * 让路：隐藏 Web 是**串行**的（一次一个任务）。用户这时打开另一话、
       * 或点了重试，任务会排在后台修复后面 —— 一修四十页能让人干等一分多钟。
       * 队列里一有新任务就先收手，剩下的页等下次打开再补。
       */
      if (MhgBridge.pending() > 0) {
        Logger.i(TAG, `后台修复让路（队列 ${MhgBridge.pending()} 个任务），已补到第 ${i} 页`);
        break;
      }
      const loc: string = await Mhg.locateAt(pathWord, chapterUuid, i + 1);
      if (loc.length === 0) {
        Logger.w(TAG, `逐页修复：第 ${i + 1}/${n} 页定位失败`);
        continue;
      }
      if (i >= urls.length) {
        continue;
      }
      urls[i] = loc;
      Mhg.writeUrls(dir, urls);
      Mhg.remote.set(key, urls);
      const got: string = await Mhg.grab(loc, dir, i);
      if (got.length === 0) {
        Logger.w(TAG, `逐页修复：第 ${i + 1}/${n} 页下载失败`);
      }
    }
    // 修完再落 meta：下一次打开直接读本地，不必再跑一遍定位
    if (Mhg.fileOk(`${dir}/0.jpg`)) {
      Mhg.writeMeta(dir, n);
    }
  }

  /** 后台逐页修复（同一话只跑一个；不阻塞任何调用方） */
  private static startRepair(pathWord: string, chapterUuid: string, dir: string,
    urls: Array<string>, key: string): void {
    const rk: string = `repair:${key}`;
    if (Mhg.repairing.has(rk)) {
      return;
    }
    Mhg.repairing.add(rk);
    // 从第 2 页起（第 1 页总在，已存在的页会自动跳过）—— 缺页可能就在第 2 页
    const from: number = 1;
    const to: number = urls.length < from + Mhg.REPAIR_MAX ? urls.length : from + Mhg.REPAIR_MAX;
    Mhg.repair(pathWord, chapterUuid, dir, urls, key, from, to).then(() => {
      Mhg.repairing.delete(rk);
    }).catch(() => {
      Mhg.repairing.delete(rk);
    });
  }

  /**
   * 等某一话彻底补齐（下载队列复制 `file://` 之前用）。
   *
   * ★ `maxMs`：**别再无上限等整章**。几百页的章后台补齐要几分钟，下载队列
   *   卡在 `await` 上就表现为"点了下载一点动静都没有"。给一个上限，
   *   超时后让调用方按页现补（`fixPage`）—— 补到一页就能复制一页。
   *
   * @returns 是否在时限内补齐
   */
  static async settle(pathWord: string, chapterUuid: string, maxMs: number = 0): Promise<boolean> {
    const p: Promise<void> | undefined = Mhg.inflight.get(`${pathWord}/${chapterUuid}`);
    if (p === undefined) {
      return true;
    }
    if (maxMs <= 0) {
      await p;
      return true;
    }
    let done: boolean = false;
    const guard: Promise<void> = Mhg.sleep(maxMs).then(() => {
      return;
    });
    await Promise.race([p.then(() => {
      done = true;
    }), guard]);
    return done;
  }

  /**
   * 跑一次章节页探测，拿到整章的远程地址（顺带落盘 `urls.txt`）。
   *
   * 只在"升级前落盘的章节没有地址表"时被 `fetchOne` 用到 —— 正常路径的
   * 探测在 `pages()` 里（那里要保留完整的失败诊断文案）。
   */
  private static async probeUrls(pathWord: string, chapterUuid: string, dir: string): Promise<Array<string>> {
    const id: string = Mhg.idOf(pathWord);
    if (id.length === 0) {
      return [];
    }
    const owner: string = Mhg.ownerOf(chapterUuid, id);
    const pr: MhgProbeResult = await MhgBridge.probe(`${SITE}/comic/${owner}/${chapterUuid}.html`);
    if (pr.value === undefined) {
      Logger.w(TAG, `补探测章节页失败：${pr.error}`);
      return [];
    }
    if (!Mhg.sameChapter(pr.value.pageUrl, chapterUuid, owner)) {
      Logger.w(TAG, `补探测结果来自另一章（${Mhg.tailOf(pr.value.pageUrl)}），丢弃`);
      return [];
    }
    if (pr.value.n <= 0) {
      const want: number = await Mhg.sizeOf(pathWord, chapterUuid);
      if (want > 0) {
        pr.value.n = want;
      }
    }
    const urls: Array<string> = Mhg.expand(pr.value);
    if (urls.length > 0) {
      Mhg.writeUrls(dir, urls);
    }
    return urls;
  }

  /** 从章节表里取某一话的页数（详情页的 `<i>24p</i>`，服务端渲染，最可靠） */
  private static async sizeOf(pathWord: string, chapterUuid: string): Promise<number> {
    try {
      const list: Array<Chapter> = await Mhg.loadChapters(pathWord);
      for (let i = 0; i < list.length; i++) {
        if (list[i].uuid === chapterUuid && list[i].size > 0) {
          return list[i].size;
        }
      }
    } catch (err) {
      // 拿不到就算了：探测结果本身还能用，不该因为兜底失败而整话报错
      Logger.w(TAG, `取详情页页数失败：${Logger.errText(err as ESObject)}`);
    }
    return 0;
  }

  private static asPages(pathWord: string, files: Array<string>): ChapterPages {
    const p: ChapterPages = new ChapterPages();
    p.comicPathWord = pathWord;
    for (let i = 0; i < files.length; i++) {
      p.urls.push(`file://${files[i]}`);
    }
    return p;
  }

  /**
   * 由前两页地址推算整章。
   *
   * 例：`…/01/xindm_net_000001.jpg.webp` + `…/01/xindm_net_001002.jpg.webp`
   * → 数字段 `000001`/`001002`，步长 1001，宽度 6 ⇒ 第 3 页 `002003`。
   * 另一种作品是 `01.jpg.webp`/`02.jpg.webp` ⇒ 步长 1 直接加。
   */
  private static expand(p: MhgProbe): Array<string> {
    const first: string = Mhg.norm(Mhg.noQuery(p.a));
    const out: Array<string> = [];
    if (first.length === 0) {
      return out;
    }
    const n: number = p.n > 0 ? p.n : 1;
    /*
     * ★★ 首选：站点脚本里的**完整图片清单**（第 41 话教训）
     *
     * 其他图源的图名不是等差序列：第 41 话 19 页实际是
     * `001,002,004,005,006,008,009,010,012,013,014,016,018,019,020,022,023,024,025`。
     * 旧版拿 001/002 推出步长 1，于是第 3 格拿到 003（404）、第 4 格拿到 004
     * （其实是第 3 页）—— 用户看到"3、4 页同一张，后面越乱"。
     * 既然页面脚本把真相写出来了，就按清单逐页取，绝不再猜。
     */
    if (p.fl.length > 0) {
      for (let i = 0; i < p.fl.length; i++) {
        const u: string = Mhg.norm(Mhg.noQuery(p.fl[i]));
        if (u.length > 0) {
          out.push(u);
        }
      }
      if (out.length > 0) {
        Logger.i(TAG, `按站点图片清单铺 ${out.length} 页（探测 ${n} 页）`);
        return out;
      }
    }
    const a: MhgName = Mhg.nameOf(first);
    /*
     * ★★ 第 2 页必须"真的是第 2 页"（47478 第 41 话的教训）
     *
     * 旧版只要 `value > a.value` 就算下一页：DOM 里混进一张第 15 页的
     * 预加载图，步长就变成 14，整章地址表全部错位 —— 错地址若恰好也是
     * 有效图片，用户看到的就是"页码混乱 + 第 5 页是第 3 页的重复画面"。
     *
     * 其他图源的图片命名只有几种固定步长：纯页码 `+1`、偶尔 `+2`、
     * 双页码编码 `+1001`（000001 → 001002）。任何别的跨度都不可信，
     * 宁可只留第 1 页交给"逐页定位"（慢，但每页都是站点给的真相）。
     */
    let second: string = Mhg.norm(Mhg.noQuery(p.b));
    if (Mhg.credibleStep(a, Mhg.nameOf(second)) === 0) {
      second = '';
      for (let i = 0; i < p.al.length; i++) {
        const cand: string = Mhg.norm(Mhg.noQuery(p.al[i]));
        if (cand.length === 0 || cand === first) {
          continue;
        }
        if (Mhg.credibleStep(a, Mhg.nameOf(cand)) > 0) {
          second = cand;
          Logger.i(TAG, `站点预加载页不可信，改用候选表中的连续页：${cand}`);
          break;
        }
      }
    }
    if (second.length === 0) {
      /*
       * ★ 页数已知（>1）时**绝不猜步长**：`000001` 既可能是普通编号
       *   （下一页 `000002`，步长 1），也可能是双页码编码（`001002`，步长 1001）。
       *   猜错和之前那些广告图导致的错位一样会让整章张冠李戴。既然站点
       *   明确说了有 n 页，就保留 n 个空位让逐页定位去问站点自己。
       */
      if (n > 1) {
        return Mhg.onlyFirst(first, n, `没有可信的第 2 页地址（共 ${n} 页），交给逐页定位`);
      }
      // 页数未知时才按命名规律铺位置，避免被钉死成 1 页
      const guess: string = Mhg.guessSecond(a);
      if (guess.length === 0) {
        out.push(first);
        return out;
      }
      Logger.i(TAG, `第 2 页缺失，按命名规律推测：${guess}`);
      second = guess;
    }
    const b: MhgName = Mhg.nameOf(second);
    const step: number = Mhg.credibleStep(a, b);
    if (step === 0) {
      if (n <= 1) {
        out.push(first);
        return out;
      }
      return Mhg.onlyFirst(first, n, `第 2 页页码跨度异常，拒绝推算：${first} / ${second}`);
    }
    // 页数未知时铺 20 个位置再逐页校正，不武断钉死成 1 页
    const total: number = n > 1 ? n : 20;
    if (n <= 1) {
      Logger.w(TAG, `探测页数=${n} 但有连续的第 2 页地址，先铺 ${total} 页再校正`);
    }
    for (let i = 0; i < total; i++) {
      out.push(`${a.dir}${a.prefix}${Mhg.pad(a.value + i * step, a.width)}${a.suffix}`);
    }
    return out;
  }

  /**
   * 两个图片名能不能形成**可信的连续页码**。
   *
   * 比 `pairOk` 多了"跨度必须是站点真实存在的命名规律"这一条：
   * `+1`/`+2` 是普通编号，双页码编码是 `+1001`/`+1002`。
   * 跨度 3、14、100 这类一律拒绝 —— 那几乎肯定是广告图或别的页混进了候选表。
   *
   * @returns 可信步长；不可信返回 0
   */
  private static credibleStep(a: MhgName, b: MhgName): number {
    if (!Mhg.pairOk(a, b)) {
      return 0;
    }
    const d: number = b.value - a.value;
    return d === 1 || d === 2 || d === 1001 || d === 1002 ? d : 0;
  }

  /**
   * "只知道第 1 页"时返回的地址表：**长度仍是 n**，其余位置留空。
   *
   * ★ 为什么不能只返回 1 条：
   *   - 上层靠 `urls.length` 判断总页数（meta、`repair` 的循环上限）；
   *   - 只返回 1 条会让 `pages()` 以为"这一话就只有 1 页"，连逐页定位都不触发。
   *   留空的位置由 `repair()` 翻页定位补上（`fetchOne` 也不会对空地址发请求）。
   */
  private static onlyFirst(first: string, n: number, why: string): Array<string> {
    Logger.w(TAG, `${why}，先只保留第 1 页地址（共 ${n} 页，等待逐页定位）`);
    const out: Array<string> = [];
    out.push(first);
    for (let i = 1; i < n; i++) {
      out.push('');
    }
    return out;
  }

  /** 两个文件名能不能凑成"同一目录、同一前后缀、同宽"的等差序列 */
  private static pairOk(a: MhgName, b: MhgName): boolean {
    return a.ok && b.ok && a.dir === b.dir && a.prefix === b.prefix
      && a.suffix === b.suffix && a.width === b.width;
  }

  /**
   * 只拿到第 1 页时，按站点两种常见的命名规律推第 2 页。
   *
   * 实测两种形态：
   * - `…/01/xindm_net_000001.jpg.webp` → 第 2 页 `…_001002`（**双页码编码**：
   *   前 3 位是第 n-1 页、后 3 位是第 n 页，所以等差恰好是 1001）；
   * - `…/01/01.jpg.webp` → 第 2 页 `02.jpg.webp`（就是页码本身）。
   *
   * ★ 猜错不会让整章裂图：`warmHead` 会检查"除第 1 页外是否全失败"，
   *   是的话就只保留第 1 页。
   */
  private static guessSecond(a: MhgName): string {
    if (!a.ok) {
      return '';
    }
    // 形态 1：从 1 开始、宽度 ≤3 的页码（`01` / `001` / `1`）
    if (a.value === 1 && a.width <= 3) {
      return `${a.dir}${a.prefix}${Mhg.pad(2, a.width)}${a.suffix}`;
    }
    // 形态 2：双页码编码 `000001`（前 000 后 001）
    if (a.width === 6) {
      const hi: number = Math.floor(a.value / 1000);
      const lo: number = a.value % 1000;
      if (lo === hi + 1) {
        const next: number = (hi + 1) * 1000 + (hi + 2);
        return `${a.dir}${a.prefix}${Mhg.pad(next, 6)}${a.suffix}`;
      }
    }
    // 形态 3：从 0 开始编号（`0000` → `0001`）
    if (a.value === 0 && a.width <= 4) {
      return `${a.dir}${a.prefix}${Mhg.pad(1, a.width)}${a.suffix}`;
    }
    return '';
  }

  private static nameOf(url: string): MhgName {
    const r: MhgName = new MhgName();
    const slash: number = url.lastIndexOf('/');
    r.dir = slash >= 0 ? url.substring(0, slash + 1) : '';
    const name: string = slash >= 0 ? url.substring(slash + 1) : url;
    let end: number = -1;
    let start: number = -1;
    for (let i = name.length - 1; i >= 0; i--) {
      const ch: string = name.charAt(i);
      const digit: boolean = ch >= '0' && ch <= '9';
      if (digit) {
        if (end < 0) {
          end = i + 1;
        }
        start = i;
      } else if (end >= 0) {
        break;
      }
    }
    if (end < 0 || start < 0) {
      return r;
    }
    r.prefix = name.substring(0, start);
    const digits: string = name.substring(start, end);
    r.suffix = name.substring(end);
    r.value = Number.parseInt(digits, 10);
    r.width = digits.length;
    r.ok = r.width > 0 && Number.isNaN(r.value) === false;
    return r;
  }

  private static pad(num: number, width: number): string {
    const s: string = `${num}`;
    if (s.length >= width) {
      return s;
    }
    let out: string = s;
    while (out.length < width) {
      out = `0${out}`;
    }
    return out;
  }

  /** 先只抓前 `HEAD` 页（`all=true` 时抓全章） */
  private static async warmHead(dir: string, urls: Array<string>, all: boolean): Promise<Array<string>> {
    Mhg.ensureDir(dir);
    const total: number = urls.length;
    const head: number = all || total < Mhg.HEAD ? total : Mhg.HEAD;
    let next: number = 0;
    let okCount: number = 0;
    let notFound: number = 0;
    const worker = async (): Promise<void> => {
      while (true) {
        const i: number = next;
        next++;
        if (i >= head) {
          return;
        }
        const file: string = `${dir}/${i}.jpg`;
        if (Mhg.fileOk(file)) {
          okCount++;
          continue;
        }
        if (urls[i].length === 0) {
          // 地址还不知道（只推算出第 1 页）：别发空请求，留给 `repair()` 定位
          notFound++;
          continue;
        }
        let r: HttpResult = await Http.download(urls[i], file, Mhg.imgHeaders());
        if (!r.ok) {
          await Mhg.sleep(300);
          r = await Http.download(urls[i], file, Mhg.imgHeaders());
        }
        if (r.ok) {
          okCount++;
        } else {
          if (r.status === 404) {
            notFound++;
          }
          Logger.w(TAG, `第 ${i + 1}/${total} 页落盘失败：${r.err}`);
        }
      }
    };
    // 首屏 3 页并发拉（连接已复用，多开一条通道只是一次握手，不亏）
    const lanes: number = head < 6 ? (head > 0 ? head : 1) : 6;
    const jobs: Array<Promise<void>> = [];
    for (let k = 0; k < lanes; k++) {
      jobs.push(worker());
    }
    await Promise.all(jobs);
    /*
     * ★ 防"猜错整章裂图"：只有当**明确 404**（地址规律推错了）时才砍成 1 页。
     *
     * 旧判据是"除第 1 页外全失败"—— 走代理时前 3 页有两页超时太常见了，
     * 于是整话被砍成 1 页（用户看到的就是"只加载出第一页"）。
     * 现在：网络错误不算数（后台会补、阅读器还能单页重试），只有 404 才是真猜错。
     */
    /*
     * ★ 老判据在这里"整话只留 1 页"，现在交给上层修复流程：
     *   只下来第 1 页 + 第 2 页起明确 404 ⇒ 说明页码推算不对（第 1 页常是
     *   汉化组声明图，或长章中途换目录）。`pages()` 会调 `repair()` 让站点
     *   自己翻页把真实地址读回来，所以这里**照常写 meta**、不砍页数。
     */
    if (total > 1 && okCount <= 1 && notFound >= 2) {
      Logger.w(TAG, `第 2 页起连续 404，页码推算可能不准（等待逐页定位修复）`);
    }
    // 一页都没下来：交给上层报错，别铺一墙裂图
    if (okCount === 0) {
      Logger.w(TAG, `本话前 ${head} 页一张都没下来（共 ${total} 页）`);
      return [];
    }
    // 写 meta 的时机比"补齐"早 —— 有了它下次打开可以直接读本地，
    // 不必再跑一遍章节页脚本（那一步要 1–3 秒）。
    Mhg.writeMeta(dir, total);
    const out: Array<string> = [];
    for (let i = 0; i < total; i++) {
      out.push(`${dir}/${i}.jpg`);
    }
    return out;
  }

  /** 逐页落盘（4 路并发，单页失败重试一次；整章最多等 90 秒，别把阅读页卡死） */
  /**
   * 后台补齐（**不设整章时限**）。
   *
   * ★ 旧版有一条"90 秒还没下完就放弃剩余页"—— 走代理时 40 页的章根本下不完，
   *   第 30 页往后就永远是裂的（用户看到的"只加载前几页，后面加载失败"）。
   *   现在改成：整章不限时；单页最多试 3 次（带退避），失败的页最后**再串行补一遍**
   *   （并发打图床容易被限速，缓一拍往往就过了）。
   */
  private static async warm(dir: string, urls: Array<string>,
    pathWord: string = '', chapterUuid: string = '', key: string = ''): Promise<Array<string>> {
    Mhg.ensureDir(dir);
    const total: number = urls.length;
    let next: number = 0;
    const failed: Array<number> = [];
    const worker = async (): Promise<void> => {
      while (true) {
        const i: number = next;
        next++;
        if (i >= total) {
          return;
        }
        const file: string = `${dir}/${i}.jpg`;
        if (Mhg.fileOk(file)) {
          continue;
        }
        if (urls[i].length === 0) {
          // 空地址：不下载（`repair()` 会翻页定位补上）
          continue;
        }
        let ok: boolean = false;
        for (let t = 0; t < 3 && !ok; t++) {
          if (t > 0) {
            await Mhg.sleep(250 * t);
          }
          const r: HttpResult = await Http.download(urls[i], file, Mhg.imgHeaders());
          ok = r.ok && Mhg.fileOk(file);
          if (!ok) {
            Logger.w(TAG, `第 ${i + 1}/${total} 页落盘失败（第 ${t + 1} 次）：${r.err}`);
          }
        }
        if (!ok) {
          failed.push(i);
        }
      }
    };
    // 4 路并发：通道复用后单页只发一个 GET，4 路约等于浏览器一个标签页的并发
    const lanes: number = total < 4 ? (total > 0 ? total : 1) : 4;
    const jobs: Array<Promise<void>> = [];
    for (let k = 0; k < lanes; k++) {
      jobs.push(worker());
    }
    await Promise.all(jobs);
    // 第二轮：串行慢补（并发限速/偶发 5xx 基本都能在这一轮过掉）
    for (let k = 0; k < failed.length; k++) {
      const i: number = failed[k];
      const file: string = `${dir}/${i}.jpg`;
      if (Mhg.fileOk(file)) {
        continue;
      }
      await Mhg.sleep(500);
      const r: HttpResult = await Http.download(urls[i], file, Mhg.imgHeaders());
      if (!r.ok) {
        Logger.w(TAG, `慢补第 ${i + 1}/${total} 页仍失败：${r.err}`);
      }
    }
    Mhg.writeMeta(dir, total);
    /*
     * ★ "大部分页下来了、少数页一直失败" ⇒ 不像网络问题，更像**地址推算错**：
     *   长章节中途换了图床目录 / 换了命名段时就是这个形状（前几页能看、后面全裂）。
     *   这时让后台逐页定位去修 —— 判定条件是"缺页占比 < 20%"，网络整体挂掉时
     *   缺页率接近 100%，不会误触发（那会把四十次网页翻页全跑一遍）。
     */
    if (pathWord.length > 0 && key.length > 0) {
      const missing: number = total - Mhg.localOf(dir, total).length;
      if (missing > 0 && missing * 5 < total) {
        Logger.w(TAG, `后台补齐后仍缺 ${missing}/${total} 页，判定地址部分失效，转逐页定位`);
        Mhg.startRepair(pathWord, chapterUuid, dir, urls, key);
      }
    }
    const out: Array<string> = [];
    for (let i = 0; i < total; i++) {
      out.push(`${dir}/${i}.jpg`);
    }
    return out;
  }

  /** 起一个后台补齐任务（同一话只跑一个） */
  private static startWarm(dir: string, urls: Array<string>, key: string,
    pathWord: string = '', chapterUuid: string = ''): void {
    if (Mhg.inflight.has(key)) {
      return;
    }
    const p: Promise<void> = Mhg.warm(dir, urls, pathWord, chapterUuid, key).then(() => {
      Mhg.inflight.delete(key);
    }).catch(() => {
      Mhg.inflight.delete(key);
    });
    Mhg.inflight.set(key, p);
  }

  /**
   * 读 `meta.json` 里的有效页数（顺带做旧版本自愈）。
   *
   * `v < 2 && n <= 1` 是旧版本留下的残废缓存（那时拿不到第 2 页就整话写 1 页），
   * 直接删目录重抓；`v` 缺失但多页的可信（当时能拼出多页说明步长算对了），补写版本号。
   */
  private static metaN(dir: string): number {
    try {
      if (!fileIo.accessSync(dir)) {
        return 0;
      }
      const meta: string = `${dir}/meta.json`;
      if (!fileIo.accessSync(meta)) {
        return 0;
      }
      const env: ESObject | undefined = parse(Mhg.readText(meta));
      const n: number = int(field(env, 'n'));
      const v: number = int(field(env, 'v'));
      const cid: string = str(field(env, 'cid'));
      if (n <= 0) {
        return 0;
      }
      // ★ 旧版本缓存一律作废重抓：v=1 的单页残废、v=2 的串台污染都可能在这里。
      //   目录路径就是 `<root>/<作品号>/<章节号>`，顺手核一下 cid 对不对得上。
      const parts: Array<string> = dir.split('/');
      const expectCid: string = parts.length >= 2 ? parts[parts.length - 2] : '';
      if (v < Mhg.CACHE_VER
        || (cid.length > 0 && expectCid.length > 0 && cid !== expectCid)) {
        Logger.i(TAG, `旧版/串台缓存不可信（v=${v} cid=${cid} 期望=${expectCid}），清掉重抓：${dir}`);
        Mhg.deleteDir(dir);
        return 0;
      }
      return n;
    } catch (err) {
      return 0;
    }
  }

  /**
   * 这一话的远程页地址：先看内存，再看磁盘 `urls.txt`（一行一个）。
   *
   * ★ 用纯文本而不是 JSON 数组：解析器是自写的（只认对象/字段），
   *   为一份"字符串列表"再造一套数组解析不值得，换行分隔足够且更好读。
   */
  private static urlsOf(dir: string, key: string): Array<string> {
    const mem: Array<string> | undefined = Mhg.remote.get(key);
    if (mem !== undefined && mem.length > 0) {
      return mem;
    }
    const out: Array<string> = [];
    try {
      const f: string = `${dir}/urls.txt`;
      if (!fileIo.accessSync(f)) {
        return out;
      }
      const lines: Array<string> = Mhg.readText(f).split('\n');
      for (let i = 0; i < lines.length; i++) {
        const s: string = lines[i].trim();
        // 末尾换行会split出一个空串：跳过它，但**保留中间的 `~` 占位**（见 writeUrls）
        if (s.length === 0) {
          continue;
        }
        out.push(s.indexOf('http') === 0 ? s : '');
      }
      if (out.length > 0) {
        Mhg.remote.set(key, out);
      }
    } catch (err) {
      return [];
    }
    return out;
  }

  private static writeUrls(dir: string, urls: Array<string>): void {
    if (urls.length === 0) {
      return;
    }
    Mhg.ensureDir(dir);
    let text: string = '';
    for (let i = 0; i < urls.length; i++) {
      // ★ 空地址写成占位符（`~`），**保留行号**：第 N 行永远是第 N 页。
      //   直接跳过空行会让后面的页整体前移，`fetchOne(index)` 就全错位了。
      text += `${urls[i].length > 0 ? urls[i] : '~'}\n`;
    }
    Mhg.writeText(`${dir}/urls.txt`, text);
  }

  // ------------------------------------------------------------------ 生命周期

  /**
   * 清空其他图源的本地图片缓存（设置页的手动兜底）。
   *
   * 自动自愈已经会清掉"旧版单页缓存"，但真机上难免还有别的脏数据
   * （下载一半、图床返回了错误页被当成 jpg…）。给一个一键清空的口子，
   * 比让用户猜"到底是哪一话坏了"强。
   *
   * @returns 删掉的章节目录数
   */
  static clearCache(): number {
    const root: string = Mhg.root();
    let n: number = 0;
    if (root.length === 0) {
      return n;
    }
    try {
      const comics: Array<string> = fileIo.listFileSync(root);
      for (let i = 0; i < comics.length; i++) {
        const cdir: string = `${root}/${comics[i]}`;
        try {
          const chapters: Array<string> = fileIo.listFileSync(cdir);
          for (let j = 0; j < chapters.length; j++) {
            Mhg.deleteDir(`${cdir}/${chapters[j]}`);
            n++;
          }
        } catch (err) {
          // 单个作品目录读不了就跳过
        }
      }
    } catch (err) {
      Logger.w(TAG, `清空图片缓存失败：${Logger.errText(err as ESObject)}`);
    }
    // 章节表与"章节归属"也一起丢：下次进详情页重新抓，避免还拿着旧分组
    Mhg.cache.clear();
    Mhg.owners.clear();
    Logger.i(TAG, `已清空其他图源图片缓存：${n} 话`);
    return n;
  }

  /** 启动时清一次过期缓存（超过 `KEEP_DAYS` 天没动过的章节目录） */
  static init(): void {
    const root: string = Mhg.root();
    if (root.length === 0) {
      return;
    }
    try {
      if (!fileIo.accessSync(root)) {
        return;
      }
      const now: number = Date.now();
      const limit: number = Mhg.KEEP_DAYS * 24 * 60 * 60 * 1000;
      let removed: number = 0;
      const comics: Array<string> = fileIo.listFileSync(root);
      for (let i = 0; i < comics.length; i++) {
        const cdir: string = `${root}/${comics[i]}`;
        let chapters: Array<string> = [];
        try {
          chapters = fileIo.listFileSync(cdir);
        } catch (err) {
          continue;
        }
        for (let j = 0; j < chapters.length; j++) {
          const dir: string = `${cdir}/${chapters[j]}`;
          try {
            const st: fileIo.Stat = fileIo.statSync(dir);
            /*
             * 启动时顺手做一次"旧版单页缓存"迁移：旧版本把只认出一页的章节
             * 写成了完整缓存（meta 里 n=1、没有 v），不主动清的话，这一话
             * 只有在用户点开时才靠 `readCached` 自愈 —— 但下载队列/追更扫的
             * 路径不会触发那里，索性在这里一次性清干净。
             */
            const meta: string = `${dir}/meta.json`;
            if (fileIo.accessSync(meta)) {
              const env: ESObject | undefined = parse(Mhg.readText(meta));
              const v: number = int(field(env, 'v'));
              const n: number = int(field(env, 'n'));
              if (v < Mhg.CACHE_VER && n <= 1) {
                Mhg.deleteDir(dir);
                removed++;
                continue;
              }
            }
            // fileIo 的 mtime 单位是秒
            if (now - st.mtime * 1000 > limit) {
              Mhg.deleteDir(dir);
              removed++;
            }
          } catch (err) {
            // 目录刚被删掉之类，跳过
          }
        }
      }
      if (removed > 0) {
        Logger.i(TAG, `清理过期章节缓存 ${removed} 个`);
      }
      Mhg.sweep(root);
    } catch (err) {
      Logger.w(TAG, `清理章节缓存失败：${Logger.errText(err as ESObject)}`);
    }
  }

  /**
   * 清掉"半截文件"与下载残留。
   *
   * ★ 旧版本的 `Http.download` 直接写目标文件，传到一半断掉就留下一个
   *   **有文件头、内容截断**的 `.jpg`：`fileOk`（只看体积）和 `looksImage`
   *   （只看前 12 字节）都会放行，于是那一页永远裂着、点重试也没用。
   *   新版本改成"临时文件 + 校验 + 改名"不会再产生这种文件，但**升级前**
   *   落盘的还在，这里一次性扫掉（只认 512 字节以下和 `*.part`）。
   */
  private static sweep(root: string): void {
    let n: number = 0;
    try {
      const comics: Array<string> = fileIo.listFileSync(root);
      for (let i = 0; i < comics.length; i++) {
        const cdir: string = `${root}/${comics[i]}`;
        let chapters: Array<string> = [];
        try {
          chapters = fileIo.listFileSync(cdir);
        } catch (err) {
          continue;
        }
        for (let j = 0; j < chapters.length; j++) {
          const dir: string = `${cdir}/${chapters[j]}`;
          let files: Array<string> = [];
          try {
            files = fileIo.listFileSync(dir);
          } catch (err) {
            continue;
          }
          for (let k = 0; k < files.length; k++) {
            const name: string = files[k];
            const full: string = `${dir}/${name}`;
            const part: boolean = name.endsWith('.part');
            if (!part && !name.endsWith('.jpg')) {
              continue;
            }
            try {
              const st: fileIo.Stat = fileIo.statSync(full);
              if (part || st.size < 128) {
                fileIo.unlinkSync(full);
                n++;
              }
            } catch (err) {
              // 单个文件读不了就跳过
            }
          }
        }
      }
    } catch (err) {
      Logger.w(TAG, `清理残片失败：${Logger.errText(err as ESObject)}`);
    }
    if (n > 0) {
      Logger.i(TAG, `清理下载残片 ${n} 个`);
    }
  }

  // ------------------------------------------------------------------ 工具

  private static root(): string {
    const ctx: common.UIAbilityContext | undefined =
      AppStorage.get<common.UIAbilityContext>('cmhAbilityContext');
    if (ctx === undefined) {
      return '';
    }
    return `${ctx.filesDir}/mhg`;
  }

  private static pageHeaders(): Record<string, string> {
    const h: Record<string, string> = {};
    h['User-Agent'] = UA;
    h['Referer'] = `${SITE}/`;
    h['Accept'] = 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8';
    h['Accept-Language'] = 'zh-CN,zh;q=0.9,ja;q=0.8';
    return h;
  }

  private static imgHeaders(): Record<string, string> {
    const h: Record<string, string> = {};
    h['User-Agent'] = UA;
    h['Referer'] = IMG_REFERER;
    h['Accept'] = 'image/avif,image/webp,image/apng,image/*,*/*;q=0.8';
    return h;
  }

  private static async getHtml(path: string): Promise<HttpResult> {
    return Http.get(`${SITE}${path}`, Mhg.pageHeaders());
  }

  private static head(body: string): string {
    const t: string = body.replace(new RegExp('\\s+', 'g'), ' ').trim();
    return t.length > 200 ? `${t.substring(0, 200)}…` : t;
  }

  private static failText(r: HttpResult): string {    if (r.status === 0) {
      return r.err.length > 0 ? r.err : '连不上其他图源';
    }
    if (r.status === 404) {
      return '其他图源没有这个页面（404）';
    }
    if (r.status >= 500) {
      return `其他图源服务器错误（HTTP ${r.status}）`;
    }
    return `其他图源返回 HTTP ${r.status}`;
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

  private static fileOk(path: string): boolean {
    try {
      if (!fileIo.accessSync(path)) {
        return false;
      }
      const st: fileIo.Stat = fileIo.statSync(path);
      return st.size > 64;
    } catch (err) {
      return false;
    }
  }

  private static readText(path: string): string {
    let f: fileIo.File | undefined = undefined;
    try {
      f = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
      const st: fileIo.Stat = fileIo.statSync(path);
      const buf: ArrayBuffer = new ArrayBuffer(st.size);
      const got: number = fileIo.readSync(f.fd, buf);
      const bytes: Uint8Array = new Uint8Array(buf, 0, got > 0 ? got : 0);
      return util.TextDecoder.create('utf-8').decodeToString(bytes);
    } catch (err) {
      return '';
    } finally {
      if (f !== undefined) {
        try {
          fileIo.closeSync(f);
        } catch (e) {
        }
      }
    }
  }

  private static writeText(path: string, text: string): void {
    let f: fileIo.File | undefined = undefined;
    try {
      f = fileIo.openSync(path, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE
        | fileIo.OpenMode.TRUNC);
      fileIo.writeSync(f.fd, text);
    } catch (err) {
      Logger.w(TAG, `写文件失败 ${path}`);
    } finally {
      if (f !== undefined) {
        try {
          fileIo.closeSync(f);
        } catch (e) {
        }
      }
    }
  }

  private static deleteDir(path: string): void {
    try {
      const items: Array<string> = fileIo.listFileSync(path);
      for (let i = 0; i < items.length; i++) {
        const child: string = `${path}/${items[i]}`;
        try {
          if (fileIo.statSync(child).isDirectory()) {
            Mhg.deleteDir(child);
          } else {
            fileIo.unlinkSync(child);
          }
        } catch (err) {
        }
      }
      fileIo.rmdirSync(path);
    } catch (err) {
    }
  }

  private static sleep(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(resolve, ms);
    });
  }

  // ---- 字符串

  private static noQuery(url: string): string {
    const i: number = url.indexOf('?');
    return i >= 0 ? url.substring(0, i) : url;
  }

  private static norm(url: string): string {
    if (url.startsWith('//')) {
      return `https:${url}`;
    }
    return url;
  }

  private static attrOf(tag: string, name: string): string {
    const dq: string = Mhg.first(tag, `${name}="([^"]*)"`);
    if (dq.length > 0) {
      return dq;
    }
    // 个别模板用单引号
    return Mhg.first(tag, `${name}='([^']*)'`);
  }

  private static first(text: string, pattern: string): string {
    const m: RegExpExecArray | null = new RegExp(pattern).exec(text);
    return m !== null && m.length > 1 ? m[1] : '';
  }

  private static stripTags(html: string): string {
    return html.replace(new RegExp('<[^>]*>', 'g'), ' ');
  }

  private static fit(text: string): string {
    return text.replace(new RegExp('[\\s\\u00a0]+', 'g'), ' ').trim();
  }

  private static decode(text: string): string {
    let s: string = text;
    s = s.replace(new RegExp('&nbsp;', 'g'), ' ');
    s = s.replace(new RegExp('&amp;', 'g'), '&');
    s = s.replace(new RegExp('&lt;', 'g'), '<');
    s = s.replace(new RegExp('&gt;', 'g'), '>');
    s = s.replace(new RegExp('&quot;', 'g'), '"');
    s = s.replace(new RegExp('&#39;', 'g'), "'");
    s = s.replace(new RegExp('&hellip;', 'g'), '…');
    s = s.replace(new RegExp('&mdash;', 'g'), '—');
    return s;
  }
}
