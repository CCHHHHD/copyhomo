import { common, ConfigurationConstant } from '@kit.AbilityKit';
import { connection } from '@kit.NetworkKit';
import { Prefs } from '../common/Prefs';
import { Logger } from '../common/Logger';
import { Http } from '../common/Http';
import { parse, str, int, arr, field } from '../common/Json';
import { MaterialTier } from '../common/SystemMaterial';
import { ContentFilter } from '../logic/ContentFilter';

const TAG: string = 'Store';

/**
 * 应用设置。
 *
 * 落盘走 `Prefs`（preferences），响应式走 AppStorage ——
 * **不要用 PersistentStorage**：同机实测它写能落盘、冷启动读不回来
 * （开机 `persistProp(KEY, 默认值)` 会把默认值覆盖写回磁盘）。
 */
export class AppSettings {
  /** 0 跟随系统 / 1 浅色 / 2 深色 */
  static readonly KEY_THEME: string = 'themeMode';
  /** 材质档位，值域见 `MaterialTier` */
  static readonly KEY_TIER: string = SystemMaterialKey();
  /** 0 竖排滚动 / 1 左滑翻页 / 2 右滑翻页（顶栏按钮三态循环，设置页同一枚举） */
  static readonly KEY_READER_MODE: string = 'readerMode';
  /** 图片间距（vp） */
  static readonly KEY_READER_GAP: string = 'readerGap';
  /**
   * 横屏双页：第一页前插入一张空白占位页（再点一次取消）。
   *
   * 用途：部分汉化组在开头多插一页（封面/声明），会让后面所有跨页图的奇偶
   * 配对整体错位 —— 本该是一张跨页的图被劈到两个跨页里。插一张空白页把配对
   * 拨回来，图就不裂了。属于"阅读版式"设置，落盘记住。
   */
  static readonly KEY_BLANK_HEAD: string = 'readerBlankHead';
  /** 横屏双页：拟真书脊阴影（关掉 = 两页之间干净无阴影） */
  static readonly KEY_SPINE_SHADOW: string = 'readerSpineShadow';
  /** 图片清晰度后缀（'' = 用站点原样） */
  static readonly KEY_QUALITY: string = 'imageQuality';
  /** 内容过滤阈值：2=标准（挡裸露級/情色級），1=严格（连擦邊級也挡） */
  static readonly KEY_FILTER_LEVEL: string = 'filterLevel';
  /**
   * 网络代理，`host:port`；空串 = 直连。
   *
   * 它不是"高级选项"，是**评论功能的必要开关**：评论接口只在 `api.mangacopy.com`
   * 上有，而该主机在部分网络（尤其是模拟器的 QEMU/SLIRP 路径）会在 TCP 建连后
   * 立刻被 RST（netstack 记 `osErr:104` / `code 2300999`，TLS 根本没开始）。
   * 宿主机直连同样可达，所以这是**本机网络路径**问题，不是站点封禁。
   */
  static readonly KEY_PROXY: string = 'httpProxy';
  /** 日志记录开关（默认关） */
  static readonly KEY_LOG: string = 'logEnabled';
  /** 界面模式：0 自动（按窗口宽度判定）/ 1 手机 / 2 平板（见 `common/DeviceForm`） */
  static readonly KEY_DISPLAY_MODE: string = 'displayMode';

  static readonly THEME_SYSTEM: number = 0;
  static readonly THEME_LIGHT: number = 1;
  static readonly THEME_DARK: number = 2;

