import { Prefs } from '../common/Prefs';

/**
 * 请求头。
 *
 * ## 实测依据（本机 curl + Node 探针，直连不走代理）
 *
 * 这五个自定义头是**缺一不可**的一组：
 * ```
 * accept: application/json
 * platform: 3
 * version: 2024.4.28
 * webp: 1
 * x-requested-with: com.manga2020.app
 * ```
 * 少了 `x-requested-with` 或 `platform` 会被网关直接判成非法客户端，
 * 表现为 503 或 `code != 200` 的**误导性文案**（不是"参数错"，而是"整份请求当无效形态"）。
 *
 * ## 两套 profile 的区别
 *
 * - **App profile（本文件 `base()`）**：读内容全部用它。已实测在
 *   `api.2024manga.com` 上 19 个端点全部 200。
 * - **Web profile（`web()`）**：桌面 Chrome/Edge UA + `platform: 2` +
 *   `source: freeSite`。**写操作（登录/收藏）可能拒收 App 指纹**
 *   （kira 记录：带 App 指纹的 POST 会被判为 App 流量并以 `code 210` 拒绝，
 *   除非 TLS/HTTP2 指纹完全一致 —— ArkTS 原生栈同样做不到）。
 *   所以写操作先用 `web()`，失败再退 `base()`。
 *
 * ## 已知不必发的头对端不生效
 *
 * 官方 App 的 `x-auth-signature` / `x-auth-timestamp` / `dt` / `deviceinfo` /
 * `pseudoid` / `umstring` —— kira 故意不发，API 照常工作（其源码注释承认签名规则未知）。
 * 本工程同样不发。
 */
export class Headers {
  /** 站点长期版本号（fumiama `strings.xml` 实体值，实测有效） */
  static readonly VERSION: string = '2024.4.28';

  /**
   * 发给**官方主机**（`api.mangacopy.com` / `api.copy4000.com`）的版本号。
   *
   * ★ 服务端**按字符串字典序**比版本：`'2024.4.28' < '3.0.0'`（首字符 `'2' < '3'`），
   *   于是日期式版本号一律被判成"旧客户端"，带 `platform: 3` 的请求直接吃
   *   `code 210 請升級到最新的APP(3.0.0)進行使用(官網地址 https://www.copy4000.com/download)!`
   *   —— 用户看到的就是这一句（"让我升级到最新客户端"）。
   *
   * 宿主机探针实测（同一账号、同一表单、同一台主机，只换 `version`）：
   * ```
   *   2024.4.28 / 2025.12.10 / 2026.1.1  → 全部被这道门拦下（"請升級到最新的APP(3.0.0)"）
   *   3.0.1                              → **过门**（响应变成风控文案，不再是"请升级"）
   * ```
   * 同一道门在**内容路由**上也能干净复现（不涉及登录，直连、`platform: 3`）：
   * ```
   *   GET /api/v3/comics?limit=1&offset=0&free_type=1
   *     version=2024.4.28 → code 210 請升級到最新的APP(3.0.0)…
   *     version=3.0.0     → code 200 total=55691
   *     version=3.0.1     → code 200 total=55691
   *   （api.copy202601.com 与 api.copy4000.com 两台结果完全一致）
   * ```
   * 与 `HotHeaders.comment()` 的注释互为印证：那道门就是"`platform` + 旧 `version`"触发的，
   * 所以评论路由**干脆两个头都不带**。
   *
   * 镜像主机（`api.2024manga.com` 等）不吃这道门，读内容仍然用 `VERSION`
   * （`2024.4.28` 实测 19 个端点全 200）—— **不要**把它一起改掉。
   */
  static readonly VERSION_OFFICIAL: string = '3.0.0';
  /** `platform=3` = 安卓 App（实测有效；`2` = 网页） */
  static readonly PLATFORM: string = '3';
  /** 自定义头里的客户端标识 */
  static readonly SOURCE: string = 'com.manga2020.app';

