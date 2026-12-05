import { util } from '@kit.ArkTS';
import { Http, HttpResult } from '../common/Http';
import { Logger } from '../common/Logger';
import { parse, str, num, int, arr, field } from '../common/Json';
import { HostPool } from './HostPool';
import { HotHeaders, Headers } from './Headers';
import { Comic, Chapter, ChapterList, ChapterPages, ComicDetail, Topic, TopicItem, Banner, Theme, Comment, CommentPage, comicDirect, comicNested } from '../model/Models';
import { HomeData, ComicQuery, ThemeList } from '../model/Home';
import { ContentFilter } from '../logic/ContentFilter';
import { Mhg, MhgOut } from './MhgApi';

const TAG: string = 'Api';

/**
 * 一次 API 调用的结果。
 *
 * ⚠️ `code` 是**站点业务码**，不是 HTTP 状态码，两者都可能失败：
 * - `httpStatus === 0` → 根本没拿到响应（网络层），`err` 里有可读原因
 * - `httpStatus 2xx` 且 `code !== 200` → 站点明确拒绝（如 `401` 未登录、`210` 被风控）
 *
 * `raw` 保留**完整原始响应体**：`code 210` 是诊断类错误，
 * 站点会用与真实原因无关的文案掩盖它（kira 明确要求把原始 body 显示出来），
 * 所以凡是展示错误的地方都要能拿到原文。
 */
export class ApiResult {
  ok: boolean = false;
  /** 站点业务码；-1 表示响应不是预期信封（例如返回了 HTML 维护页） */
  code: number = -1;
  message: string = '';
  results: ESObject | undefined = undefined;
  /** 完整原始响应体（诊断用，不要截断后再存） */
  raw: string = '';
  httpStatus: number = 0;
  /** 可读失败原因 */
  err: string = '';
  /** 实际命中的主机 */
  host: string = '';
  /** `code 210`：**通用业务拒绝码**，不是"指纹异常"。
   *  实测同一台设备、同一套请求头，读不同的作品会得到 200 与 210 两种结果，
   *  210 的真因在 `message` / `results.detail` 里 ——
   *  例如 `comic2/doumosukinahitonihoregusuriwoiraisaretamajodesu` 返回
   *  "該作品已下架或已合併入其他同系列作品"。
   *  所以**不要**用它下"客户端被风控"这种判断，要展示 `serverText`。 */
  get isBusinessRejected(): boolean {
    return this.code === 210;
  }

  get isAuthRequired(): boolean {
    return this.code === 401;
  }

  /** 服务端对本次失败给出的**原话**：优先 `results.detail`（更具体），其次 `message`。 */
  get serverText(): string {
    const d: string = str(field(this.results, 'detail'));
    if (d.length > 0) {
      return d;
    }
    return this.message;
  }

  /**
   * 失败诊断文本（给用户看，也给日志用）。
   *
   * ★ 为什么必须带上**原始响应片段**：站点会用与本问题无关的文案掩盖真因
   *   —— 缺客户端指纹被写成"当前 app 版本过低，请前往更新"、
   *   被风控被写成"您的操作太频繁了"。只信报文不信文案，
   *   所以状态码 + 响应原文一并展示，用户截图即可反馈。
   */
  get diag(): string {
    if (this.httpStatus === 0) {
      return `${this.err}（没有拿到任何响应，网络层就失败了）`;
    }
    const head: string = this.raw.length > 160 ? this.raw.substring(0, 160) : this.raw;
    if (this.code === -1) {
      return `HTTP ${this.httpStatus} · 返回的不是接口数据（站点可能正在维护）\n${head}`;
    }
    if (this.code === 210) {
      // 210 是通用业务拒绝：真因就在 message/detail 里，直接把它当主体，不要套自己的解释
      const t: string = this.serverText;
      return t.length > 0 ? `HTTP ${this.httpStatus} · code 210 · ${t}` : `HTTP ${this.httpStatus} · code 210\n${head}`;
    }
    if (this.code === 401) {
      return `HTTP ${this.httpStatus} · 该内容需要登录\n${head}`;
    }
    return `HTTP ${this.httpStatus} · code ${this.code} · ${this.message}\n${head}`;
  }
}

/**
 * 单个对象的抓取结果。
 *
 * ★ 为什么需要它：ArkTS 没有 `out` 参数，而 `Promise<T | undefined>` 会把
 *   **失败原因整个丢掉** —— 详情页只能干巴巴地报"接口没有返回可用数据"，
 *   而服务端其实明说了"該作品已下架或已合併入其他同系列作品"。
 *   把值和原话一起带回来，UI 才能照实讲。
 */
export class One<T> {
  value: T | undefined = undefined;
  /** 失败时服务端的原话（已回退到通用诊断文本） */
  fail: string = '';

  get ok(): boolean {
    return this.value !== undefined;
  }
}

/** `/api/v3/system/network2` 之外的所有读取都用它 */
export class Api {
  static readonly P: string = 'platform=3';
  /** 每页条数（站点默认 21） */
  static readonly PAGE: number = 21;