  static init(): void {
    AppStorage.setOrCreate<number>(AppSettings.KEY_THEME, Prefs.getNumber(AppSettings.KEY_THEME, 0));
    AppStorage.setOrCreate<number>(AppSettings.KEY_TIER,
      Prefs.getNumber(AppSettings.KEY_TIER, MaterialTier.AUTO as number));
    AppStorage.setOrCreate<number>(AppSettings.KEY_READER_MODE, Prefs.getNumber(AppSettings.KEY_READER_MODE, 0));
    AppStorage.setOrCreate<number>(AppSettings.KEY_READER_GAP, Prefs.getNumber(AppSettings.KEY_READER_GAP, 8));
    AppStorage.setOrCreate<string>(AppSettings.KEY_QUALITY, Prefs.getString(AppSettings.KEY_QUALITY, ''));
    AppStorage.setOrCreate<number>(AppSettings.KEY_DISPLAY_MODE, Prefs.getNumber(AppSettings.KEY_DISPLAY_MODE, 0));
    AppStorage.setOrCreate<string>(AppSettings.KEY_PROXY, Prefs.getString(AppSettings.KEY_PROXY, ''));
    // 代理要在任何一次请求之前生效
    AppSettings.applyProxy();
    // 应用内留空时跟随系统代理（异步）：用户"开了代理"多半开在系统里，
    // 而图片是系统图片加载器取的，只有应用级代理能影响它
    AppSettings.followSystemProxy();
    // 内容过滤要先于任何一次列表请求就绪（它决定了首页/搜索/榜单里哪些条目根本不会上屏）
    const filterLevel: number = Prefs.getNumber(AppSettings.KEY_FILTER_LEVEL, ContentFilter.LEVEL_STANDARD);
    AppStorage.setOrCreate<number>(AppSettings.KEY_FILTER_LEVEL, filterLevel);
    ContentFilter.init(filterLevel);
    Logger.i(TAG, `设置已载入：主题=${Prefs.getNumber(AppSettings.KEY_THEME, 0)} `
      + `材质=${Prefs.getNumber(AppSettings.KEY_TIER, 0)} 阅读=${Prefs.getNumber(AppSettings.KEY_READER_MODE, 0)} `
      + `内容过滤=${filterLevel} 代理=${Http.proxyHost.length === 0 ? '直连' : `${Http.proxyHost}:${Http.proxyPort}`}`);
  }

  /** 内容过滤阈值（见 `ContentFilter.LEVEL_*`） */
  static filterLevel(): number {
    return AppStorage.get<number>(AppSettings.KEY_FILTER_LEVEL) ?? ContentFilter.LEVEL_STANDARD;
  }

  static setFilterLevel(level: number): void {
    AppStorage.setOrCreate<number>(AppSettings.KEY_FILTER_LEVEL, level);
    Prefs.putNumber(AppSettings.KEY_FILTER_LEVEL, level);
    ContentFilter.setLevel(level);
  }

  static theme(): number {
    return AppStorage.get<number>(AppSettings.KEY_THEME) ?? 0;
  }

  static setTheme(mode: number): void {
    AppStorage.setOrCreate<number>(AppSettings.KEY_THEME, mode);
    Prefs.putNumber(AppSettings.KEY_THEME, mode);
  }