  static readonly UA_APP: string =
    'Mozilla/5.0 (Linux; Android 15; 23113RKC6C Build/AQ3A.240812.002; wv) AppleWebKit/537.36 '
      + '(KHTML, like Gecko) Version/4.0 Chrome/131.0.6778.200 Mobile Safari/537.36';

  static readonly UA_WEB: string =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) '
      + 'Chrome/131.0.0.0 Safari/537.36';

  /**
   * 评论接口实测有效的桌面 UA。
   *
   * 与 `UA_WEB` 刻意分开：`UA_WEB` 是给写操作（登录/收藏）用的，那套指纹是否被
   * 评论路由接受**没有实测过**；这里用的是 `research/probe/comments4.ps1`
   * 拿到 `code 200` 的那一个字符串，换 UA 就得重新验证。
   */
  static readonly UA_BROWSER: string =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) '
      + 'Chrome/148.0.0.0 Safari/537.36 Edg/148.0.0.0';

  /** 登录态（未登录为空串 —— 不要传字面量 `Token`，那会让服务端解析出一个空 token） */
  private static token: string = '';

  static setToken(t: string): void {
    Headers.token = t;
  }

  static getToken(): string {
    return Headers.token;
  }

  static isLoggedIn(): boolean {
    return Headers.token.length > 0;
  }
}

/** 内容读取用的请求头（App profile） */
export class HotHeaders {
  static base(): Record<string, string> {
    const h: Record<string, string> = {
      'accept': 'application/json',
      'platform': Headers.PLATFORM,
      'version': Headers.VERSION,
      'webp': '1',
      'x-requested-with': Headers.SOURCE,
      'user-agent': Headers.UA_APP,
      'accept-encoding': 'gzip',
      'connection': 'keep-alive'
    };
    if (Headers.isLoggedIn()) {
      h['authorization'] = `Token ${Headers.getToken()}`;
    }
    return h;
  }

  /** 写操作/登录用的最小网页 profile */
  static web(): Record<string, string> {
    const h: Record<string, string> = {
      'accept': 'application/json, text/plain, */*',
      'platform': '2',
      'version': '2025.12.10',
      'webp': '1',
      'source': 'freeSite',
      'user-agent': Headers.UA_WEB,
      'accept-encoding': 'gzip'
    };
    if (Headers.isLoggedIn()) {
      h['authorization'] = `Token ${Headers.getToken()}`;
    }
    return h;
  }

  /**
   * 官方主机用的网页 profile：与 `web()` 同形，只把 `version` 换成 `VERSION_OFFICIAL`。
   *
   * 为什么两个 profile 都要换：官方后端会用 `version` 卡"platform: 3 的旧客户端"，
   * 而 `postOfficial()` 是先网页 profile、被 210 拒了再退 App profile ——
   * 不换的话退回去那一次必然撞上门，界面上看到的就是那句误导性的"请升级到最新客户端"。
   */
  static webOfficial(): Record<string, string> {
    const h: Record<string, string> = HotHeaders.web();
    h['version'] = Headers.VERSION_OFFICIAL;
    return h;
  }

  /** 官方主机用的 App profile：同 `base()`，`version` 换 `VERSION_OFFICIAL` */
  static baseOfficial(): Record<string, string> {
    const h: Record<string, string> = HotHeaders.base();
    h['version'] = Headers.VERSION_OFFICIAL;
    return h;
  }

  /**
   * 图片请求头 —— 实测**什么头都不需要**：
   * 图床 `*.mangafunb.fun` 直连直接返回 `image/webp`，无鉴权、无 Cookie、无防盗链。
   * 这里只给一个 UA，避免某些 CDN 节点对空 UA 计异常流量。
   */
  static image(): Record<string, string> {
    return { 'user-agent': Headers.UA_APP, 'accept': 'image/*' };
  }

