import { http } from '@kit.NetworkKit';
import { fileIo } from '@kit.CoreFileKit';
import { Logger } from './Logger';

const TAG: string = 'Http';

/** 一次请求的最终结果。**传输层永不抛异常**，失败信息全在 `err` / `status` 里。 */
export class HttpResult {
  /** 拿到了 2xx 且响应体非空 */
  ok: boolean = false;
  /**
   * HTTP 状态码。
   * `0` = **根本没有拿到响应**（连接失败/DNS 失败/超时/TLS 失败）——
   * 这跟"拿到了 404"是完全不同的两类问题，UI 文案也必须分开。
   */
  status: number = 0;
  /** 响应体文本（空响应体就是空串，不是 'null'） */
  body: string = '';
  /** 失败原因（可读文本），成功时为空串 */
  err: string = '';
  /** 耗时毫秒 */
  ms: number = 0;

  /** 只有"拿到响应"时才有意义，避免把 status=0 误读成业务码 */
  get hasResponse(): boolean {
    return this.status > 0;
  }
}

/**
 * 一条**常驻**的 HTTP 通道。
 *
 * ★★ 这是"浏览器秒开、App 一张一张慢慢爬"的根因所在。
 *
 *   旧实现每个请求 `http.createHttp()` → `request()` → `destroy()`。SDK 的
 *   `HttpRequest` 就是底层一个 curl easy handle，**连接池是按 handle 来的**：
 *   handle 一销毁，TCP + TLS 全丢。于是下载 20 页 = 20 次 TCP 握手 + 20 次
 *   TLS 握手（境外 CDN 每次 200–600ms），还没开始传图就已经耗掉十几秒；
 *   而浏览器是 1 条 HTTP/2 连接把 20 张图全并上去。
 *
 *   现在改成固定几条常驻通道，**顺序复用**：第一张握手，之后每张只发一个
 *   GET（keep-alive 命中），图床的响应又快又稳。
 */
class HttpLane {
  req: http.HttpRequest | undefined = undefined;
  /** 被某个请求占用中（同一通道不并发，否则 handle 状态会打架） */
  busy: boolean = false;
  /** 连续失败次数：通道状态可能已坏，到阈值直接丢掉重建 */
  bad: number = 0;
  /** 归还时刻（空闲太久就销毁句柄，满足 SDK 的 destroy 要求） */
  idleAt: number = 0;
}

/**
 * 极简 HTTP 客户端（`@kit.NetworkKit` 的 `http`，即 OpenHarmony 原生网络栈）。
 *
 * ## 为什么不加代理
 *
 * 实测（本机，App 侧同网络栈）：API 主机 `api.2024manga.com` 与图床
 * `*.mangafunb.fun` **直连均可用**，无需代理。而网页前端
 * `www.mangacopy.com` / `www.2026copy.com` 直连不通、走代理才通 ——
 * 本 App **不使用网页前端**，所以默认直连。
 *
 * 若用户所在网络确实连不上 API，可在设置里填代理，届时把
 * `Http.proxy` 设成 `{ host, port }`（`HttpProxy` 类型）即可。
 *
 * ## 生命周期
 *
 * SDK 明确警告：`createHttp()` 出来后**必须 `destroy()`**，否则内存泄漏。
 * 这里用固定几条常驻通道复用连接（见 `HttpLane`），空闲超过
 * `LANE_IDLE_MS` 的通道会在下次取用时销毁句柄 —— 既不泄漏，也不丢连接复用。
 */
export class Http {
  /** 非空时所有请求走该代理（设置页可改） */
  static proxyHost: string = '';
  static proxyPort: number = 0;

  /** 默认连接超时（ms）。站点在境外，首包偶尔慢，给宽一点 */
  static readonly CONNECT_TIMEOUT: number = 12000;
  /** 默认读取超时（ms） */
  static readonly READ_TIMEOUT: number = 20000;