  /**
   * 把已保存的主题落到系统配色模式上。
   *
   * ★ 启动时必须调用一次。`setColorMode` **不是持久化设置**，它只作用于当前进程：
   *   少了这一次调用，用户选了"深色"、重启后界面又回到浅色 ——
   *   而 `Prefs` 里 `themeMode=2` 明明是对的（日志 `设置已载入：主题=2` 也是对的），
   *   现象很像"设置没保存"，排查起来很绕。
   *
   *   主题档位 → 配色模式的映射只此一份，设置页与启动路径共用，避免两处漂移。
   */
  static applyThemeColorMode(appCtx: common.ApplicationContext): void {
    const mode: number = AppSettings.theme();
    const cm: ConfigurationConstant.ColorMode = mode === AppSettings.THEME_LIGHT
      ? ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT
      : (mode === AppSettings.THEME_DARK
        ? ConfigurationConstant.ColorMode.COLOR_MODE_DARK
        : ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    appCtx.setColorMode(cm);
  }

  static tier(): MaterialTier {
    const v: number = AppStorage.get<number>(AppSettings.KEY_TIER) ?? 0;
    return v as MaterialTier;
  }

  static setTier(t: MaterialTier): void {
    AppStorage.setOrCreate<number>(AppSettings.KEY_TIER, t as number);
    Prefs.putNumber(AppSettings.KEY_TIER, t as number);
  }

  static readerMode(): number {
    return AppStorage.get<number>(AppSettings.KEY_READER_MODE) ?? 0;
  }

  static setReaderMode(m: number): void {
    AppStorage.setOrCreate<number>(AppSettings.KEY_READER_MODE, m);
    Prefs.putNumber(AppSettings.KEY_READER_MODE, m);
  }


  static readerGap(): number {
    return AppStorage.get<number>(AppSettings.KEY_READER_GAP) ?? 8;
  }

  static setReaderGap(g: number): void {
    AppStorage.setOrCreate<number>(AppSettings.KEY_READER_GAP, g);
    Prefs.putNumber(AppSettings.KEY_READER_GAP, g);
  }

  /** 横屏双页：首页前是否插入空白占位页（见 KEY_BLANK_HEAD） */
  static blankHead(): boolean {
    return Prefs.getBool(AppSettings.KEY_BLANK_HEAD, false);
  }

  static setBlankHead(on: boolean): void {
    Prefs.putBool(AppSettings.KEY_BLANK_HEAD, on);
  }

  /**
   * 横屏双页：是否显示拟真书脊阴影。
   *
   * ★ 默认**关**：一图跨两页的拼图在双页模式下最需要"两页无缝贴合"，
   *   而任何中缝阴影都会把那幅画从中间切开。想要装订感时用阅读页的「眼睛」打开。
   */
  static spineShadow(): boolean {
    return Prefs.getBool(AppSettings.KEY_SPINE_SHADOW, false);
  }

  static setSpineShadow(on: boolean): void {
    Prefs.putBool(AppSettings.KEY_SPINE_SHADOW, on);
  }


  static quality(): string {
    return AppStorage.get<string>(AppSettings.KEY_QUALITY) ?? '';
  }
  static setQuality(q: string): void {
    AppStorage.setOrCreate<string>(AppSettings.KEY_QUALITY, q);
    Prefs.putString(AppSettings.KEY_QUALITY, q);
  }

  /** 界面模式（0 自动 / 1 手机 / 2 平板；取值见 `common/DeviceForm.DisplayMode`） */
  static displayMode(): number {
    return AppStorage.get<number>(AppSettings.KEY_DISPLAY_MODE) ?? 0;
  }

  static setDisplayMode(m: number): void {
    AppStorage.setOrCreate<number>(AppSettings.KEY_DISPLAY_MODE, m);
    Prefs.putNumber(AppSettings.KEY_DISPLAY_MODE, m);
  }

  /**
   * 日志记录开关（默认**关**）。
   * 关闭时 Logger 零采集（不维护内存缓冲、不落盘、不跑 flush）—— 见 `Logger.setEnabled`。
   */
  static logEnabled(): boolean {
    return Prefs.getBool(AppSettings.KEY_LOG, false);
  }

  static setLogEnabled(on: boolean): void {
    Prefs.putBool(AppSettings.KEY_LOG, on);
    Logger.setEnabled(on);
  }

  /** 当前代理原文（'' = 直连） */
  static proxy(): string {
    return AppStorage.get<string>(AppSettings.KEY_PROXY) ?? '';
  }

  /**
   * 保存并立即生效。
   *
   * 接受 `host:port`、`host`（补 7890）、`http://host:port`、结尾斜杠等写法，
   * 免得用户填错一个字符就以为功能坏了。返回归一化后的值，便于回显。
   */
  static setProxy(raw: string): string {
    const norm: string = AppSettings.normalizeProxy(raw);
    AppStorage.setOrCreate<string>(AppSettings.KEY_PROXY, norm);
    Prefs.putString(AppSettings.KEY_PROXY, norm);
    AppSettings.applyProxy();
    if (norm.length === 0) {
      // 清空 = 交给系统代理（若系统也没配就是直连），而不是硬直连
      AppSettings.followSystemProxy();
    }
    Logger.i(TAG, `代理已设置：${norm.length === 0 ? '直连' : norm}`);
    return norm;
  }

  /** 把用户随手写的代理地址收敛成 `host:port` */
  static normalizeProxy(raw: string): string {
    let s: string = raw.trim();
    if (s.startsWith('http://')) {
      s = s.substring(7);
    } else if (s.startsWith('https://')) {
      s = s.substring(8);
    }
    while (s.endsWith('/')) {
      s = s.substring(0, s.length - 1);
    }
    if (s.length === 0) {
      return '';
    }
    return s.indexOf(':') < 0 ? `${s}:7890` : s;
  }

  /** 只认十进制端口，避免把 `Number(...)`/`parseInt` 的宽松解析带进配置 */
  private static parsePort(s: string): number {
    if (s.length === 0) {
      return 0;
    }
    let v: number = 0;
    for (let i = 0; i < s.length; i++) {
      const d: number = s.charCodeAt(i) - 48;
      if (d < 0 || d > 9) {
        return 0;
      }
      v = v * 10 + d;
      if (v > 65535) {
        return 0;
      }
    }
    return v;
  }

  /**
   * 把设置落到 `Http` 上；App 内所有请求共用这一份代理。
   *
   * ★ 还要再下发一份**应用级代理**给系统网络栈，原因（真机实测）：
   *   `Http` 里的代理是**逐请求**的（`opts.usingProxy`），只影响我们自己发起的
   *   API 调用；**漫画图片不是我们发的** —— 它是 ArkUI `Image` 组件交给系统
   *   图片加载器去取的，那条路根本不看 `Http.proxyHost`。
   *   后果就是"代理明明开了，列表/详情秒开，图却一直转圈甚至超时"：
   *   宿主机探针实测同一张图 `https://sh.mangafunb.fun/…jpg.h1500x.webp`
   *   直连 160s 读超时、0 字节；走 `127.0.0.1:7890` 1.0s 拿满 296KB。
   *   `connection.setAppHttpProxy` 是应用级配置，图片加载器与 API 走的是同一份。
   */
  static applyProxy(): void {
    const v: string = AppSettings.proxy();
    const cut: number = v.lastIndexOf(':');
    const host: string = cut > 0 ? v.substring(0, cut) : '';
    const port: number = cut > 0 ? AppSettings.parsePort(v.substring(cut + 1)) : 0;
    if (host.length === 0 || port === 0) {
      Http.proxyHost = '';
      Http.proxyPort = 0;
      AppSettings.pushAppProxy('', 0);
      return;
    }
    Http.proxyHost = host;
    Http.proxyPort = port;
    AppSettings.pushAppProxy(host, port);
  }

  /** 应用内留空时跟随到的系统代理（`host:port`；'' = 系统也没配代理） */
  private static followedProxy: string = '';

  /**
   * 应用内没配代理时，跟随系统（WLAN / 全局）代理。异步、失败只记日志。
   *
   * ★ 为什么必须做：用户说"我明明开了代理"，开的通常是**系统代理**；而 App 内
   *   这一栏留空时，我们（以及系统图片加载器）先前都是**直连**。真机实测：
   *   直连时 52 页一章的第 1 页 40 秒仍停在"正在加载图片…"，走代理后同样冷读
   *   一章首图 1.0–2.7s。列表与 API 看着都正常（`api.2024manga.com` 本来能直连），
   *   于是现象只剩下"图很慢甚至出不来"。
   * 应用内显式填了代理就以应用内为准（可以强制指定，或临时绕开系统代理）。
   */
  static followSystemProxy(): void {
    if (AppSettings.proxy().length > 0) {
      return;
    }
    AppSettings.probeSystemProxy();
  }

  private static async probeSystemProxy(): Promise<void> {
    try {
      const p: connection.HttpProxy = await connection.getDefaultHttpProxy();
      const host: string = p.host === undefined ? '' : p.host;
      const port: number = p.port === undefined ? 0 : p.port;
      if (host.length === 0 || port <= 0) {
        AppSettings.followedProxy = '';
        Logger.i(TAG, '系统代理未配置，维持直连');
        return;
      }
      AppSettings.followedProxy = `${host}:${port}`;
      Http.proxyHost = host;
      Http.proxyPort = port;
      AppSettings.pushAppProxy(host, port);
      Logger.i(TAG, `跟随系统代理：${host}:${port}`);
    } catch (err) {
      const e: Error = err as Error;
      Logger.w(TAG, `读取系统代理失败：${e !== undefined ? e.message : String(err)}`);
    }
  }

  /** 当前真正生效的代理，供设置页回显（说清是谁在生效，别让用户以为配了没生效） */
  static effectiveProxyText(): string {
    const app: string = AppSettings.proxy();
    if (app.length > 0) {
      return `应用内设置 ${app}`;
    }
    if (AppSettings.followedProxy.length > 0) {
      return `跟随系统 ${AppSettings.followedProxy}`;
    }
    return '直连（系统与应用内都没设代理）';
  }

  /** 最近一次下发给系统网络栈的代理，避免每次进设置页都重复调用 */
  private static appProxyPushed: string = '';

  /**
   * 下发应用级代理。空 `host` = 恢复直连。
   * 失败只记日志：老 SDK / 受限设备上没有这个能力，不能因此让设置页崩掉。
   */
  private static pushAppProxy(host: string, port: number): void {
    const key: string = host.length === 0 || port === 0 ? '' : `${host}:${port}`;
    if (key === AppSettings.appProxyPushed) {
      return;
    }
    try {
      const p: connection.HttpProxy = { host: host, port: port, exclusionList: [] };
      connection.setAppHttpProxy(p);
      AppSettings.appProxyPushed = key;
      Logger.i(TAG, `应用级代理已下发：${key.length === 0 ? '直连' : key}`);
    } catch (err) {
      const e: Error = err as Error;
      Logger.w(TAG, `应用级代理下发失败：${e !== undefined ? e.message : String(err)}`);
    }
  }
}

/** 与 `SystemMaterial.KEY_TIER` 保持同一个键（避免 AppStorage 里出现两份材质档位） */
function SystemMaterialKey(): string {
  return 'materialTier';
}

// -------------------------------------------------------------------- 搜索历史

/** 搜索历史（本机，最多 30 条，去重后最新的在前） */
export class SearchHistory {
  private static readonly KEY: string = 'searchHistory';
  private static readonly MAX: number = 30;
  static readonly APP_KEY: string = 'searchHistoryList';
  private static items: Array<string> = [];