  /**
   * 吐槽 / 评论用的请求头（**桌面浏览器 profile，不带客户端指纹**）。
   *
   * ## 实测要点（`research/probe/comments4.ps1`、`comments5.ps1`）
   *
   * 1. **评论路由只存在于 `api.mangacopy.com`**。内容接口用的 `api.2024manga.com`
   *    对 `/api/v3/comments` 与 `/api/v3/roasts` 一律 **404**（路由根本没有）。
   * 2. **绝不能带 `platform` / `version`**：带上（连 `platform: 3` 一起）会被判成
   *    "需要升级的旧客户端"，返回 `code 210 請升級到最新的APP(3.0.0)進行使用`；
   *    不带这两个头、只留桌面浏览器那一组，同一 URL 立刻 `code 200`。
   *    这与读内容接口的规律**正好相反**（那边缺 `platform`/`version` 才被判非法）。
   * 3. 不需要登录：未登录 `roasts` 照样 `code 200`（实测 `results.total = 140`）。
   *
   * 因此这里**不要**复用 `base()` 或 `web()`。
   */
  static comment(): Record<string, string> {
    const h: Record<string, string> = {
      'accept': 'application/json, text/plain, */*',
      'accept-language': 'zh-CN,zh;q=0.9,en-US;q=0.8,en;q=0.7',
      'cache-control': 'no-cache',
      'pragma': 'no-cache',
      'sec-fetch-dest': 'empty',
      'sec-fetch-mode': 'cors',
      'sec-fetch-site': 'cross-site',
      'origin': 'https://copy4000.com',
      'referer': 'https://copy4000.com/',
      'user-agent': Headers.UA_BROWSER,
      'accept-encoding': 'gzip'
    };
    if (Headers.isLoggedIn()) {
      h['authorization'] = `Token ${Headers.getToken()}`;
    }
    return h;
  }
}

/** 登录凭据的本地存取（未加密，落在应用私有 preferences —— 与 kira 同级别） */
export class Credentials {
  private static readonly KEY_TOKEN: string = 'authToken';
  private static readonly KEY_NAME: string = 'authUser';

  /**
   * **界面必须绑这两个 AppStorage 键**（`@StorageLink`）。
   *
   * 为什么不能再让界面直接调 `Credentials.isLoggedIn()` / `Credentials.username()`：
   * `Headers.token` 是个普通静态字段，改它**不会让任何组件重绘**。
   * 旧代码靠 `@StorageProp('authVersion')` 这个计数器去顶刷新，而它**从来没在
   * `build()` 里被读过** —— 于是登录成功、token 都落盘了，界面还是游客态，
   * 用户只能杀掉进程重进（用户报的"登录后状态不刷新"就是这个）。
   * 现在把 token / 用户名本身放进 AppStorage：值一变就是一次真正的状态变更，
   * 读它的组件当场重绘，登录与退出都即时生效。
   */
  static readonly APP_TOKEN: string = 'authToken';
  static readonly APP_NAME: string = 'authUser';

  /** 把当前凭据同步进 AppStorage（三处写盘点都会调） */
  private static publish(token: string, name: string): void {
    AppStorage.setOrCreate<string>(Credentials.APP_TOKEN, token);
    AppStorage.setOrCreate<string>(Credentials.APP_NAME, name);
  }

  static load(): void {
    const t: string = Prefs.getString(Credentials.KEY_TOKEN, '');
    Headers.setToken(t);
    Credentials.publish(t, Prefs.getString(Credentials.KEY_NAME, ''));
  }

  static save(token: string, username: string): void {
    Prefs.putString(Credentials.KEY_TOKEN, token);
    Prefs.putString(Credentials.KEY_NAME, username);
    Headers.setToken(token);
    Credentials.publish(token, username);
  }

  static clear(): void {
    Prefs.putString(Credentials.KEY_TOKEN, '');
    Prefs.putString(Credentials.KEY_NAME, '');
    Headers.setToken('');
    Credentials.publish('', '');
  }

  static username(): string {
    return Prefs.getString(Credentials.KEY_NAME, '');
  }

  static isLoggedIn(): boolean {
    return Headers.getToken().length > 0;
  }
}