  /** 常驻通道（每条对应一条 keep-alive 连接，顺序复用） */
  private static lanes: Array<HttpLane> = [];
  /** 通道上限：4 条 ≈ 浏览器的并发连接数，再多容易被图床限速 */
  private static readonly LANES: number = 4;
  /** 通道空闲多久后销毁句柄（ms） */
  private static readonly LANE_IDLE_MS: number = 90000;

  /**
   * 借一条空闲通道（全忙就等一会儿 —— 通道内部是串行的，不能并发复用）。
   *
   * 顺手回收"空闲太久的通道句柄"：SDK 要求 `destroy()`，但只在空闲时做，
   * 这样正常阅读时连接一直是热的。
   */
  private static async lane(): Promise<HttpLane> {
    while (true) {
      const now: number = Date.now();
      for (let i = 0; i < Http.lanes.length; i++) {
        const l: HttpLane = Http.lanes[i];
        if (l.busy) {
          continue;
        }
        if (l.req !== undefined && l.idleAt > 0 && now - l.idleAt > Http.LANE_IDLE_MS) {
          Http.closeLane(l);
        }
        l.busy = true;
        return l;
      }
      if (Http.lanes.length < Http.LANES) {
        const l: HttpLane = new HttpLane();
        l.busy = true;
        Http.lanes.push(l);
        return l;
      }
      await Http.pause(20);
    }
  }

  /** 通道里的请求对象（懒创建） */
  private static use(l: HttpLane): http.HttpRequest {
    if (l.req === undefined) {
      l.req = http.createHttp();
    }
    return l.req;
  }

  /**
   * 归还通道。`healthy = false` 记一次坏账：连续两次坏账就丢掉句柄重建 ——
   * 超时/连接被对端关掉之后，curl handle 的内部状态不保证还能用。
   */
  private static give(l: HttpLane, healthy: boolean): void {
    l.busy = false;
    l.idleAt = Date.now();
    if (healthy) {
      l.bad = 0;
      return;
    }
    l.bad++;
    if (l.bad >= 2) {
      Http.closeLane(l);
    }
  }

  private static closeLane(l: HttpLane): void {
    if (l.req !== undefined) {
      try {
        l.req.destroy();
      } catch (e) {
        // 已经销毁过：忽略
      }
      l.req = undefined;
    }
    l.bad = 0;
  }