  static init(): void {
    SearchHistory.items = SearchHistory.load();
    AppStorage.setOrCreate<number>(SearchHistory.APP_KEY, SearchHistory.items.length);
  }

  static list(): Array<string> {
    return SearchHistory.items;
  }

  static add(q: string): void {
    const k: string = q.trim();
    if (k.length === 0) {
      return;
    }
    const idx: number = SearchHistory.items.indexOf(k);
    if (idx >= 0) {
      SearchHistory.items.splice(idx, 1);
    }
    SearchHistory.items.unshift(k);
    while (SearchHistory.items.length > SearchHistory.MAX) {
      SearchHistory.items.pop();
    }
    SearchHistory.save();
  }

  static clear(): void {
    SearchHistory.items = [];
    SearchHistory.save();
  }

  private static load(): Array<string> {
    const raw: string = Prefs.getString(SearchHistory.KEY, '');
    if (raw.length === 0) {
      return [];
    }
    const v: ESObject | undefined = parse(raw);
    const a: Array<ESObject> = arr(v);
    const out: Array<string> = [];
    for (let i = 0; i < a.length; i++) {
      const s: string = str(a[i]);
      if (s.length > 0) {
        out.push(s);
      }
    }
    return out;
  }

  private static save(): void {
    Prefs.putString(SearchHistory.KEY, JSON.stringify(SearchHistory.items));
    // 用长度当"版本号"触发 UI 刷新：数组本身不是可观测对象
    AppStorage.setOrCreate<number>(SearchHistory.APP_KEY, SearchHistory.items.length);
  }
}

// -------------------------------------------------------------------- 本地书架

/** 一条本地阅读记录 */
export class LocalRecord {
  pathWord: string = '';
  name: string = '';
  cover: string = '';
  /** 作者（收藏时从详情页写入；空白表示未记录 —— 界面会显示"佚名"） */
  author: string = '';
  chapterUuid: string = '';
  chapterName: string = '';
  /** 已读到第几页（1-based） */
  page: number = 1;
  updatedAt: number = 0;