  /**
   * **账号 / 写操作 / 吐槽专用的那一台主机**（不进主机池轮询）。
   *
   * ★ 为什么（2026-10 实测，同一账号、同一密码、同一表单）：
   *   - `POST https://api.mangacopy.com/api/v3/login` → `code 200` + token
   *   - `POST https://api.2024manga.com/api/v3/login` →
   *     `code 210 該賬戶不存在.`（`mapi.hotmangasg.com`、`mapi.hotmangasd.com` 同答）
   *   - 其余镜像对 `/api/v3/login` 直接 `403` + **空响应体**（不是 JSON）
   *
   *   而**镜像主机拿到 token 之后读 `/api/v3/member/info` 是通的**（同一个 `user_id`），
   *   说明账号数据本身是共享的，坏掉的只是镜像上的**登录这一跳**。
   *   所以逐主机轮询在这里没有任何容错价值，只会把"該賬戶不存在"这种
   *   误导性答案当成最终结果送到界面上（更糟的是 403 空体那种，
   *   会变成一个什么都没说的 `code -1`）。
   * - 吐槽 `/api/v3/roasts`、`/api/v3/comments` 也**只挂在这一台**（其余主机 404）。
   *
   * ⚠️ 这一台在部分网络（含模拟器直连）**建连后会被立刻重置** —— 设置里的
   *    "应用内 HTTP 代理"得是通的，否则账号相关操作全都不通（内容读取不受影响）。
   */
  static readonly OFFICIAL_HOST: string = 'api.mangacopy.com';

  /**
   * 官方主机的候选列表 —— **同一个后端**（同一账号、同一份数据、同一套风控），
   * 只按"这一台连不通就换下一台"使用，不做业务层重试。
   *
   * 为什么要有第二台：`api.mangacopy.com` 在**部分网络里建连即被重置**
   * （宿主机直连实测 `ConnectionResetError(10054)`，模拟器同样需要应用内代理），
   * 而 `api.copy4000.com` 同一时刻**直连可用**。两台对登录的答复实测**一字不差**
   * （同样的风控文案、同样的 `code 210`），所以"换主机"只解决连通性，
   * 不会把一个业务拒绝洗成成功。
   *
   * 第三台 `api.copy202601.com` 是官方 `network2` 引导里**当前指向的 API 主机**
   * （`api.copy4000.com` 的 `network2` 回 `api: [["api.copy202601.com"], …]`、
   * `share: ["www.copy5000.com"]`），直连同样可用、同样吃版本门 ——
   * 但它是否服务 `/login` 没单独验过，所以排在最后，只当网络层兜底。
   */
  static readonly OFFICIAL_HOSTS: Array<string> =
    ['api.mangacopy.com', 'api.copy4000.com', 'api.copy202601.com'];

  // ------------------------------------------------------------------ 核心

  /**
   * 打一个 GET，带**逐主机失败切换**。
   *
   * 剔除规则（照 fumiama 的取舍 + 本机实测补充）：
   * - `httpStatus === 0`（网络层失败）或 `>= 500` ⇒ 该主机本轮不可用，换下一台
   * - 拿到了 4xx / 非预期信封 ⇒ **不剔除**：主机是好的，是路径或权限问题，
   *   换主机只会把真实错误藏起来（例如 `401` 未登录会被误报成"所有主机都挂了"）
   */
  static async get(path: string, query: Array<string> = []): Promise<ApiResult> {
    return Api.fetch(path, query, false);
  }

  /** 写操作：先用最小网页 profile，被指纹拒了再退 App profile */
  static async post(path: string, form: string): Promise<ApiResult> {
    const first: ApiResult = await Api.fetch(path, [], true, form);
    if (first.ok || !first.isBusinessRejected) {
      return first;
    }
    Logger.w(TAG, `${path} 被拒（code 210：${first.serverText}），改用 App profile 重试`);
    return Api.fetch(path, [], false, form);
  }

  /**
   * 写操作（**只打官方主机**）：先网页 profile，被 210 拒了再退 App profile。
   *
   * 与池版 `post` 的区别就是主机：登录/登出/收藏这些路由只有官方主机上是好的，
   * 池版会把镜像主机的"該賬戶不存在"或 `403` 空响应当成最终答案（见 `OFFICIAL_HOST`）。
   *
   * 两台官方主机之间**只在网络层失败时换**（`httpStatus === 0`：重置/超时/连不上）。
   * 一旦拿到业务答复（成功或 210）就地定案，不再问第二台 —— 同一个后端不会给出
   * 不同答案，多问一次只会让账号多背一次"登录尝试"（站点对此有风控）。
   */
  static async postOfficial(path: string, form: string): Promise<ApiResult> {
    let last: ApiResult = new ApiResult();
    last.err = '所有官方主机都不可用';
    for (let i = 0; i < Api.OFFICIAL_HOSTS.length; i++) {
      const host: string = Api.OFFICIAL_HOSTS[i];
      const first: ApiResult = await Api.postOn(host, path, form, HotHeaders.webOfficial());
      if (first.ok) {
        return first;
      }
      if (first.httpStatus === 0) {
        Logger.w(TAG, `${path} 打不通 ${host}：${first.err}`);
        last = first;
        continue;
      }
      if (first.isBusinessRejected) {
        Logger.w(TAG, `${path} 被拒（code 210：${first.serverText}），改用 App profile 重试`);
        const second: ApiResult = await Api.postOn(host, path, form, HotHeaders.baseOfficial());
        if (second.ok || second.httpStatus !== 0) {
          return second;
        }
        last = second;
        continue;
      }
      return first;
    }
    return last;
  }