  private static pause(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(() => {
        resolve();
      }, ms);
    });
  }

  static async get(url: string, headers: Record<string, string>): Promise<HttpResult> {
    return Http.send(url, http.RequestMethod.GET, headers, undefined);
  }

  static async postForm(url: string, form: string, headers: Record<string, string>): Promise<HttpResult> {
    const h: Record<string, string> = {};
    const keys: string[] = Object.keys(headers);
    for (let i = 0; i < keys.length; i++) {
      h[keys[i]] = headers[keys[i]];
    }
    h['content-type'] = 'application/x-www-form-urlencoded;charset=utf-8';
    return Http.send(url, http.RequestMethod.POST, h, form);
  }

  private static async send(url: string, method: http.RequestMethod,
    headers: Record<string, string>, body: string | undefined): Promise<HttpResult> {
    const out: HttpResult = new HttpResult();
    const t0: number = Date.now();
    // 复用常驻通道：HTML/JSON 也是同一站点，连接热着才快
    const lane: HttpLane = await Http.lane();
    try {
      const req: http.HttpRequest = Http.use(lane);
      const opts: http.HttpRequestOptions = {
        method: method,
        header: headers,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: Http.CONNECT_TIMEOUT,
        readTimeout: Http.READ_TIMEOUT,
        // 站点偶发 302 到镜像，交给网络栈跟随（默认就是 true，这里写明意图）
        followRedirects: true,
        // 图片/JSON 都是小响应，不落 HTTP 缓存（自建图片缓存更可控）
        usingCache: false
      } as http.HttpRequestOptions;
      if (body !== undefined) {
        opts.extraData = body;
      }
      const proxy: http.HttpProxy | undefined = Http.currentProxy();
      if (proxy !== undefined) {
        opts.usingProxy = proxy;
      }
      const resp: http.HttpResponse = await req.request(url, opts);
      out.status = resp.responseCode as number;
      const raw: string | Object | ArrayBuffer = resp.result;
      if (typeof raw === 'string') {
        out.body = raw as string;
      } else if (raw === undefined || raw === null) {
        out.body = '';
      } else {
        // expectDataType 已指定 STRING，理论到不了这里；真到了说明实现不一致
        out.body = JSON.stringify(raw);
      }
      out.ok = out.status >= 200 && out.status < 300 && out.body.length > 0;
      if (!out.ok && out.err.length === 0) {
        out.err = out.body.length === 0 ? `HTTP ${out.status}，响应体为空` : `HTTP ${out.status}`;
      }
    } catch (err) {
      // 网络栈异常：DNS/连接/TLS/超时都走这里，status 保持 0
      out.status = 0;
      out.ok = false;
      out.err = Http.friendly(err as ESObject);
    } finally {
      out.ms = Date.now() - t0;
      Http.give(lane, out.status > 0);
    }
    Logger.d(TAG, `${method === http.RequestMethod.POST ? 'POST' : 'GET'} ${out.status} ${out.ms}ms ${Http.tail(url)}`
      + (out.ok ? '' : ` → ${out.err}`));
    return out;
  }

  private static currentProxy(): http.HttpProxy | undefined {
    if (Http.proxyHost.length === 0 || Http.proxyPort <= 0) {
      return undefined;
    }
    try {
      return { host: Http.proxyHost, port: Http.proxyPort, exclusionList: [] } as http.HttpProxy;
    } catch (err) {
      return undefined;
    }
  }

  /**
   * 下载二进制文件（章节图片）到本地。
   *
   * ★ 必须用 `expectDataType: ARRAY_BUFFER`：STRING 模式会把二进制按文本解码，
   *   WebP/JPEG 立刻损坏（这是下载功能最容易踩的坑）。
   *   写入走 `fileIo.writeSync(fd, ArrayBuffer)`；传输层异常一律收敛成 `err`。
   */
  static async download(url: string, filePath: string,
    headers: Record<string, string> | undefined = undefined): Promise<HttpResult> {
    const out: HttpResult = new HttpResult();
    const t0: number = Date.now();
    // `file://` 源 = 复制本地文件（其他图源的页面先落到自己的缓存，再由下载队列搬进下载目录）
    if (url.startsWith('file://')) {
      return Http.copyLocal(url.substring(7), filePath);
    }
    let req: http.HttpRequest | undefined = undefined;
    const lane: HttpLane = await Http.lane();
    try {
      req = Http.use(lane);
      const h: Record<string, string> = { 'Accept': 'image/*' };
      const extra: Record<string, string> | undefined = headers;
      if (extra !== undefined) {
        const keys: string[] = Object.keys(extra);
        for (let i = 0; i < keys.length; i++) {
          h[keys[i]] = extra[keys[i]];
        }
      }
      // 其他图源图床只认 Referer（无 Referer → 403）。调用方没显式给就补上，
      // 免得任何一条漏传头的路径都变成"图全裂"。
      if (url.indexOf('hamreus.com') >= 0 && h['Referer'] === undefined) {
        h['Referer'] = 'https://www.manhua' + 'gui.com/';
      }
      const opts: http.HttpRequestOptions = {
        method: http.RequestMethod.GET,
        header: h,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: Http.CONNECT_TIMEOUT,
        readTimeout: Http.READ_TIMEOUT,
        followRedirects: true,
        usingCache: false
      } as http.HttpRequestOptions;
      const proxy: http.HttpProxy | undefined = Http.currentProxy();
      if (proxy !== undefined) {
        opts.usingProxy = proxy;
      }
      const resp: http.HttpResponse = await req.request(url, opts);
      out.status = resp.responseCode as number;
      const raw: string | Object | ArrayBuffer = resp.result;
      if (out.status >= 200 && out.status < 300
        && raw !== undefined && raw !== null && typeof raw === 'object') {
        const buf: ArrayBuffer = raw as ArrayBuffer;
        /*
         * ★★ **原子落盘**：先写 `<目标>.part`，验完再 rename 成目标名。
         *
         * 旧实现直接写目标文件，于是"传到一半断了/被系统掐了"会留下一个
         * **有 JPEG 文件头、但内容截断**的 `.jpg`：`fileOk()` 只看体积、
         * `Http.looksImage()` 只看前 12 字节，两边都判"这页没问题" ——
         * 可解码器读它就是失败。结果是：
         *   - 阅读器永远裂图（点重试也一样，因为文件"存在且像图片"）；
         *   - 后台补齐跳过它（`if (fileOk(file)) continue`）；
         *   - 用户看到的就是"前几页能看，后面的页怎么重试都下不下来"。
         * 现在写入过程对外不可见：要么是完整文件，要么什么都没有。
         */
        const tmp: string = `${filePath}.part`;
        out.body = `${buf.byteLength}`;
        if (buf.byteLength <= 0) {
          out.err = '响应体为空';
        } else {
          let wrote: boolean = false;
          const file = fileIo.openSync(tmp,
            fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
          try {
            fileIo.writeSync(file.fd, buf);
            wrote = true;
          } finally {
            fileIo.closeSync(file);
          }
          if (!wrote) {
            out.err = '写文件失败';
          } else if (!Http.looksImage(tmp) || Http.sizeOf(tmp) < 128) {
            /*
             * 图床"200 + HTML 错误页"是真实现的坑：状态码漂亮、字节数也有几百，
             * 按文件头验一次就能拦下来（下一轮会重下）。
             */
            out.err = '不是图片（图床返回了错误页）';
            Http.drop(tmp);
          } else {
            try {
              // 覆盖旧文件：先删再改名（部分文件系统 rename 不覆盖已存在的目标）
              if (fileIo.accessSync(filePath)) {
                fileIo.unlinkSync(filePath);
              }
              fileIo.renameSync(tmp, filePath);
              out.ok = true;
            } catch (err) {
              out.err = `落盘失败：${Http.friendly(err as ESObject)}`;
              Http.drop(tmp);
            }
          }
        }
      } else {
        out.err = `HTTP ${out.status}`;
      }
    } catch (err) {
      out.status = 0;
      out.ok = false;
      out.err = Http.friendly(err as ESObject);
    } finally {
      out.ms = Date.now() - t0;
      // 通道归还（不销毁！销毁就等于下一张图重新握手，见 `HttpLane` 的说明）
      Http.give(lane, out.status > 0);
    }
    Logger.d(TAG, `DOWNLOAD ${out.status} ${out.ms}ms ${Http.tail(url)}`
      + (out.ok ? ` ${out.body}B` : ` → ${out.err}`));
    return out;
  }

  /** 文件字节数（读不到返回 0） */
  private static sizeOf(path: string): number {
    try {
      const st: fileIo.Stat = fileIo.statSync(path);
      return st.size;
    } catch (err) {
      return 0;
    }
  }

  /** 删掉临时文件（失败忽略） */
  private static drop(path: string): void {
    try {
      if (fileIo.accessSync(path)) {
        fileIo.unlinkSync(path);
      }
    } catch (e) {
      // 删不掉也只是留个垃圾文件，下次同名会被 TRUNC 覆盖
    }
  }

  /**
   * 文件头嗅探：是不是一张真图片（JPEG/PNG/GIF/BMP/WebP/HEIF）。
   *
   * 只看前 12 字节，够用且几乎零成本。
   */
  static looksImage(path: string): boolean {
    let f: fileIo.File | undefined = undefined;
    try {
      f = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
      const buf: ArrayBuffer = new ArrayBuffer(12);
      const n: number = fileIo.readSync(f.fd, buf);
      if (n < 4) {
        return false;
      }
      const b: Uint8Array = new Uint8Array(buf, 0, n);
      if (b[0] === 0xFF && b[1] === 0xD8) {
        return true;                                              // JPEG
      }
      if (b[0] === 0x89 && b[1] === 0x50 && b[2] === 0x4E && b[3] === 0x47) {
        return true;                                              // PNG
      }
      if (b[0] === 0x47 && b[1] === 0x49 && b[2] === 0x46) {
        return true;                                              // GIF
      }
      if (b[0] === 0x42 && b[1] === 0x4D) {
        return true;                                              // BMP
      }
      if (n >= 12 && b[0] === 0x52 && b[1] === 0x49 && b[2] === 0x46 && b[3] === 0x46
        && b[8] === 0x57 && b[9] === 0x45 && b[10] === 0x42 && b[11] === 0x50) {
        return true;                                              // WebP
      }
      // HEIF/AVIF：容器前 4 字节是长度，接着是 `ftyp`
      if (n >= 12 && b[4] === 0x66 && b[5] === 0x74 && b[6] === 0x79 && b[7] === 0x70) {
        return true;
      }
      return false;
    } catch (err) {
      return false;
    } finally {
      if (f !== undefined) {
        try {
          fileIo.closeSync(f);
        } catch (e) {
          // 忽略
        }
      }
    }
  }

  /**
   * 本地文件复制（`file://` 源）。
   *
   * 为什么要有：其他图源的页面必须先落到应用自己的缓存（图床要 Referer，`Image` 带不了头），
   * 下载队列拿到的就是 `file://`。让它走同一套"下载"接口，下载流程一行都不用改。
   */
  private static copyLocal(srcPath: string, dstPath: string): HttpResult {
    const out: HttpResult = new HttpResult();
    const t0: number = Date.now();
    let src: fileIo.File | undefined = undefined;
    let dst: fileIo.File | undefined = undefined;
    // 同 `download`：先写临时名，成功后再改名（避免半截文件被当成好文件）
    const tmp: string = `${dstPath}.part`;
    try {
      src = fileIo.openSync(srcPath, fileIo.OpenMode.READ_ONLY);
      const st: fileIo.Stat = fileIo.statSync(srcPath);
      if (st.size <= 0) {
        out.err = '源文件为空';
        return out;
      }
      dst = fileIo.openSync(tmp,
        fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      const buf: ArrayBuffer = new ArrayBuffer(64 * 1024);
      while (true) {
        const got: number = fileIo.readSync(src.fd, buf);
        if (got <= 0) {
          break;
        }
        fileIo.writeSync(dst.fd, got === buf.byteLength ? buf : buf.slice(0, got));
      }
      fileIo.closeSync(dst);
      dst = undefined;
      if (fileIo.accessSync(dstPath)) {
        fileIo.unlinkSync(dstPath);
      }
      fileIo.renameSync(tmp, dstPath);
      out.status = 200;
      out.ok = true;
      out.body = `${st.size}`;
    } catch (err) {
      Http.drop(tmp);
      out.status = 0;
      out.ok = false;
      out.err = Http.friendly(err as ESObject);
    } finally {
      out.ms = Date.now() - t0;
      if (dst !== undefined) {
        try {
          fileIo.closeSync(dst);
        } catch (e) {
        }
      }
      if (src !== undefined) {
        try {
          fileIo.closeSync(src);
        } catch (e) {
        }
      }
    }
    return out;
  }

  private static friendly(err: ESObject): string {
    const e: Error = err as Error;
    const msg: string = (e !== undefined && e.message !== undefined) ? e.message : String(err);
    const code: number = (e !== undefined && (e as ESObject).code !== undefined) ? (e as ESObject).code as number : 0;
    const known: Record<string, string> = {
      '2300007': '无法连接服务器（DNS 解析失败）',
      '2300006': '无法解析主机名',
      '2300007 ': '',
      '2300028': '连接超时',
      '2300023': '写入数据失败',
      '2300025': '读取数据失败',
      '2300035': '响应超时'
    };
    const k: string = String(code);
    if (known[k] !== undefined && known[k].length > 0) {
      return `${known[k]}（code=${k}）`;
    }
    return code !== 0 ? `网络错误 code=${code}：${msg}` : `网络错误：${msg}`;
  }

  private static tail(url: string): string {
    const i: number = url.indexOf('/api/');
    return i >= 0 ? url.substring(i) : url;
  }
}