  static from(v: ESObject): LocalRecord {
    const r: LocalRecord = new LocalRecord();
    r.pathWord = str(field(v, 'pathWord'));
    r.name = str(field(v, 'name'));
    r.cover = str(field(v, 'cover'));
    r.author = str(field(v, 'author'));
    r.chapterUuid = str(field(v, 'chapterUuid'));
    r.chapterName = str(field(v, 'chapterName'));
    r.page = int(field(v, 'page'), 1);
    r.updatedAt = int(field(v, 'updatedAt'));
    return r;
  }
}

/**
 * 本地阅读历史与本地订阅。
 *
 * 站点有云端历史/订阅接口，但**没登录时它们全部 401**；
 * 而且用户可能永远不登录。所以本地一份是必需的，不是缓存。
 */
export class LocalLibrary {
  private static readonly KEY_HISTORY: string = 'localHistory';
  private static readonly KEY_COLLECT: string = 'localCollect';
  /**
   * ★ 阅读进度**单独一张表**。
   *
   * 旧版把"读到哪一话第几页"直接塞在 `localHistory` 记录里，于是
   * "清除历史"会把所有人的阅读进度一起抹掉 —— 那是不可恢复的数据丢失。
   * 历史只是"最近看过哪些书"的列表，进度是用户真正的资产，两者必须分开。
   */
  private static readonly KEY_PROGRESS: string = 'localProgress';
  private static readonly MAX_HISTORY: number = 200;
  static readonly APP_HISTORY: string = 'localHistoryVersion';
  static readonly APP_COLLECT: string = 'localCollectVersion';