  /**
   * 账号类 GET（官方主机 + 网页 profile）。
   *
   * 用 `web()` 而不是内容接口那套 `base()`：官方主机是网页前端的后端，
   * 登录就是用 `web()` 过的；`member/*` 三种 profile 都通，取与登录一致的那个。
   * 版本号用 `VERSION_OFFICIAL`（`3.0.0`）—— 见 `Headers.VERSION_OFFICIAL`：
   * 日期式版本号在这条路上会被判成"旧客户端"。
   * 同样只在 `httpStatus === 0` 时才换第二台官方主机。
   */
  static async getOfficial(path: string, query: Array<string> = []): Promise<ApiResult> {
    let last: ApiResult = new ApiResult();
    last.err = '所有官方主机都不可用';
    for (let i = 0; i < Api.OFFICIAL_HOSTS.length; i++) {
      const host: string = Api.OFFICIAL_HOSTS[i];
      const r: ApiResult = await Api.getOn(host, Api.url(path, query), HotHeaders.webOfficial());
      if (r.httpStatus !== 0) {
        return r;
      }
      Logger.w(TAG, `${path} 打不通 ${host}：${r.err}`);
      last = r;
    }
    return last;
  }

  private static async fetch(path: string, query: Array<string>, web: boolean,
    form: string | undefined = undefined): Promise<ApiResult> {
    const out: ApiResult = new ApiResult();
    const hosts: Array<string> = HostPool.list();
    const full: string = Api.url(path, query);
    for (let i = 0; i < hosts.length; i++) {
      const host: string = hosts[i];
      const url: string = `https://${host}${full}`;
      const headers: Record<string, string> = web ? HotHeaders.web() : HotHeaders.base();
      const r: HttpResult = form === undefined
        ? await Http.get(url, headers)
        : await Http.postForm(url, form, headers);
      out.httpStatus = r.status;
      out.raw = r.body;
      out.host = host;
      if (r.status === 0) {
        out.err = r.err;
        HostPool.markDead(host);
        continue;
      }
      if (r.status >= 500) {
        out.err = `服务器错误 HTTP ${r.status}`;
        HostPool.markDead(host);
        continue;
      }
      const env: ESObject | undefined = parse(r.body);
      if (env === undefined) {
        // 拿到了响应但不是 JSON。两种情况必须分开：
        //  - 2xx：真是维护页/网关页，换主机也没用 → 如实报出
        //  - 4xx（尤其是 `403` + **空响应体**）：只是**这一台**不接受这种请求
        //    （镜像主机对 `/api/v3/login` 就是 403 空体）。
        //    这种必须换下一台，否则界面只会拿到一个没有任何信息的 `code -1`
        //    —— "登录不上，code -1" 就是这么来的。
        out.code = -1;
        out.err = `响应不是 JSON（HTTP ${r.status}）：${Api.head(r.body)}`;
        if (r.status >= 200 && r.status < 300) {
          return out;
        }
        HostPool.markDead(host);
        continue;
      }
      out.code = int(field(env, 'code'), -1);
      out.message = str(field(env, 'message'));
      out.results = field(env, 'results');
      out.ok = out.code === 200;
      if (!out.ok && out.err.length === 0) {
        out.err = out.message.length > 0 ? out.message : `业务码 ${out.code}`;
      }
      return out;
    }
    // 全试完都没成功
    if (out.err.length === 0) {
      out.err = '所有 API 主机都不可用';
    }
    Logger.w(TAG, `${path} 全部 ${hosts.length} 台主机失败：${out.err}`);
    return out;
  }

  /**
   * 打一个**固定主机**的 GET。
   *
   * ★ 没有逐主机回退，这是刻意的：见 `OFFICIAL_HOST` —— 账号 / 吐槽这些路由
   *   只存在于一台主机上，"换一台再试"不是容错而是必然失败，反而会把真错藏起来。
   */
  private static async getOn(host: string, pathWithQuery: string,
    headers: Record<string, string>): Promise<ApiResult> {
    const out: ApiResult = new ApiResult();
    out.host = host;
    const r: HttpResult = await Http.get(`https://${host}${pathWithQuery}`, headers);
    out.httpStatus = r.status;
    out.raw = r.body;
    if (r.status === 0) {
      out.err = r.err;
      return out;
    }
    const env: ESObject | undefined = parse(r.body);
    if (env === undefined) {
      out.code = -1;
      out.err = `响应不是 JSON（HTTP ${r.status}）：${Api.head(r.body)}`;
      return out;
    }
    out.code = int(field(env, 'code'), -1);
    out.message = str(field(env, 'message'));
    out.results = field(env, 'results');
    out.ok = out.code === 200;
    if (!out.ok && out.err.length === 0) {
      out.err = out.message.length > 0 ? out.message : `业务码 ${out.code}`;
    }
    return out;
  }

