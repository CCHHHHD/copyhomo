import { hilog } from '@kit.PerformanceAnalysisKit';
import { fileIo } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';

const DOMAIN: number = 0x1A12;
const APP: string = 'Copy';

/**
 * 统一日志。
 *
 * hilog 单条有长度上限，这里截断到 800 字符避免被系统切成多行后丢失前缀。
 * 排查真机问题时的锚点日志一律走这里（统一前缀 `Copy.` 便于 hilog -x | Select-String "Copy."）。
 *
 * ★ 同时写一份到**内存环形缓冲**（`ring`）：设置页「导出诊断日志」靠它把用户现场的
 *   应用日志打包出来 —— hilog 只有"写"接口，应用内读不回来，想让用户把日志发出来
 *   就必须自己留一份。
 *
 * ★★ 并**定期落盘**（`files/applog.txt`，30 秒一次增量追加，512KB 满了从头部重写）：
 *   用户复现偶发问题后往往过一阵才想起来导出、中途还可能重启应用 —— 只留内存的话
 *   现场早没了（首份用户日志就是应用刚重启 51 条，历史全空）。启动时回读文件尾部
 *   `BOOT_TAIL` 行并打上 `[上次运行]` 前缀，跨重启可见。
 */
export class Logger {
  /**
   * 日志记录总开关（默认**关**；由设置页「日志记录」控制，持久化在 Prefs）。
   *
   * ★ 关闭时：内存环形缓冲 / 增量落盘 / 定时 flush **全部不启动**（零采集开销）——
   *   采集与落盘才是真正占资源的环节（每条日志要 Date 格式化 + 数组维护 + 30 秒 flush IO）。
   *   `hilog`（系统日志）仍写：它只是调用系统 API（微秒级）、不占我们的内存与磁盘，
   *   而且出问题时命令行 `hdc hilog` 还能抓到 —— 这是我们唯一保留的"底线日志"。
   */
  private static enabled: boolean = false;
  /** 内存环形缓冲：最近的日志（导出诊断用，逐行 "HH:mm:ss.SSS L Tag: msg"） */
  private static ring: Array<string> = [];
  private static readonly RING_MAX: number = 1500;
  /** 待落盘的增量（flush 后清空；与 ring 分离，不受其 shift 影响） */
  private static pend: Array<string> = [];
  private static logPath: string = '';
  private static persisting: boolean = false;
  /** 首次落盘成功/失败只各报一条（避免失败日志进 pend → 又失败 的循环） */
  private static flushOkLogged: boolean = false;
  private static flushErrLogged: boolean = false;
  private static readonly FILE_MAX: number = 512 * 1024;
  private static readonly BOOT_TAIL: number = 400;

  /**
   * 只记录日志文件的沙箱路径（EntryAbility.onCreate 调用，**不启动采集**）。
   * 真正的采集由 `setEnabled(true)` 打开 —— 默认关，避免任何无谓开销。
   */
  static initPersist(ctx: common.Context): void {
    try {
      Logger.logPath = `${ctx.filesDir}/applog.txt`;
    } catch (err) {
      Logger.w('Logger', `日志路径初始化失败：${Logger.errText(err as ESObject)}`);
    }
  }

  /** 日志记录开关（设置页调用；持久化在 AppSettings） */
  static setEnabled(on: boolean): void {
    if (Logger.enabled === on) {
      return;
    }
    Logger.enabled = on;
    if (on) {
      // 开启：回读上次运行尾部 + 启动落盘循环，从此刻开始记录
      try {
        Logger.loadTail();
      } catch (err) {
        // 回读失败不影响本次记录
      }
      Logger.persisting = Logger.logPath.length > 0;
      Logger.flushOkLogged = false;
      Logger.flushErrLogged = false;
      Logger.i('Logger', '日志记录已开启');
      Logger.flushLoop();
    } else {
      // 关闭：停循环、清缓冲（不留任何采集成本与内存占用）
      Logger.persisting = false;
      Logger.ring = [];
      Logger.pend = [];
    }
  }

  static isEnabled(): boolean {
    return Logger.enabled;
  }

  /** 启动时回读文件尾部（跨重启保留现场） */
  private static loadTail(): void {
    if (!fileIo.accessSync(Logger.logPath)) {
      return;
    }
    const text: string = fileIo.readTextSync(Logger.logPath);
    if (text.length === 0) {
      return;
    }
    const lines: Array<string> = text.split('\n');
    const from: number = lines.length > Logger.BOOT_TAIL ? lines.length - Logger.BOOT_TAIL : 0;
    let n: number = 0;
    for (let i = from; i < lines.length; i++) {
      if (lines[i].length > 0) {
        Logger.ring.push(`[上次运行] ${lines[i]}`);
        n++;
      }
    }
    Logger.i('Logger', `回读上次运行日志 ${n} 行（文件共 ${lines.length} 行）`);
  }