  private static history: Array<LocalRecord> = [];
  private static collect: Array<LocalRecord> = [];
  private static progress: Array<LocalRecord> = [];

  static init(): void {
    LocalLibrary.history = LocalLibrary.purge(LocalLibrary.decode(Prefs.getString(LocalLibrary.KEY_HISTORY, '')));
    LocalLibrary.collect = LocalLibrary.purge(LocalLibrary.decode(Prefs.getString(LocalLibrary.KEY_COLLECT, '')));
    LocalLibrary.progress = LocalLibrary.purge(LocalLibrary.decode(Prefs.getString(LocalLibrary.KEY_PROGRESS, '')));
    /*
     * 老用户迁移：以前进度只在 history 里。第一次升级到这张新表时，
     * 把历史里的进度（话次/页码）复制过来 —— 只做一次，之后两者互不干扰。
     */
    if (LocalLibrary.progress.length === 0 && LocalLibrary.history.length > 0) {
      for (let i = 0; i < LocalLibrary.history.length; i++) {
        const h: LocalRecord = LocalLibrary.history[i];
        if (h.chapterUuid.length === 0 && h.page <= 1) {
          continue;
        }
        LocalLibrary.progress.push(LocalLibrary.clone(h));
      }
      if (LocalLibrary.progress.length > 0) {
        LocalLibrary.saveProgress();
        Logger.i(TAG, `阅读进度已从旧历史迁移 ${LocalLibrary.progress.length} 条`);
      }
    }
    // 直接写回：不然每次冷启动都要重新清一遍（记录本身留在磁盘上没有意义）
    Prefs.putString(LocalLibrary.KEY_HISTORY, JSON.stringify(LocalLibrary.history));
    Prefs.putString(LocalLibrary.KEY_COLLECT, JSON.stringify(LocalLibrary.collect));
    LocalLibrary.bump();
    Logger.i(TAG, `本地书架：历史 ${LocalLibrary.history.length} 条，订阅 ${LocalLibrary.collect.length} 条，进度 ${LocalLibrary.progress.length} 条`);
  }

  /** 深拷贝一条记录：历史与进度必须是两个对象，不能共享引用 */
  private static clone(r: LocalRecord): LocalRecord {
    const out: LocalRecord = new LocalRecord();
    out.pathWord = r.pathWord;
    out.name = r.name;
    out.cover = r.cover;
    out.author = r.author;
    out.chapterUuid = r.chapterUuid;
    out.chapterName = r.chapterName;
    out.page = r.page;
    out.updatedAt = r.updatedAt;
    return out;
  }

  /**
   * 清掉本地书架里的成人条目。
   *
   * 本地记录只有 `pathWord` / `name` / `cover`，没有站点分级 —— 但**清数据是不可逆操作**，
   * 所以判据只留"已记录的成人 path_word"（详情页确认过并落盘）这一条**硬信号**。
   * ★ 不再用标题词表：它是子串匹配的猜测，用于"永久删除"太危险 ——
   *   实例：「楠木同学高中出道失败了」的"高中出道"含子串"中出"，会被误删。
   */
  private static purge(list: Array<LocalRecord>): Array<LocalRecord> {
    const out: Array<LocalRecord> = [];
    for (let i = 0; i < list.length; i++) {
      const r: LocalRecord = list[i];
      if (ContentFilter.isBlocked(r.pathWord)) {
        Logger.i(TAG, `本地书架移除成人条目：${r.name}`);
        continue;
      }
      out.push(r);
    }
    return out;
  }