  /** 打一个**固定主机**的 POST（表单），字段解释与 `getOn` 同 */
  private static async postOn(host: string, pathWithQuery: string, form: string,
    headers: Record<string, string>): Promise<ApiResult> {
    const out: ApiResult = new ApiResult();
    out.host = host;
    const r: HttpResult = await Http.postForm(`https://${host}${pathWithQuery}`, form, headers);
    out.httpStatus = r.status;
    out.raw = r.body;
    if (r.status === 0) {
      out.err = r.err;
      return out;
    }
    const env: ESObject | undefined = parse(r.body);
    if (env === undefined) {
      out.code = -1;
      out.err = `响应不是 JSON（HTTP ${r.status}）：${Api.head(r.body)}`;
      return out;
    }
    out.code = int(field(env, 'code'), -1);
    out.message = str(field(env, 'message'));
    out.results = field(env, 'results');
    out.ok = out.code === 200;
    if (!out.ok && out.err.length === 0) {
      out.err = out.message.length > 0 ? out.message : `业务码 ${out.code}`;
    }
    return out;
  }

  static url(path: string, query: Array<string>): string {
    const parts: Array<string> = [Api.P];
    for (let i = 0; i < query.length; i++) {
      if (query[i] !== undefined && query[i].length > 0) {
        parts.push(query[i]);
      }
    }
    return `${path}?${parts.join('&')}`;
  }

  /** 便捷构造一个已编码的查询项 */
  static q(key: string, value: string | number): string {
    if (value === undefined || value === null) {
      return '';
    }
    const s: string = typeof value === 'number' ? String(value as number) : value as string;
    return s.length === 0 ? '' : `${key}=${encodeURIComponent(s)}`;
  }

  private static head(body: string): string {
    const t: string = body.replace(/\s+/g, ' ').trim();
    return t.length > 160 ? `${t.substring(0, 160)}…` : t;
  }

  // ------------------------------------------------------------------ 首页

  static async homeIndex(): Promise<ApiResult> {
    const r: ApiResult = await Api.get('/api/v3/h5/homeIndex');
    return r;
  }

  /**
   * 解析 `/api/v3/h5/homeIndex` 的首页数据。
   *
   * ★ 参数是**响应信封里的 `results` 本身**，不是 `ApiResult`。
   *   写成 `home(r: ApiResult)` 再读 `r.results` 会在调用方传 `r.results` 时
   *   静默拿到 `undefined`（`ESObject` 能赋给任何类型，编译器不会拦），
   *   现象就是首页永远"暂无内容"。
   */
  static home(v: ESObject): HomeData | undefined {
    if (v === undefined || v === null) {
      return undefined;
    }
    return HomeData.from(v);
  }

  // ------------------------------------------------------------------ 列表

  /** 排行：`date_type` ∈ day|week|month，`audience_type` ∈ male|female */
  static async ranks(dateType: string, audienceType: string, offset: number): Promise<Array<Comic>> {
    const r: ApiResult = await Api.get('/api/v3/ranks', [
      Api.q('type', 1),
      Api.q('date_type', dateType),
      Api.q('audience_type', audienceType),
      Api.q('limit', Api.PAGE),
      Api.q('offset', offset)
    ]);
    return Api.comicsOf(r, true);
  }

  static async rankTotal(dateType: string, audienceType: string): Promise<number> {
    const r: ApiResult = await Api.get('/api/v3/ranks', [
      Api.q('type', 1),
      Api.q('date_type', dateType),
      Api.q('audience_type', audienceType),
      Api.q('limit', 1),
      Api.q('offset', 0)
    ]);
    return int(field(r.results, 'total'));
  }

  static async recs(pos: number, offset: number): Promise<Array<Comic>> {
    const r: ApiResult = await Api.get('/api/v3/recs', [
      Api.q('pos', pos),
      Api.q('limit', Api.PAGE),
      Api.q('offset', offset)
    ]);
    return Api.comicsOf(r, true);
  }

  /**
   * 漫画列表。
   * `ordering` 例：`-datetime_updated`（最近更新）、`-popular`（热度）、`-datetime_created`（最新上架）
   * `top` 例：`finish`（已完结）—— 也可传 `theme` / `author` / `free_type`
   */
  static async comics(offset: number, ordering: string, top: string = '',
    theme: string = '', freeType: number = 1): Promise<Array<Comic>> {
    const r: ApiResult = await Api.get('/api/v3/comics', [
      Api.q('limit', Api.PAGE),
      Api.q('offset', offset),
      Api.q('ordering', ordering),
      Api.q('top', top),
      Api.q('theme', theme),
      Api.q('free_type', freeType)
    ]);
    return Api.comicsOf(r, false);
  }

  static async comicsTotal(ordering: string, theme: string = '', freeType: number = 1): Promise<number> {
    const r: ApiResult = await Api.get('/api/v3/comics', [
      Api.q('limit', 1),
      Api.q('offset', 0),
      Api.q('ordering', ordering),
      Api.q('theme', theme),
      Api.q('free_type', freeType)
    ]);
    return int(field(r.results, 'total'));
  }