  private static flushLoop(): void {
    if (!Logger.persisting) {
      return;
    }
    setTimeout(() => {
      Logger.flush();
      Logger.flushLoop();
    }, 30000);
  }

  private static flush(): void {
    if (Logger.pend.length === 0 || Logger.logPath.length === 0) {
      return;
    }
    try {
      const chunk: string = Logger.pend.join('\n') + '\n';
      Logger.pend = [];
      let size: number = 0;
      try {
        size = fileIo.statSync(Logger.logPath).size;
      } catch (e) {
        size = 0;
      }
      if (size > Logger.FILE_MAX) {
        // 文件过大：用内存 ring 全量重写（天然只留最近的）
        const fr = fileIo.openSync(Logger.logPath,
          fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
        fileIo.writeSync(fr.fd, Logger.ring.join('\n') + '\n');
        fileIo.closeSync(fr);
        return;
      }
      const f = fileIo.openSync(Logger.logPath,
        fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.APPEND);
      fileIo.writeSync(f.fd, chunk);
      fileIo.closeSync(f);
      if (!Logger.flushOkLogged) {
        Logger.flushOkLogged = true;
        Logger.i('Logger', `日志首次落盘成功：${Logger.logPath}`);
      }
    } catch (err) {
      // 落盘失败不阻塞（下轮再试）——但失败只报一次，避免"失败日志进 pend → 又失败"的循环
      if (!Logger.flushErrLogged) {
        Logger.flushErrLogged = true;
        Logger.w('Logger', `日志落盘失败（仅内存日志）：${Logger.errText(err as ESObject)}`);
      }
    }
  }

  /** 诊断用：日志文件当前状态（"存在 N 字节 / 不存在"） */
  static fileState(): string {
    if (Logger.logPath.length === 0) {
      return '未初始化';
    }
    try {
      if (!fileIo.accessSync(Logger.logPath)) {
        return '文件不存在（尚未落盘成功）';
      }
      return `${fileIo.statSync(Logger.logPath).size} 字节`;
    } catch (err) {
      return `读取失败 ${Logger.errText(err as ESObject)}`;
    }
  }

  static i(tag: string, msg: string): void {
    const text: string = Logger.clip(msg);
    hilog.info(DOMAIN, `${APP}.${tag}`, '%{public}s', text);
    Logger.push('I', tag, text);
  }

  static w(tag: string, msg: string): void {
    const text: string = Logger.clip(msg);
    hilog.warn(DOMAIN, `${APP}.${tag}`, '%{public}s', text);
    Logger.push('W', tag, text);
  }

  static e(tag: string, msg: string): void {
    const text: string = Logger.clip(msg);
    hilog.error(DOMAIN, `${APP}.${tag}`, '%{public}s', text);
    Logger.push('E', tag, text);
  }

  static d(tag: string, msg: string): void {
    const text: string = Logger.clip(msg);
    hilog.debug(DOMAIN, `${APP}.${tag}`, '%{public}s', text);
    Logger.push('D', tag, text);
  }

  private static clip(msg: string): string {
    if (msg === undefined || msg === null) {
      return '';
    }
    return msg.length > 800 ? `${msg.substring(0, 800)}…(len=${msg.length})` : msg;
  }

  // ---------------------------------------------------------------- 环形缓冲

  private static push(level: string, tag: string, msg: string): void {
    // ★ 总开关：关闭时零采集（ring/pend 都不碰）—— hilog 已在调用方写好
    if (!Logger.enabled) {
      return;
    }
    const d: Date = new Date();
    const line: string = `${Logger.pad(d.getHours())}:${Logger.pad(d.getMinutes())}:${Logger.pad(d.getSeconds())}`
      + `.${Logger.pad3(d.getMilliseconds())} ${level} ${tag}: ${msg}`;
    Logger.ring.push(line);
    if (Logger.ring.length > Logger.RING_MAX) {
      Logger.ring.shift();
    }
    // 增量落盘缓冲（每 30 秒 flush 一次）
    if (Logger.pend.length < 2000) {
      Logger.pend.push(line);
    }
  }

  private static pad(n: number): string {
    return n < 10 ? `0${n}` : `${n}`;
  }

  private static pad3(n: number): string {
    if (n < 10) {
      return `00${n}`;
    }
    return n < 100 ? `0${n}` : `${n}`;
  }

  /** 导出诊断用：日志缓冲的只读快照（按时间正序） */
  static snapshot(): Array<string> {
    return Logger.ring.slice();
  }

  /** 导出诊断用：当前缓冲条数 */
  static ringCount(): number {
    return Logger.ring.length;
  }

  /** 从任意异常对象里安全取出一条可读文本（ArkTS 里 catch 到的是 unknown） */
  static errText(err: ESObject): string {
    if (err === undefined || err === null) {
      return 'unknown';
    }
    const e: Error = err as Error;
    if (e !== undefined && e.message !== undefined) {
      return e.message;
    }
    return String(err);
  }
}