  // ---------------------------------------------------------- 历史

  static historyList(): Array<LocalRecord> {
    return LocalLibrary.history;
  }

  /** 记录/更新一条阅读进度（同一部漫画只留最新一条） */
  static recordRead(pathWord: string, name: string, cover: string,
    chapterUuid: string, chapterName: string, page: number): void {
    if (pathWord.length === 0) {
      return;
    }
    const idx: number = LocalLibrary.indexOf(LocalLibrary.history, pathWord);
    let r: LocalRecord;
    if (idx >= 0) {
      r = LocalLibrary.history[idx];
      LocalLibrary.history.splice(idx, 1);
    } else {
      r = new LocalRecord();
      r.pathWord = pathWord;
    }
    r.name = name.length > 0 ? name : r.name;
    r.cover = cover.length > 0 ? cover : r.cover;
    r.chapterUuid = chapterUuid;
    r.chapterName = chapterName;
    r.page = page;
    r.updatedAt = Date.now();
    LocalLibrary.history.unshift(r);
    while (LocalLibrary.history.length > LocalLibrary.MAX_HISTORY) {
      LocalLibrary.history.pop();
    }
    LocalLibrary.saveHistory();
    /*
     * ★ 进度另写一份：清历史时只清上面那张表，进度不会跟着消失。
     *   这里必须用 clone，不能把 history 里的对象直接塞进 progress。
     */
    const pi: number = LocalLibrary.indexOf(LocalLibrary.progress, pathWord);
    if (pi >= 0) {
      LocalLibrary.progress.splice(pi, 1);
    }
    LocalLibrary.progress.unshift(LocalLibrary.clone(r));
    LocalLibrary.saveProgress();
  }

  static historyOf(pathWord: string): LocalRecord | undefined {
    const i: number = LocalLibrary.indexOf(LocalLibrary.history, pathWord);
    return i >= 0 ? LocalLibrary.history[i] : undefined;
  }

  /**
   * 继续阅读用的进度（与"历史列表"完全隔离）。
   * 历史被清空后，这里仍然能恢复"读到哪一话第几页"。
   */
  static progressOf(pathWord: string): LocalRecord | undefined {
    const i: number = LocalLibrary.indexOf(LocalLibrary.progress, pathWord);
    if (i >= 0) {
      return LocalLibrary.progress[i];
    }
    // 老数据兜底：迁移没赶上的极端情况仍能从历史里读到一次
    return LocalLibrary.historyOf(pathWord);
  }

  static progressList(): Array<LocalRecord> {
    return LocalLibrary.progress;
  }

  static removeHistory(pathWord: string): void {
    const i: number = LocalLibrary.indexOf(LocalLibrary.history, pathWord);
    if (i >= 0) {
      LocalLibrary.history.splice(i, 1);
      LocalLibrary.saveHistory();
    }
  }

  /**
   * 只清"最近看过哪些书"的列表，**绝不碰阅读进度**。
   * 用户点"清除历史"的意图是整理列表，不是把读了几百话的进度清零。
   */
  static clearHistory(): void {
    LocalLibrary.history = [];
    LocalLibrary.saveHistory();
    Logger.i(TAG, `已清除历史列表（阅读进度保留 ${LocalLibrary.progress.length} 条）`);
  }

  /** 真正想重置进度时才调这个；与 clearHistory 严格区分 */
  static clearProgress(): void {
    LocalLibrary.progress = [];
    LocalLibrary.saveProgress();
  }

  // ---------------------------------------------------------- 订阅

  static collectList(): Array<LocalRecord> {
    return LocalLibrary.collect;
  }

  static isCollected(pathWord: string): boolean {
    return LocalLibrary.indexOf(LocalLibrary.collect, pathWord) >= 0;
  }

  static toggleCollect(pathWord: string, name: string, cover: string, author: string): boolean {
    const i: number = LocalLibrary.indexOf(LocalLibrary.collect, pathWord);
    if (i >= 0) {
      LocalLibrary.collect.splice(i, 1);
      LocalLibrary.saveCollect();
      return false;
    }
    const r: LocalRecord = new LocalRecord();
    r.pathWord = pathWord;
    r.name = name;
    r.cover = cover;
    r.author = author;
    r.updatedAt = Date.now();
    LocalLibrary.collect.unshift(r);
    LocalLibrary.saveCollect();
    return true;
  }