  /** 搜索：`qType` ∈ ''（默认）| name | author | local */
  static async search(q: string, qType: string, offset: number): Promise<Array<Comic>> {
    const r: ApiResult = await Api.get('/api/v3/search/comic', [
      Api.q('q', q),
      Api.q('q_type', qType),
      Api.q('limit', Api.PAGE),
      Api.q('offset', offset),
      Api.q('free_type', 1)
    ]);
    return Api.comicsOf(r, false);
  }

  static async searchTotal(q: string, qType: string): Promise<number> {
    const r: ApiResult = await Api.get('/api/v3/search/comic', [
      Api.q('q', q),
      Api.q('q_type', qType),
      Api.q('limit', 1),
      Api.q('offset', 0),
      Api.q('free_type', 1)
    ]);
    return int(field(r.results, 'total'));
  }

  /**
   * 统一取漫画数组：`nested=true` 走 `list[i].comic`，否则 `list[i]` 本身就是漫画。
   *
   * ★ 失败时**抛异常**而不是返回空数组：
   *   分页装载器（`Feed`）靠异常区分 `ERROR`（请求失败）与 `EMPTY`（请求成功但没数据）。
   *   如果这里静默返回 `[]`，网络断了会显示成"暂无内容"，
   *   用户以为站点没货，实际是他的网断了 —— 这两种情况的下一步动作完全不同。
   */
  private static comicsOf(r: ApiResult, nested: boolean): Array<Comic> {
    if (!r.ok) {
      throw new Error(r.diag);
    }
    const out: Array<Comic> = [];
    const list: Array<ESObject> = arr(field(r.results, 'list'));
    for (let i = 0; i < list.length; i++) {
      const c: Comic = nested ? comicNested(list[i]) : comicDirect(list[i]);
      if (c.pathWord.length > 0) {
        out.push(c);
      }
    }
    return out;
  }

  // ------------------------------------------------------------------ 标签/专题

  static async themes(): Promise<Array<Theme>> {
    const r: ApiResult = await Api.get('/api/v3/theme/comic/count', [
      Api.q('free_type', 1),
      Api.q('limit', 500),
      Api.q('offset', 0)
    ]);
    if (!r.ok) {
      // 退回另一个实测可用的标签接口
      const r2: ApiResult = await Api.get('/api/v3/h5/filterIndex/comic/tags', [Api.q('type', 1)]);
      return r2.ok ? ThemeList.from(r2.results).list : [];
    }
    return ThemeList.from(r.results).list;
  }

  static async banners(): Promise<Array<Banner>> {
    const r: ApiResult = await Api.get('/api/v3/h5/discoverIndex/freeComic', [Api.q('_update', 'true')]);
    const out: Array<Banner> = [];
    if (!r.ok) {
      return out;
    }
    const list: Array<ESObject> = arr(field(r.results, 'banners'));
    for (let i = 0; i < list.length; i++) {
      const b: Banner = Banner.from(list[i]);
      if (b.cover.length > 0 && b.pathWord.length > 0) {
        out.push(b);
      }
    }
    return out;
  }

  /** 专题详情（`/api/v3/topic/{pw}`）；非专题 path_word 会返回 `code 210` */
  static async topic(pathWord: string): Promise<Topic | undefined> {
    const r: ApiResult = await Api.get(`/api/v3/topic/${encodeURIComponent(pathWord)}`);
    if (!r.ok) {
      return undefined;
    }
    return Topic.from(r.results);
  }

  static async topicItems(pathWord: string, offset: number): Promise<Array<TopicItem>> {
    const r: ApiResult = await Api.get(`/api/v3/topic/${encodeURIComponent(pathWord)}/contents`, [
      Api.q('limit', Api.PAGE),
      Api.q('offset', offset)
    ]);
    const out: Array<TopicItem> = [];
    if (!r.ok) {
      return out;
    }
    const list: Array<ESObject> = arr(field(r.results, 'list'));
    for (let i = 0; i < list.length; i++) {
      out.push(TopicItem.from(list[i]));
    }
    return out;
  }

  // ------------------------------------------------------------------ 详情/章节

  /**
   * 作品详情。
   *
   * ⚠️ 返回 `One<ComicDetail>` 而不是 `ComicDetail | undefined`：站点对**已下架/已合并**
   *    的作品会回 `code 210` + "該作品已下架或已合併入其他同系列作品"，
   *    这句话只有带出来，用户才知道为什么点进去是空的。
   */
  static async comicDetail(pathWord: string): Promise<One<ComicDetail>> {
    const out: One<ComicDetail> = new One<ComicDetail>();
    // 第二图源（其他图源）：pathWord 带 `mhg-` 前缀，走它自己的 HTML 解析
    if (Mhg.isMhg(pathWord)) {
      const m: MhgOut<ComicDetail> = await Mhg.detail(pathWord);
      out.value = m.value;
      out.fail = m.fail;
      return out;
    }
    const r: ApiResult = await Api.get(`/api/v3/comic2/${encodeURIComponent(pathWord)}`);
    if (!r.ok) {
      out.fail = r.serverText.length > 0 ? r.serverText : r.diag;
      return out;
    }
    const d: ComicDetail = ComicDetail.from(r.results);
    // 内容过滤的**硬判据**：列表接口不返回分级，只有详情里有站点的 `restrict.value`。
    // 命中的作品记下来（落盘），此后它在任何列表里都不再出现 —— 判定交给页面渲染，不在这里吞掉。
    if (ContentFilter.isAdultDetail(d)) {
      ContentFilter.block(d.pathWord, d.name);
    }
    out.value = d;
    return out;
  }

  static async comicQuery(pathWord: string): Promise<ComicQuery | undefined> {
    const r: ApiResult = await Api.get(`/api/v3/comic2/${encodeURIComponent(pathWord)}/query`);
    if (!r.ok) {
      return undefined;
    }
    return ComicQuery.from(r.results);
  }

  /**
   * 章节列表（默认分组 `default`）。
   *
   * ★ 单页上限是 **500**，不是 100：实测同一部作品 `limit=100` 只回 100 条、
   *   `limit=500` 回全量 217 条、`limit=1000` 直接 `code 210` 被拒。
   *   所以调用方要按 `offset` 续取（见 `ComicDetailPage.loadRestChapters`）。
   */
  static async chapters(pathWord: string, group: string, offset: number): Promise<ChapterList> {
    // 其他图源：整页 HTML 里就有完整章节表，一次给全（`offset > 0` 返回空表）
    if (Mhg.isMhg(pathWord)) {
      return Mhg.chapters(pathWord, offset);
    }
    const r: ApiResult = await Api.get(
      `/api/v3/comic/${encodeURIComponent(pathWord)}/group/${encodeURIComponent(group)}/chapters`, [
        Api.q('limit', 500),
        Api.q('offset', offset)
      ]);
    if (!r.ok) {
      return new ChapterList();
    }
    return ChapterList.from(r.results);
  }

  /**
   * 一话的页面地址。
   *
   * ★ 用的是 **v1** 端点 `/chapter/{uuid}`。v2 的 `/chapter2/{uuid}` 实测 404 +
   * HTML「服務器升級中」，已在服务端下线。
   */
  static async chapterPages(pathWord: string, uuid: string): Promise<One<ChapterPages>> {
    const out: One<ChapterPages> = new One<ChapterPages>();
    // 其他图源：图片地址要先让章节页跑一遍脚本，再逐页落盘（见 `Mhg.pages`）
    if (Mhg.isMhg(pathWord)) {
      const m: MhgOut<ChapterPages> = await Mhg.pages(pathWord, uuid);
      out.value = m.value;
      out.fail = m.fail;
      return out;
    }
    const r: ApiResult = await Api.get(
      `/api/v3/comic/${encodeURIComponent(pathWord)}/chapter/${encodeURIComponent(uuid)}`);
    if (!r.ok) {
      out.fail = r.serverText.length > 0 ? r.serverText : r.diag;
      return out;
    }
    out.value = ChapterPages.from(r.results);
    return out;
  }

  // ------------------------------------------------------------------ 账号

  /**
   * 登录。
   *
   * 表单（fumiama `api/user/Member.kt:62-74` 实测同款）：
   * `password = Base64("<明文>-<salt>")`，`salt` 是随机整数 —— **密码不哈希**。
   *
   * ⚠️ 走 `Api.postOfficial`（只打官方主机）——**必须**。实测同一账号同一表单：
   *   官方主机 `code 200` + token，`api.2024manga.com` 与另两台镜像回答
   *   `code 210 該賬戶不存在.`，剩下几台直接 `403` + 空响应体。
   *   逐主机轮询会把"主机不对"渲染成"账号不存在"或者一个空白的 `code -1`。
   *   写操作可能因客户端指纹被拒（`code 210`），`postOfficial` 内部会退 App profile 重试。
   *
   * ⚠️ 版本号用 `Headers.VERSION_OFFICIAL`（`3.0.0`），**不是**读内容那个 `VERSION`：
   *   官方后端按字符串字典序比版本，日期式版本号（`2024.4.28`）会被判成旧客户端，
   *   直接回 `code 210 請升級到最新的APP(3.0.0)進行使用` —— 这正是用户看到的
   *   "让我升级到最新客户端"。实测换成 `3.0.x` 立刻过门。
   */
  static async login(username: string, password: string): Promise<ApiResult> {
    const salt: number = 10000 + Math.floor(Math.random() * 90000);
    const plain: string = `${password}-${salt}`;
    const enc: util.Base64Helper = new util.Base64Helper();
    const pw: string = enc.encodeToStringSync(new util.TextEncoder().encodeInto(plain));
    const form: string = [
      `username=${encodeURIComponent(username)}`,
      `password=${encodeURIComponent(pw)}`,
      `salt=${salt}`,
      `platform=3`,
      `version=${Headers.VERSION_OFFICIAL}`,
      `source=Official`
    ].join('&');
    const r: ApiResult = await Api.postOfficial('/api/v3/login', form);
    if (r.ok) {
      const token: string = str(field(r.results, 'token'));
      if (token.length > 0) {
        Headers.setToken(token);
      } else {
        // 有些版本 token 直接放在 results 字符串里
        const alt: string = str(r.results);
        if (alt.length > 0) {
          Headers.setToken(alt);
        }
      }
    }
    return r;
  }