  // ---------------------------------------------------------- 内部

  private static indexOf(list: Array<LocalRecord>, pathWord: string): number {
    for (let i = 0; i < list.length; i++) {
      if (list[i].pathWord === pathWord) {
        return i;
      }
    }
    return -1;
  }

  private static decode(raw: string): Array<LocalRecord> {
    if (raw.length === 0) {
      return [];
    }
    const v: ESObject | undefined = parse(raw);
    const a: Array<ESObject> = arr(v);
    const out: Array<LocalRecord> = [];
    for (let i = 0; i < a.length; i++) {
      const r: LocalRecord = LocalRecord.from(a[i]);
      if (r.pathWord.length > 0) {
        out.push(r);
      }
    }
    return out;
  }

  private static saveHistory(): void {
    Prefs.putString(LocalLibrary.KEY_HISTORY, JSON.stringify(LocalLibrary.history));
    LocalLibrary.bump();
  }

  private static saveCollect(): void {
    Prefs.putString(LocalLibrary.KEY_COLLECT, JSON.stringify(LocalLibrary.collect));
    LocalLibrary.bump();
  }

  private static saveProgress(): void {
    Prefs.putString(LocalLibrary.KEY_PROGRESS, JSON.stringify(LocalLibrary.progress));
  }

  private static bump(): void {
    AppStorage.setOrCreate<number>(LocalLibrary.APP_HISTORY, LocalLibrary.history.length);
    AppStorage.setOrCreate<number>(LocalLibrary.APP_COLLECT, LocalLibrary.collect.length);
  }
}

/**
 * 超分版的阅读进度（**独立一张表**，不混进 `LocalLibrary.history`）。
 *
 * 为什么单独存：
 * - 混进去 → 书架上的原版记录会被改名成"XX-超分"，污染原版书架；
 * - 完全不存 → "超分栏目 → 继续阅读"永远从第一页开始。
 *
 * 键是 `pathWord`（一部作品一条，与原版一样"只留最新"），值里带话次 + 页码。
 * 存的是 preferences 字符串，与网络无关 —— 离线阅读同样会写。
 */
export class SrProgress {
  private static readonly KEY: string = 'srReadProgress';
  private static list: Array<LocalRecord> = [];

  static init(): void {
    SrProgress.list = SrProgress.decode(Prefs.getString(SrProgress.KEY, ''));
  }

  static of(pathWord: string): LocalRecord | undefined {
    for (let i = 0; i < SrProgress.list.length; i++) {
      if (SrProgress.list[i].pathWord === pathWord) {
        return SrProgress.list[i];
      }
    }
    return undefined;
  }

  static record(pathWord: string, chapterUuid: string, chapterName: string, page: number): void {
    if (pathWord.length === 0 || chapterUuid.length === 0) {
      return;
    }
    let r: LocalRecord | undefined = undefined;
    for (let i = 0; i < SrProgress.list.length; i++) {
      if (SrProgress.list[i].pathWord === pathWord) {
        r = SrProgress.list[i];
        SrProgress.list.splice(i, 1);
        break;
      }
    }
    if (r === undefined) {
      r = new LocalRecord();
      r.pathWord = pathWord;
    }
    r.chapterUuid = chapterUuid;
    r.chapterName = chapterName;
    r.page = page;
    r.updatedAt = Date.now();
    SrProgress.list.unshift(r);
    while (SrProgress.list.length > 200) {
      SrProgress.list.pop();
    }
    Prefs.putString(SrProgress.KEY, JSON.stringify(SrProgress.list));
  }

  private static decode(raw: string): Array<LocalRecord> {
    if (raw.length === 0) {
      return [];
    }
    const v: ESObject | undefined = parse(raw);
    const a: Array<ESObject> = arr(v);
    const out: Array<LocalRecord> = [];
    for (let i = 0; i < a.length; i++) {
      const r: LocalRecord = LocalRecord.from(a[i]);
      if (r.pathWord.length > 0 && r.chapterUuid.length > 0) {
        out.push(r);
      }
    }
    return out;
  }
}