  /**
   * 当前账号信息。
   *
   * ★ 这条其实**镜像主机也通**（带 token 时 `api.2024manga.com` 返回同一个 `user_id`，
   *   账号数据是共享的），但仍然走官方主机：与登录保持同一台，
   *   免得"登录在 A 台、读信息在 B 台"这种组合以后被服务端拆开。
   */
  static async memberInfo(): Promise<ApiResult> {
    return Api.getOfficial('/api/v3/member/info');
  }

  /**
   * 云端列表（`member/*`）的条目是**嵌套**形态。
   *
   * ★ 漫画在 `results.list[i].comic` 里，外层还挂着"最近读到哪一话"
   *   （订阅：`last_browse.last_browse_name`；历史：`last_chapter_name`）。
   *   早期这两条接口传的是 `comicsOf(r, false)`，于是 `list[i]` 这个外层对象
   *   被当成漫画解析 ⇒ `path_word` 全空 ⇒ 每一条都被 `comicsOf` 丢掉
   *   ⇒ 云端订阅 / 云端历史**永远显示"暂无内容"**（用户报的"不跟随"）。
   *   依据：`research/kira/lib/api/manga/manga_api.dart:671-706`（`jsonMap(entry,'comic')`）、
   *   `research/kira/lib/api/user/user_api.dart:373-396`（`item['comic']`）、
   *   `research/SPEC-kira.md:392` / `:450`。
   */
  private static cloudComics(r: ApiResult): Array<Comic> {
    const list: Array<ESObject> = arr(field(r.results, 'list'));
    const nested: Array<Comic> = Api.comicsOf(r, true);
    if (list.length > 0) {
      // 诊断：登录后第一次拉云端列表时，把形态写进日志 —— 站点要是哪天改结构，
      // 这里能直接看出"嵌套"还是"平铺"（`path_word` 长度 0 就是解析没吃到）。
      const first: ESObject = list[0];
      const inner: ESObject = field(first, 'comic');
      const flatWord: string = str(field(first, 'path_word'));
      const innerWord: string = inner === undefined ? '' : str(field(inner, 'path_word'));
      Logger.i('Api', `云端列表形态：条目 ${list.length} 出 ${nested.length} 嵌套=${inner !== undefined} 外层pathWord=${flatWord.length} 内层pathWord=${innerWord.length}`);
    }
    if (nested.length > 0) {
      return nested;
    }
    // 万一服务端改回平铺形态，这里再兜一次 —— 不要让整页又变空白。
    // （`nested` 为空而 `list` 非空时才有意义；`!r.ok` 时由下面这次调用抛出诊断。）
    return Api.comicsOf(r, false);
  }

  /** 云端浏览历史（嵌套 `comic`，外层 `last_chapter_id` / `last_chapter_name`） */
  static async browseHistory(offset: number): Promise<Array<Comic>> {
    const r: ApiResult = await Api.getOfficial('/api/v3/member/browse/comics', [
      Api.q('free_type', 1),
      Api.q('limit', Api.PAGE),
      Api.q('offset', offset),
      Api.q('_update', 'true')
    ]);
    return Api.cloudComics(r);
  }

  /** 云端订阅（嵌套 `comic`，外层 `last_browse.last_browse_name`） */
  static async collects(offset: number, ordering: string = '-datetime_updated'): Promise<Array<Comic>> {
    const r: ApiResult = await Api.getOfficial('/api/v3/member/collect/comics', [
      Api.q('free_type', 1),
      Api.q('ordering', ordering),
      Api.q('limit', Api.PAGE),
      Api.q('offset', offset),
      Api.q('_update', 'true')
    ]);
    return Api.cloudComics(r);
  }

  /**
   * 云端订阅：收藏 / 取消收藏（**同一条路由两个方向**）。
   *
   * ★ 表单实测（真 token、官方主机、走代理）：
   *   `comic_id=<uuid>&is_collect=1` → `code 200 修改成功`，紧接着
   *   `GET /api/v3/member/collect/comics` 的 `total` 由 0 变 1；再发 `is_collect=0` 又回到 0（可重复）。
   *   三个坑：
   *   1. **`comic_id` 必须是漫画 UUID，不是 `path_word`** —— 传 path_word 服务端回
   *      `code 210 Error: Must be a valid UUID.`（客户端会把它当成"订阅成功"的假象，
   *      其实云端一条都没写进去）。UUID 从 `Comic.uuid` / `ComicDetail.uuid` 取。
   *   2. 取消**也打这条路由**，靠 `is_collect=0`。旧的 `/api/v3/member/collect/comic/delete`
   *      这条路由**已经不存在**了：实测 `HTTP 404` + 一整页 HTML（不是 JSON）。
   *   3. `authorization` 同时放表单和请求头 —— 头由 `postOfficial()` 按登录态加，
   *      表单里那份是 fumiama 老实现的写法，留着不影响。
   */
  static async setCollect(comicUuid: string, on: boolean): Promise<ApiResult> {
    const auth: string = `Token ${Headers.getToken()}`;
    const form: string = `comic_id=${encodeURIComponent(comicUuid)}&is_collect=${on ? 1 : 0}`
      + `&authorization=${encodeURIComponent(auth)}`;
    return Api.postOfficial('/api/v3/member/collect/comic', form);
  }

  // ------------------------------------------------------------------ 吐槽

  /**
   * 吐槽 / 评论接口的主机 —— **就是 `OFFICIAL_HOST`**，这里只是给这块逻辑留个别名。
   *
   * ★ 实测（`research/probe/comments4.ps1` 与 `comments5.ps1`）：
   *   `/api/v3/roasts` 与 `/api/v3/comments` **只存在于 `api.mangacopy.com`**；
   *   读内容用的那些 `HostPool` 主机（`api.2024manga.com` 等）对这两条路径
   *   一律 `HTTP 404`（路由根本没挂）。
   *   登录是同一个故事（见 `OFFICIAL_HOST`）：**这一台才是"完整后端"**。
   */
  static readonly COMMENT_HOST: string = Api.OFFICIAL_HOST;
  /** 吐槽每页条数（kira 的下载器用 30 / 100，界面用 30；这里取 20） */
  static readonly COMMENT_PAGE: number = 20;

  /**
   * 某一话的吐槽列表。
   *
   * 实测：`GET https://api.mangacopy.com/api/v3/roasts?chapter_id=<uuid>&limit&offset&_update=true`
   * → `code 200` / `results.total` / `results.list[]`，**不需要登录**。
   * 头必须用 `HotHeaders.comment()`（见那里的说明：带上 `platform`/`version` 会被
   * 判成旧客户端并返回 `code 210 請升級到最新的APP(3.0.0)`）。
   */
  static async roasts(chapterUuid: string, offset: number): Promise<One<CommentPage>> {
    const out: One<CommentPage> = new One<CommentPage>();
    const path: string = '/api/v3/roasts'
      + `?chapter_id=${encodeURIComponent(chapterUuid)}`
      + `&limit=${Api.COMMENT_PAGE}&offset=${offset}&_update=true`;
    const r: ApiResult = await Api.getOn(Api.COMMENT_HOST, path, HotHeaders.comment());
    if (!r.ok) {
      out.fail = r.diag;
      Logger.w(TAG, `吐槽加载失败 offset=${offset}：${r.diag}`);
      return out;
    }
    out.value = CommentPage.from(r.results);
    return out;
  }

  /**
   * 服务端登出（`POST /api/v3/logout`）。
   *
   * 走官方主机（与登录同一台）。调用方一律 fire-and-forget：
   * 本地 token 无论如何都要清掉，不能因为服务端这一步失败就让用户"退不出去"。
   */
  static async logout(): Promise<ApiResult> {
    return Api.postOfficial('/api/v3/logout', '');
  }

  // ------------------------------------------------------------------ 诊断

  /** 设置页的"网络自检"：逐主机打一发引导，把结果原文给用户看 */
  static async probeHosts(): Promise<Array<string>> {
    const out: Array<string> = [];
    const hosts: Array<string> = HostPool.list();
    for (let i = 0; i < hosts.length; i++) {
      const host: string = hosts[i];
      const r: HttpResult = await Http.get(`https://${host}/api/v3/system/network2?platform=3`, HotHeaders.base());
      if (r.status === 0) {
        out.push(`${host} ✗ ${r.err}`);
      } else if (!r.ok) {
        out.push(`${host} ✗ HTTP ${r.status} ${Api.head(r.body)}`);
      } else {
        out.push(`${host} ✓ ${r.ms}ms`);
      }
    }
    return out;
  }

  /**
   * 设置页的"评论接口自检"。
   *
   * 拿真实接口探一发，把结论做成**一行文本**：编解码、代理、主机哪一层坏了，
   * 这行字直接就能看出来（`直连 ✗ 网络错误 code=2300999：Internal err` 比
   * toast 一句"失败"有用得多）。
   */
  static async probeComments(): Promise<string> {
    const pw: string = 'c2e3966e-e533-11ee-89a1-55b00c27fb36';
    const path: string = `/api/v3/roasts?chapter_id=${pw}&limit=5&offset=0&_update=true`;
    const via: string = Http.proxyHost.length === 0
      ? '直连' : `代理 ${Http.proxyHost}:${Http.proxyPort}`;
    const r: ApiResult = await Api.getOn(Api.COMMENT_HOST, path, HotHeaders.comment());
    if (r.code < 0) {
      return `${via} ✗ ${r.err}`;
    }
    if (!r.ok) {
      return `${via} ✗ ${r.serverText}（业务码 ${r.code}）`;
    }
    const page: CommentPage = CommentPage.from(r.results);
    return `${via} ✓ ${Api.COMMENT_HOST} 共 ${page.total} 条吐槽`;
  }
}