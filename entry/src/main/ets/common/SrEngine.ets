import { image } from '@kit.ImageKit';
import { fileIo } from '@kit.CoreFileKit';
import { taskpool } from '@kit.ArkTS';
import { imageSuperResolution, visionBase } from '@kit.CoreVisionKit';
import { Logger } from './Logger';
import { srAiPageTask } from './SrAiWorker';
import sr from 'libentry.so';

const TAG: string = 'Sr';

/** 单张超分的结果 */
export class SrOutcome {
  ok: boolean = false;
  err: string = '';
  /** 实际生效倍率（可能因安全上限自动降档） */
  effectiveScale: number = 0;
  costMs: number = 0;
}

/** TaskPool 单页 AI 任务的结果（协议见 `SrAiWorker.srAiPageTask` 的文件头） */
class SrWorkerResult {
  /** OK / FAIL / ENV / BROKEN / ERR */
  kind: string = '';
  /** FAIL=最后一条自检 detail；ENV/BROKEN/ERR=原因文本 */
  detail: string = '';

  constructor(kind: string, detail: string) {
    this.kind = kind;
    this.detail = detail;
  }
}

/** AI 产物自检结论（也用于日志：把数字打出来，便于按机型校准阈值） */
class AiVerdict {
  ok: boolean = false;
  /** 整页相关系数（低通栅格上的皮尔逊相关，零位移） */
  rAll: number = 0;
  /** 横带相关系数（`CHECK_BANDS` 条横带**取最差**；空白/纯色带跳过） */
  rH: number = 0;
  /** 竖带相关系数（`CHECK_BANDS` 条竖带**取最差**；空白/纯色带跳过） */
  rV: number = 0;
  /** 平均亮度差（0–255） */
  meanAbs: number = 0;
  /** 本次产物（裁掉补边后）的**实测**尺寸（0 = 没测到；进日志用） */
  outW: number = 0;
  outH: number = 0;
  /** 自检自身耗时（ms，进日志：确认这套判据不吃时间） */
  checkMs: number = 0;
  /** 一句话摘要（进日志） */
  detail: string = '';
}

/**
 * 一次 AI 会话（CoreVisionKit 的 `ImageSRAnalyzer`）：**一个页面内复用**，页面结束再 destroy。
 *
 * ★ 为什么要这个类（两条都是真机上踩出来的）：
 *  ① SDK 的 `resp.pixelMap` 必须在 **analyzer 还活着**的时候使用完毕。之前的写法是
 *     `try { return resp.pixelMap } finally { await analyzer.destroy() }` —— `finally` 先执行、
 *     analyzer 先销毁，调用方拿到 PixelMap 再去编码/自检，中间隔着一个"服务已销毁、显存/映射已归还"
 *     的窗口（真机表现：产物出现横向条带的错位复制）。
 *  ② 官方社区（《手把手带你解决 HarmonyOS 图像超分的大图与内存问题》，51CTO 镜像
 *     https://ost.51cto.com/posts/55252 ）点名"每张图 create → process → destroy"是不推荐的反模式，
 *     应该是"进入批处理 create、批内串行 process 多次、结束 destroy"。
 *     同一页最多 3 次尝试（首次 + 重试），这条依旧是必须的。
 */
class AiSession {
  private analyzer: imageSuperResolution.ImageSRAnalyzer | undefined = undefined;
  private broken: boolean = false;

  /** 首次使用时创建 analyzer；创建失败 = 本次会话不可用（调用方落回 GPU） */
  async ensure(): Promise<boolean> {
    if (this.broken) {
      return false;
    }
    if (this.analyzer !== undefined) {
      return true;
    }
    try {
      this.analyzer = await imageSuperResolution.ImageSRAnalyzer.create();
      return true;
    } catch (err) {
      this.broken = true;
      Logger.w(TAG, `AI 超分服务创建失败（本页回退 GPU）：${Logger.errText(err as ESObject)}`);
      return false;
    }
  }

  /** 本次会话是否还有效（服务异常后不再尝试） */
  isUsable(): boolean {
    return !this.broken;
  }

  /** 跑一块：成功返回产物 PixelMap（用完由调用方 release），失败返回 undefined */
  async process(pm: image.PixelMap): Promise<image.PixelMap | undefined> {
    if (!await this.ensure()) {
      return undefined;
    }
    const analyzer: imageSuperResolution.ImageSRAnalyzer | undefined = this.analyzer;
    if (analyzer === undefined) {
      return undefined;
    }
    try {
      const imageData: visionBase.ImageData = { pixelMap: pm };
      const request: visionBase.Request = { inputData: imageData };
      const resp: imageSuperResolution.ISPResponse = await analyzer.process(request);
      // 注意：这里**不能** destroy —— 产物的编码与自检都还没做（analyzer 由 destroy() 统一收尾）
      return resp.pixelMap;
    } catch (err) {
      Logger.w(TAG, `AI 推理失败（本页回退 GPU）：${Logger.errText(err as ESObject)}`);
      this.broken = true;
      return undefined;
    }
  }

  /** 会话结束：销毁 analyzer（幂等） */
  async destroy(): Promise<void> {
    const a: imageSuperResolution.ImageSRAnalyzer | undefined = this.analyzer;
    this.analyzer = undefined;
    if (a !== undefined) {
      try {
        await a.destroy();
      } catch (err) {
        // 服务已退出就算了
      }
    }
  }
}

/**
 * 喂给 AI 的输入：**原图本身**（原尺寸、不重采样、不补边、不裁切）。
 *
 * ★ v10 起不再补边、不再缩放：v3 曾按"分辨率要对齐 4/8/16/32 的倍数"的假说把画布补齐到 32 的
 * 倍数，当轮实测就把它证伪了一半（对齐后错乱照旧、同尺寸页有好有坏）；开发文档口径也只写了
 * "输入原图最大尺寸 2048×2048"，没有任何对齐要求。所以喂进去的就是原图，产物按**实测**尺寸使用。
 */
/**
 * ★ 一次 AI 尝试的产物（v9）：自检不再"把产物编码成 JPEG 再解码回来"（真机单次 232ms~1.4s、
 * 整页最大 6.4s，是当前卡顿主因），而是把产物像素**读回内存**直接缩放比对。
 *
 * `buf` 是产物的原始像素（RGBA，`w`×`h`），来自 `SrEngine` 的**缓冲复用池**：
 * 下一次"读回像素"可能覆盖它，所以必须在下次尝试之前用完（比对是同步的，安全）。
 * 极端尺寸下 `buf` 会是 undefined（那时走的是老的"编码+解码自检"）。
 */
class AiAttempt {
  pm: image.PixelMap;
  buf: ArrayBuffer | undefined;
  w: number;
  h: number;

  constructor(pm: image.PixelMap, buf: ArrayBuffer | undefined, w: number, h: number) {
    this.pm = pm;
    this.buf = buf;
    this.w = w;
    this.h = h;
  }
}

class AiInput {
  /** 喂给 AI 的 PixelMap（**原图**，不补边、不重采样） */
  pm: image.PixelMap;
  /** 内容宽高（= 源图宽高） */
  cw: number;
  ch: number;
  /** 输入画布宽高（**实测**值，不是算出来的） */
  aw: number;
  ah: number;
  /** 画布是否由本对象持有（需要 release）；原图是"借来的"，恒 false */
  owned: boolean;

  constructor(pm: image.PixelMap, cw: number, ch: number, aw: number, ah: number, owned: boolean) {
    this.pm = pm;
    this.cw = cw;
    this.ch = ch;
    this.aw = aw;
    this.ah = ah;
    this.owned = owned;
  }

  /** 释放画布（幂等；原图这种"借来的"不会释放） */
  release(): void {
    if (!this.owned) {
      return;
    }
    this.owned = false;
    try {
      this.pm.release();
    } catch (err) {
      // 已释放过就算了
    }
  }
}

/**
 * GPU 超分引擎（bicubic + 边缘锐化，离屏 GLES，见 `cpp/sr_engine.cpp`）。
 *
 * 分工：解码/编码用系统 image 框架（ArkTS 侧），像素搬运用 NAPI 零拷贝；
 * GPU 只负责"重采样 + 锐化"这一步——整图直出、任意倍率。
 *
 * 内存：单张峰值 ≈ 输出 3 份（ArrayBuffer + PixelMap + 编码缓冲）。
 * **不设自拟的输出像素上限**（原先的 `MAX_OUT_PIXELS = 24M` 会在大页上把倍率降到 3.6x，
 * 还逼着固定 4x 的 AI 只能吃缩小过的输入）：现在按请求倍率直出——4x 的 1127×1600 就是
 * 4508×6400（≈2885 万像素、RGBA 约 115MB），OOM 风险交给设备与调用方的队列去扛。
 *
 * ## 4x 档的 AI 路径（CoreVisionKit 系统超分）与"自检"
 *
 * 只有 4x 档会先试系统 AI 超分（`imageSuperResolution`，NPU 推理、固定 4x）。
 * 真机实测过两类问题，所以这里的纪律是"**AI 产物没验过就不许发布**"：
 *
 * 1. **放行条件只有一条**：整页任一边 ≤ `AI_MAX_SIDE`(2048) 就把**原图**喂给 AI
 *    （不预缩放、不补边、不裁切、不重采样，内容零像素损失），产物正好是输入的 4 倍
 *    （1127×1600 → 4508×6400）。日志里**每个尺寸都是实测的**（源、AI 产物各自 `getImageInfo`）。
 *    —— v10 起去掉了两层历史包袱：v3 的"补齐到 32 的倍数"（对齐假说，当轮就被实测证伪一半：
 *    对齐后错乱照旧、同尺寸页有好有坏）与 v6 的"切 2×2 块分别喂 AI 再拼接"（块级失败率降到
 *    5.6%，代价是 2.8 倍耗时与拼接/块兜底一大堆复杂度）。用户拍板：回归整图输入，
 *    除文档口径的输入上限（2048）外不再自作聪明。
 * 2. **产物内容错乱**：真机上 AI 产物出现过"横向条带内的内容被错位复制"（硬边界、
 *    条带间内容正常）。关键观察：**同尺寸页有好有坏，而且同一页不同次跑的好坏会换人**
 *    ⇒ 与输入尺寸**无关**，是 AI 这一步本身不稳定，用尺寸阈值规避不了。
 *    所以：`verifyBuf()` 把产物像素缩回原图尺寸、按 8×8 低通网格与原图比相关
 *    （整页 r、16 条横带/竖带**取最差** r、平均亮度差 —— **第一版口径**，阈值见 `AI_R_ALL`），
 *    不过关就**重试**（利用这种随机性，最多 `AI_ATTEMPTS` 次），试满仍不过才丢弃、改走 GPU；
 *    连续 `AI_MAX_FAILS` 张不过关就**进冷却**（2/4/6 页递增、封顶，到点自动再试；成功一张即清零，
 *    v15 起不再整批停用——服务坏档是一阵一阵的，一刀切会把服务恢复后的页也降级）。
 *
 * 阈值是按第一版口径用真机产物对校准的（`o2.jpg` 892×1280 原图 vs `s4.jpg` 3568×5120 的 4x
 * 产物）：正确产物 整页 r≈0.99999、分带 r=1.0、平均差 0.16；把一条横带整体平移 3% 页宽后
 * 最差分带 r=0.94（10% 时 0.88、30% 时 0.57），竖带同理。
 *
 * 历史沿革（v5 位移判据 / v6 分块 / v7 细网格 / v9.1 垃圾快退）随 v10 一并撤掉，判据与日志
 * 格式回到第一版；保留的只有"工程"侧的改造：v9 的自检内存化（读回像素直接比，不再编码+解码）、
 * v8/v9 的性能与保活设施（C++ 重活、异步 GPU、长时任务、看门狗）、失败重试与连续失败停用。
 */
export class SrEngine {
  /**
   * ★ 当前阶段 + 进入时刻：只给"主线程看门狗"（`SrWatchdog`）用。
   *
   * 背景（用户反馈）：超分一开，应用内就卡到几乎什么都做不了。为了定位到底是哪一步在冻结
   * 主线程，每进一个重活阶段就 `mark()` 一次；看门狗发现主线程卡顿超过阈值时，日志里带上
   * "卡的是哪个阶段、这个阶段已经跑了多久"，下一次真机日志就能直接指出元凶。
   * 纯记账，不改流程、不抛异常。
   */
  /**
   * 应用是否在前台（v9.1）：后台 CPU 会被系统限流（真机实测同一台机器上"自检"前台 0.36s、
   * 后台 1.15s，单次卡顿前台 0.5s、后台 1.7~2.1s），所以日志必须能分开看前台/后台，
   * 否则"超分很卡"的结论会被后台限流的数字带偏。
   */
  static foreground: boolean = true;

  /** 前后台切换（由 EntryAbility 调）：只记日志并把状态留给看门狗分类统计 */
  static setForeground(fg: boolean): void {
    if (SrEngine.foreground === fg) {
      return;
    }
    SrEngine.foreground = fg;
    Logger.i(TAG, fg ? '切回前台（系统不再限流后台负载，超分速度恢复）'
      : '切到后台（系统会限流后台 CPU，超分会明显变慢；长时任务保证超分不被杀）');
  }

  static stage: string = '空闲';
  static stageAt: number = 0;

  /** 标记当前阶段（看门狗读它；调用点都是重活前后，开销可忽略） */
  static mark(name: string): void {
    SrEngine.stage = name;
    SrEngine.stageAt = Date.now();
  }
  /** AI（CoreVisionKit）输入边长上限（SDK 声明里没有这条约束，是本地守卫值；真机 1127x1600 实测可跑） */
  private static readonly AI_MAX_SIDE: number = 2048;

  /** 自检低通块边长（源图像素）与分带数 */
  private static readonly CHECK_GRID: number = 8;
  private static readonly CHECK_BANDS: number = 16;

  /**
   * 自检判据（**第一版口径**，v10 起恢复；v5~v9 的位移/细网格/垃圾判据已撤掉，理由见类头注释）。
   *
   * 口径：
   *  ① 整页皮尔逊相关 `rAll`（零位移）≥ `AI_R_ALL`；
   *  ② `CHECK_BANDS`(16) 条横带、16 条竖带各**取最差**（空白/纯色带跳过），横竖两向的最差值 ≥ `AI_R_BAND`；
   *  ③ 平均亮度差 ≤ `AI_MEAN_ABS`。
   * 阈值用真机产物对校准（正确产物 0.99999 / 1.0 / 平均差 0.16；横带平移 3% 页宽 → 最差分带 0.94）。
   */
  private static readonly AI_R_ALL: number = 0.995;
  private static readonly AI_R_BAND: number = 0.96;
  private static readonly AI_MEAN_ABS: number = 12;

  /** 同一页最多试几次 AI（= 首次 + 2 次重试）：这台机器上 AI 错乱是**随机**的（同一页不同次跑、好坏会换人） */
  private static readonly AI_ATTEMPTS: number = 3;

  /**
   * ★ 自检"内存化"的体积上限（v9）：产物像素不超过这个字节数时，把像素读回内存直接缩放比对；
   * 超过就退回"编码落盘 + 解码回来验"（慢，但只有极端尺寸会走到）。
   * 整页 4x 产物最大约 210MB（2048×1600 的 4x = 8192×6400 ≈ 52M 像素）；256MB 覆盖文档口径下
   * 的绝大多数页面（含 1127×1600 这类常见的 115MB 产物），避免它们退回慢路径；
   * 2048×2048 这种极端方图（4x 产物 268MB）仍会走编码+解码自检。
   */
  private static readonly AI_VERIFY_MAX_BYTES: number = 256 * 1024 * 1024;

  /**
   * ★ 缓冲复用池（v9）：一次尝试要读回几十~一百多 MB 的产物像素（整页 4x 最大 210MB），
   * 每次都 `new ArrayBuffer` 会让 GC 反复长停顿（日志里那些"解释不了的 1.6~2.2s 卡顿"疑似就是它）。
   * 这里按**字节数精确匹配**复用（同一页尺寸反复出现，命中率很高），每页结束清空，不长期占内存。
   * 只放"读回像素/缩放目标"这种顺序使用的缓冲，绝不放交给 PixelMap 当底层存储的那种。
   */
  private static poolBytes: Array<number> = [];
  private static poolBufs: Array<ArrayBuffer> = [];

  /** 每页开头清空复用池（页面尺寸会变，留着没意义还占内存） */
  static poolReset(): void {
    SrEngine.poolBytes = [];
    SrEngine.poolBufs = [];
  }

  private static poolGet(bytes: number): ArrayBuffer {
    for (let i = 0; i < SrEngine.poolBytes.length; i++) {
      if (SrEngine.poolBytes[i] === bytes) {
        return SrEngine.poolBufs[i];
      }
    }
    const b: ArrayBuffer = new ArrayBuffer(bytes > 0 ? bytes : 4);
    if (SrEngine.poolBytes.length >= 6) {
      SrEngine.poolBytes.shift();
      SrEngine.poolBufs.shift();
    }
    SrEngine.poolBytes.push(bytes);
    SrEngine.poolBufs.push(b);
    return b;
  }

  /** 失败特征串：判断"这一次跟上一次是不是一模一样"（一样就没必要再试，真机日志里见过整串数字完全相同） */
  private static verdictSig(v: AiVerdict): string {
    return `${v.ok}|${v.rAll.toFixed(4)}|${v.rH.toFixed(3)}|${v.rV.toFixed(3)}|${v.meanAbs.toFixed(1)}`;
  }

  /**
   * 连续这么多张 AI 产物没过自检 → **冷却**（不是整批停用）。
   *
   * ★ v15：原逻辑是"连续 3 张不过关就停用到本次运行结束"，但真机数据表明 **AI 服务的坏档是
   * "一阵一阵"的**（同一天里有的轮次几乎全过、有的轮次连着几页全坏）——一刀切停用会把
   * 服务恢复后的页面也全部降级（14:37 日志：尼古喵喵连着 3 页坏 → 后 11 页全 GPU）。
   * 现在改成"冷却 N 页后再试"：冷却期间页面走 GPU（止损），冷却结束自动再试一页（吃恢复红利）；
   * 再次连败则冷却时长递增（2 → 4 → 6 页封顶），成功一张即清零。
   */
  private static readonly AI_MAX_FAILS: number = 3;
  /** 冷却起始时长（页）与递增上限：第 1 次冷却 2 页，之后 4、6 页封顶 */
  private static readonly AI_COOLDOWN_BASE: number = 2;
  private static readonly AI_COOLDOWN_MAX: number = 6;

  /** 本次运行内 AI 是否已停用（设备/服务层面不可用，如系统不支持、主线程兜底路径也失败） */
  private static aiBroken: boolean = false;

  /**
   * 本次运行内 TaskPool 的 AI 任务是否已判定不可用（工作线程里创建不了分析器 / 提交失败）——
   * 一旦置位，后续页面改走主线程旧路径（`aiSinglePage`），不再反复试 TaskPool。
   */
  private static aiWorkerBroken: boolean = false;

  /**
   * 本次运行内异步 GPU（napi 工作线程跑 GL）是否已确认不可用：真机上 100% 失败（驱动不允许），
   * 首败即记住——后续 GPU 一律直接走同步版，少一次白试、少一半日志噪音。
   */
  private static gpuAsyncBroken: boolean = false;

  /**
   * 本次运行内 AI 推理**连续**异常次数：瞬时的超时/服务繁忙不一次就放弃
   * （社区材料第 2 条坑：超时后可能返回未完成数据——重试是官方建议的应对）；连续 2 次触发冷却。
   */
  private static aiProcFails: number = 0;

  /** 本次运行内 AI 产物**连续**没过自检的张数（成功即归零） */
  private static aiFails: number = 0;

  /** 冷却剩余页数（>0 时这些页直接走 GPU，到 0 自动再试一页） */
  private static aiCooldownLeft: number = 0;
  /** 已触发过几次冷却（决定下次冷却时长：2/4/6 页递增） */
  private static aiCooldownStage: number = 0;

  /** 超分强度随倍率缓降：低倍率给"提锐"，高倍率防"过冲"（配合 shader 里的边缘加权） */
  static sharpenFor(scale: number): number {
    const v: number = 0.62 - (scale - 1.5) * 0.06;
    return v < 0.3 ? 0.3 : (v > 0.62 ? 0.62 : v);
  }

  /** 有产物成功发布：清零全部"连续失败"计数与冷却进度（服务恢复即从此全速） */
  private static noteAiPass(): void {
    SrEngine.aiFails = 0;
    SrEngine.aiProcFails = 0;
    SrEngine.aiCooldownLeft = 0;
    SrEngine.aiCooldownStage = 0;
  }

  /** 进冷却：接下来 N 页走 GPU（N 随触发次数递增、封顶），到点自动再试一页 */
  private static enterCooldown(reason: string): void {
    SrEngine.aiCooldownStage += 1;
    let cd: number = SrEngine.AI_COOLDOWN_BASE * SrEngine.aiCooldownStage;
    if (cd > SrEngine.AI_COOLDOWN_MAX) {
      cd = SrEngine.AI_COOLDOWN_MAX;
    }
    SrEngine.aiCooldownLeft = cd;
    SrEngine.aiFails = 0;
    SrEngine.aiProcFails = 0;
    Logger.w(TAG, `${reason} → AI 冷却 ${cd} 页后再试（服务坏档是一阵一阵的，不再整批停用；期间页面走 GPU）`);
  }

  /** 整页都没能拿到可用 AI 产物：累加"连续失败"，达上限进冷却（而不是停用到运行结束） */
  private static noteAiFail(lastDetail: string): void {
    SrEngine.aiFails += 1;
    if (SrEngine.aiFails >= SrEngine.AI_MAX_FAILS) {
      SrEngine.enterCooldown(`AI 已连续 ${SrEngine.AI_MAX_FAILS} 张未通过自检（最后一次 ${lastDetail}）`);
    }
  }

  /**
   * 本页是否可以试 AI：冷却期内直接跳过（每页递减；日志带尺寸与剩余页数，便于对账）。
   * 注意调用点必须在尺寸检查**之后**——只有"本来会走 AI 的页"才消耗冷却额度。
   */
  private static aiReady(srcW: number, srcH: number, dstW: number, dstH: number): boolean {
    if (SrEngine.aiCooldownLeft > 0) {
      SrEngine.aiCooldownLeft -= 1;
      Logger.i(TAG, `4x ${srcW}x${srcH}：AI 冷却中（还剩 ${SrEngine.aiCooldownLeft} 页），本页走 GPU 管线（${dstW}x${dstH}）`);
      return false;
    }
    return true;
  }

  /** 新一批超分开头：重置 AI 健康状态（"坏档是一阵一阵的"，新一批重新给机会；aiBroken 保持不动） */
  static resetAiHealth(): void {
    SrEngine.aiFails = 0;
    SrEngine.aiProcFails = 0;
    SrEngine.aiCooldownLeft = 0;
    SrEngine.aiCooldownStage = 0;
  }

  /**
   * 准备 AI 的输入：**原图本身**（原尺寸、不重采样、不补边、不裁切）。
   *
   * 尺寸一律**实测后再用**（`getImageInfo`）——"框架是不是按我们说的尺寸给的"从此可观测。
   * 任何一步失败都返回 undefined，由调用方落回 GPU 管线。
   */
  private static async buildAiInput(basePm: image.PixelMap,
    srcW: number, srcH: number): Promise<AiInput | undefined> {
    try {
      const aInfo: image.ImageInfo = await basePm.getImageInfo();
      if (aInfo.size.width !== srcW || aInfo.size.height !== srcH) {
        Logger.w(TAG, `AI 输入：源图声明 ${srcW}x${srcH}，实测 ${aInfo.size.width}x${aInfo.size.height}（按实测用）`);
      }
      const input: AiInput = new AiInput(basePm, srcW, srcH, aInfo.size.width, aInfo.size.height, false);
      Logger.i(TAG, `AI 输入 源${srcW}x${srcH}（原图，不缩放、不补边）`);
      return input;
    } catch (err) {
      Logger.w(TAG, `AI 输入准备失败，本页走 GPU 管线：${Logger.errText(err as ESObject)}`);
      return undefined;
    }
  }

  /**
   * 跑"一次"AI 尝试：推理 → 实测产物尺寸 → **读回像素做内存自检**。
   *
   * `inp` 是这页的输入（**原图**，`buildAiInput` 的产物），`srcBuf` 是整页源像素
   * （自检拿它当基准）。
   * 自检通过 → 返回 `AiAttempt`（产物 PixelMap + 已读回的内存像素；调用方用完 `release()`）；
   * 不通过 → 返回 undefined，自检结论写在 `v` 里供调用方打日志。
   * **只有自检通过才会编码落盘**（v9 改动：以前是每次尝试都写一份 JPEG、再解码回来验，白写又慢）。
   * analyzer 由 `session` 持有，页面结束才 `destroy()` —— 产物必须在它活着时用完。
   */
  private static async aiAttemptOnce(session: AiSession, inp: AiInput, srcBuf: ArrayBuffer,
    cw: number, ch: number, tmpPath: string, v: AiVerdict): Promise<AiAttempt | undefined> {
    let pm: image.PixelMap | undefined = undefined;
    try {
      const aiT0: number = Date.now();
      SrEngine.mark('AI 推理');
      pm = await session.process(inp.pm);
      const aiMs: number = Date.now() - aiT0;
      if (pm === undefined) {
        v.ok = false;
        v.detail = 'AI 服务异常';
        return undefined;
      }
      // ★ 先量 AI 产物的真实尺寸（旧日志里的尺寸全是按公式算的，从没量过）
      const pInfo: image.ImageInfo = await pm.getImageInfo();
      const pw: number = pInfo.size.width;
      const ph: number = pInfo.size.height;
      const expW: number = inp.aw * 4;
      const expH: number = inp.ah * 4;
      if (pw !== expW || ph !== expH) {
        Logger.w(TAG, `AI 产物尺寸与预期不符：输入 ${inp.aw}x${inp.ah} 预期 ${expW}x${expH}，实测 ${pw}x${ph}（${SrEngine.r3(pw / inp.aw)}x/${SrEngine.r3(ph / inp.ah)}x，按实测使用）`);
      }
      const oInfo: image.ImageInfo = await pm.getImageInfo();
      v.outW = oInfo.size.width;
      v.outH = oInfo.size.height;
      const prepMs: number = Date.now() - aiT0;
      const pixels: number = v.outW * v.outH * 4;
      let buf: ArrayBuffer | undefined = undefined;
      if (pixels > 0 && pixels <= SrEngine.AI_VERIFY_MAX_BYTES) {
        // ★ 主路径：读回像素（异步）+ C++ 面积平均缩放 + 低通相关比对。不再编码、不再解码。
        const vt0: number = Date.now();
        const got: ArrayBuffer = SrEngine.poolGet(pixels);
        await pm.readPixelsToBuffer(got);
        const readMs: number = Date.now() - vt0;
        SrEngine.mark('自检（缩放+比对）');
        SrEngine.verifyBuf(got, v.outW, v.outH, srcBuf, cw, ch, v);
        buf = got;
        Logger.i(TAG, `AI 尝试 ${inp.cw}x${inp.ch} → ${v.outW}x${v.outH}：推理 ${aiMs}ms（含测量 ${prepMs}ms）／回读 ${readMs}ms／缩放+比对 ${Date.now() - vt0 - readMs}ms`);
      } else {
        // 极端尺寸兜底：老路（编码落盘 → 解码回来验），很慢，但只在这种页面上发生
        Logger.w(TAG, `AI 产物 ${v.outW}x${v.outH}（${Math.round(pixels / 1048576)}MB）超内存自检上限 ${Math.round(SrEngine.AI_VERIFY_MAX_BYTES / 1048576)}MB，退回编码+解码自检（这一张会明显变慢）`);
        const vt0: number = Date.now();
        SrEngine.mark('编码落盘');
        SrEngine.removeQuiet(tmpPath);
        await SrEngine.packAndWrite(pm, tmpPath);
        SrEngine.mark('自检（解码+比对）');
        await SrEngine.verifyAi(pm, tmpPath, srcBuf, cw, ch, v);
        Logger.i(TAG, `AI 尝试 ${inp.cw}x${inp.ch} → ${v.outW}x${v.outH}：推理 ${aiMs}ms／编码+解码自检 ${Date.now() - vt0}ms`);
      }
      if (!v.ok) {
        SrEngine.removeQuiet(tmpPath);
        pm.release();
        return undefined;
      }
      return new AiAttempt(pm, buf, v.outW, v.outH);
    } catch (err) {
      v.ok = false;
      v.detail = `AI 产物测量/读取失败：${Logger.errText(err as ESObject)}`;
      Logger.w(TAG, v.detail);
      if (pm !== undefined) {
        try {
          pm.release();
        } catch (e) {
          // 已释放就算了
        }
      }
      SrEngine.removeQuiet(tmpPath);
      return undefined;
    }
  }

  /**
   * 把"一页 4x AI 超分"整段交给 TaskPool 工作线程（`SrAiWorker.srAiPageTask`）：
   * 推理 / 回读 / 缩放自检 / 编码全在 worker 里跑 —— 这是"超分时应用内卡顿"的最后一个大件
   * （真机看门狗：一次 AI 尝试 = 一次主线程冻结 0.6~1.4s）。
   *
   * 日志：worker 不能直接写 Logger（跨线程），日志行随返回值带回，这里按原格式回放，
   * 导出日志保持连续。任何提交/执行异常都当作"环境不可用"（ENV）交给调用方兜底。
   */
  private static async runAiWorkerTask(srcPath: string, dstPath: string): Promise<SrWorkerResult> {
    const t: taskpool.Task = new taskpool.Task(srAiPageTask, srcPath, dstPath);
    const res: Object = await taskpool.execute(t);
    const text: string = res as string;
    const lines: Array<string> = text.split('\n');
    const status: string = lines.length > 0 ? lines[0] : 'ERR';
    let detail: string = '';
    let logFrom: number = 1;
    if (status === 'FAIL' || status === 'ENV' || status === 'BROKEN' || status === 'ERR') {
      detail = lines.length > 1 ? lines[1] : '';
      logFrom = 2;
    }
    for (let i = logFrom; i < lines.length; i++) {
      const ln: string = lines[i];
      if (ln.length <= 2) {
        continue;
      }
      const msg: string = ln.substring(2);
      if (ln.charAt(0) === 'w') {
        Logger.w(TAG, msg);
      } else {
        Logger.i(TAG, msg);
      }
    }
    return new SrWorkerResult(status, detail);
  }

  /**
   * 整页 AI 路径（**主线程后备**：TaskPool 不可用时的探针/兜底；正常都走 worker）。
   * 整页按原尺寸喂 AI，自检通过才发布。
   * 不过关就重试（同一页不同次跑的好坏会换人），试满 `AI_ATTEMPTS` 次仍不过就返回 false，
   * 由调用方落到 GPU 管线。返回 true = 已经发布好产物（`out` 已填好）。
   */
  private static async aiSinglePage(session: AiSession, basePm: image.PixelMap, srcBuf: ArrayBuffer,
    srcW: number, srcH: number, dstPath: string, eff: number, t0: number, out: SrOutcome): Promise<boolean> {
    const inp: AiInput | undefined = await SrEngine.buildAiInput(basePm, srcW, srcH);
    if (inp === undefined) {
      return false;
    }
    if (inp.aw > SrEngine.AI_MAX_SIDE || inp.ah > SrEngine.AI_MAX_SIDE) {
      Logger.i(TAG, `4x ${srcW}x${srcH}：实测输入 ${inp.aw}x${inp.ah} 超 AI 上限 ${SrEngine.AI_MAX_SIDE}，跳过 AI 走 GPU 管线`);
      inp.release();
      return false;
    }
    const tmpPath: string = dstPath + '.ai';
    let lastDetail: string = '';
    try {
      let prevSig: string = '';
      for (let k = 0; k < SrEngine.AI_ATTEMPTS; k++) {
        const v: AiVerdict = new AiVerdict();
        const at: AiAttempt | undefined = await SrEngine.aiAttemptOnce(session, inp, srcBuf, srcW, srcH, tmpPath, v);
        lastDetail = v.detail;
        if (at === undefined) {
          if (!session.isUsable()) {
            SrEngine.aiBroken = true;
            SrEngine.removeQuiet(tmpPath);
            return false;
          }
          const sig: string = SrEngine.verdictSig(v);
          if (k > 0 && sig === prevSig) {
            Logger.w(TAG, `AI 未通过自检（${v.detail}）→ 与上次结果完全一致（这次的错乱是确定性的），不再重试`);
            break;
          }
          prevSig = sig;
          const nextTag: string = k + 1 < SrEngine.AI_ATTEMPTS
            ? `→ 重试（第 ${k + 2} 次）` : '→ 丢弃，改走 GPU 管线';
          Logger.w(TAG, `AI 未通过自检（${v.detail}）${nextTag}`);
          continue;
        }
        // ★ 自检过了才编码（v9）：省掉"每次尝试都写一份 JPEG"，也省掉"解码回来验"
        const encT0: number = Date.now();
        SrEngine.mark('编码落盘');
        await SrEngine.packAndWrite(at.pm, tmpPath);
        const encMs: number = Date.now() - encT0;
        await SrEngine.publishCheck(tmpPath, v.outW, v.outH);
        const kb: number = Math.round(SrEngine.fileSize(tmpPath) / 1024);
        // 通过了才"发布"：先删旧的同名产物，再把临时文件改名过去
        SrEngine.removeQuiet(dstPath);
        fileIo.renameSync(tmpPath, dstPath);
        SrEngine.noteAiPass();
        out.ok = true;
        out.effectiveScale = eff;
        out.costMs = Date.now() - t0;
        const retryTag: string = k > 0 ? `，第 ${k + 1} 次` : '';
        Logger.i(TAG, `AI 通过（整页 ${srcW}x${srcH} → ${v.outW}x${v.outH}，${out.costMs}ms${retryTag}，编码 ${encMs}ms，JPEG ${kb}KB，自检 ${v.detail}）`);
        at.pm.release();
        return true;
      }
      SrEngine.noteAiFail(lastDetail);
      return false;
    } finally {
      inp.release();
    }
  }

  /**
   * ★ 内存版自检（v9）：`outBuf` 是产物的原始像素（RGBA，`outW`×`outH`），用 C++ 面积平均缩到
   * `srcW`×`srcH` 再比低通相关。
   *
   * 为什么不再"编码成 JPEG 再解码回来验"：真机单次 232ms~1.4s（整页最大 6.4s），
   * 而这条路只有一次 C++ 缩放（几毫秒）—— 自检判据、阈值、结论完全沿用 `compareLuma`。
   * 代价：放弃了"验的就是落盘那份文件"这层保护，改由发布前的 `publishCheck()` 只读文件头兜底。
   */
  private static verifyBuf(outBuf: ArrayBuffer, outW: number, outH: number,
    srcBuf: ArrayBuffer, srcW: number, srcH: number, v: AiVerdict): void {
    const t0: number = Date.now();
    try {
      if (outW <= 0 || outH <= 0 || srcW <= 0 || srcH <= 0) {
        v.ok = false;
        v.detail = '自检：产物尺寸无效';
        v.checkMs = 0;
        return;
      }
      const small: ArrayBuffer = SrEngine.poolGet(srcW * srcH * 4);
      const code: number = sr.downscaleRgba(small, srcW, srcH, outBuf, outW, outH);
      if (code !== 0) {
        v.ok = false;
        v.detail = `自检：缩放失败（错误码 ${code}）`;
        v.checkMs = 0;
        return;
      }
      const scaleMs: number = Date.now() - t0;
      SrEngine.compareLuma(srcBuf, small, srcW, srcH, v);
      v.detail = `${v.detail}｜缩放 ${scaleMs}ms（内存像素，未编码）`;
    } catch (err) {
      v.ok = false;
      v.detail = `自检无法完成：${Logger.errText(err as ESObject)}`;
      v.checkMs = 0;
    }
  }

  /**
   * ★ 发布前后兜底校验（v9）：自检改成内存比对之后，"文件本身能不能读开"就只剩这一道护栏 ——
   * 只读文件头拿尺寸（不解码像素），几毫秒。
   */
  private static async publishCheck(path: string, expW: number, expH: number): Promise<void> {
    let src: image.ImageSource | undefined = undefined;
    try {
      src = image.createImageSource(path);
      const info: image.ImageInfo = await src.getImageInfo();
      const kb: number = Math.round(SrEngine.fileSize(path) / 1024);
      if (info.size.width !== expW || info.size.height !== expH) {
        Logger.w(TAG, `发布后校验：产物 ${info.size.width}x${info.size.height} 与预期 ${expW}x${expH} 不符（${kb}KB）`);
      } else {
        Logger.i(TAG, `发布后校验：JPEG ${kb}KB，${info.size.width}x${info.size.height}（文件可解码）`);
      }
    } catch (err) {
      Logger.w(TAG, `发布后校验失败（产物可能有问题）：${Logger.errText(err as ESObject)}`);
    } finally {
      if (src !== undefined) {
        src.release();
      }
    }
  }

  /**
   * AI 产物自检（兜底路径，只在产物超 `AI_VERIFY_MAX_BYTES` 时走到）：
   * 把产物缩回原图尺寸，按 8×8 块低通后与原图比相关。
   *
   * 判据 = **第一版口径**（整页 r、16 条横带/竖带取最差 r、平均差；阈值见 `AI_R_ALL` 一组常量）。
   * **验的是"已经编码落盘的那份文件"**（解码回来比），
   * 因为阅读器吃的是文件：编码环节出的问题也得能拦住。
   * 文件解不开时才退一步验内存里的产物（`PixelMap.scale`）；两者都拿不到就按不通过处理
   * ——"验不了就不发布"，宁可回退 GPU 也不要一张没验过的图。
   *
   * 结论写在出参 `v` 里（省掉对象分配）：`v.ok` / `v.detail` / 各项数字。
   * `srcBuf` 是整页源像素（自检的基准）。
   */
  private static async verifyAi(pm: image.PixelMap, tmpPath: string, srcBuf: ArrayBuffer,
    srcW: number, srcH: number, v: AiVerdict): Promise<void> {
    let small: image.PixelMap | undefined = undefined;
    let decoded: image.ImageSource | undefined = undefined;
    let fromPm: boolean = false;
    try {
      // 首选：解回落盘文件（能同时拦住编码/写入环节的问题）
      try {
        decoded = image.createImageSource(tmpPath);
        small = await decoded.createPixelMap({
          desiredSize: { width: srcW, height: srcH },
          desiredPixelFormat: image.PixelMapFormat.RGBA_8888
        });
      } catch (err) {
        Logger.w(TAG, `AI 自检：产物文件解码失败，改验内存产物（${Logger.errText(err as ESObject)}）`);
        if (decoded !== undefined) {
          decoded.release();
          decoded = undefined;
        }
        small = undefined;
      }
      // 退一步：直接读内存里的 AI 产物（缩到原图尺寸）
      if (small === undefined) {
        const info: image.ImageInfo = await pm.getImageInfo();
        const aw: number = info.size.width;
        const ah: number = info.size.height;
        if (aw <= 0 || ah <= 0) {
          v.ok = false;
          v.detail = '自检：产物尺寸无效';
          return;
        }
        await pm.scale(srcW / aw, srcH / ah);
        small = pm;
        fromPm = true;
      }
      const buf: ArrayBuffer = new ArrayBuffer(srcW * srcH * 4);
      await small.readPixelsToBuffer(buf);
      SrEngine.compareLuma(srcBuf, buf, srcW, srcH, v);
    } catch (err) {
      v.ok = false;
      v.detail = `自检无法完成：${Logger.errText(err as ESObject)}`;
      Logger.w(TAG, `AI 自检异常：${v.detail}（按不通过处理，改走 GPU）`);
    } finally {
      if (decoded !== undefined) {
        decoded.release();
      }
      // small 来自解码的由这里释放；来自 pm 的交给调用方
      if (small !== undefined && !fromPm) {
        small.release();
      }
    }
    return;
  }

  /** 低通网格 + 分带相关：把两张同尺寸 RGBA 缓冲比成一组数字 */
  private static compareLuma(srcBuf: ArrayBuffer, outBuf: ArrayBuffer, w: number, h: number, v: AiVerdict): void {
    const F: number = SrEngine.CHECK_GRID;
    const gw: number = Math.floor(w / F);
    const gh: number = Math.floor(h / F);
    if (gw < 8 || gh < 8) {
      v.ok = true; // 小图（缩略页）不给结论，按通过处理
      v.detail = '页面过小，跳过自检';
      return;
    }
    const s: Uint8Array = new Uint8Array(srcBuf);
    const o: Uint8Array = new Uint8Array(outBuf);
    const gs: Float64Array = new Float64Array(gw * gh);
    const go: Float64Array = new Float64Array(gw * gh);
    let sumAbs: number = 0;
    const n: number = F * F;
    for (let gy = 0; gy < gh; gy++) {
      for (let gx = 0; gx < gw; gx++) {
        let ss: number = 0;
        let so: number = 0;
        for (let y = gy * F; y < gy * F + F; y++) {
          const row: number = (y * w + gx * F) * 4;
          for (let x = 0; x < F; x++) {
            const i: number = row + x * 4;
            ss += 0.299 * s[i] + 0.587 * s[i + 1] + 0.114 * s[i + 2];
            so += 0.299 * o[i] + 0.587 * o[i + 1] + 0.114 * o[i + 2];
          }
        }
        const vs: number = ss / n;
        const vo: number = so / n;
        const k: number = gy * gw + gx;
        gs[k] = vs;
        go[k] = vo;
        sumAbs += Math.abs(vs - vo);
      }
    }
    v.meanAbs = sumAbs / (gw * gh);
    const t0: number = Date.now();
    // 第一版口径（v10 恢复）：整页相关 + 16 条横带/竖带相关（各取最差）+ 平均亮度差
    v.rAll = SrEngine.pearsonAll(gs, go);
    v.rH = SrEngine.pearsonBands(gs, go, gw, gh, true);
    v.rV = SrEngine.pearsonBands(gs, go, gw, gh, false);
    const worst: number = v.rH < v.rV ? v.rH : v.rV;
    v.checkMs = Date.now() - t0;
    let why: string = '';
    if (v.rAll < SrEngine.AI_R_ALL) {
      why = `整页 r=${v.rAll.toFixed(4)} < ${SrEngine.AI_R_ALL}`;
    } else if (worst < SrEngine.AI_R_BAND) {
      why = `${v.rH <= v.rV ? '横带' : '竖带'}最差 r=${worst.toFixed(3)} < ${SrEngine.AI_R_BAND}`;
    } else if (v.meanAbs > SrEngine.AI_MEAN_ABS) {
      why = `平均差=${v.meanAbs.toFixed(1)} > ${SrEngine.AI_MEAN_ABS}`;
    }
    v.ok = why === '';
    v.detail = `整页 r=${v.rAll.toFixed(4)} 横带 r=${v.rH.toFixed(3)} 竖带 r=${v.rV.toFixed(3)}` +
      ` 平均差=${v.meanAbs.toFixed(1)} 自检 ${v.checkMs}ms`;
    v.detail += v.ok ? ' 通过' : ` 不过：${why}`;
  }

  /** 全网格皮尔逊相关（整页几乎无结构——空白页——按 1 处理，不构成"错乱"证据） */
  private static pearsonAll(a: Float64Array, b: Float64Array): number {
    const n: number = a.length;
    let sa: number = 0;
    let sb: number = 0;
    for (let i = 0; i < n; i++) {
      sa += a[i];
      sb += b[i];
    }
    const ma: number = sa / n;
    const mb: number = sb / n;
    let va: number = 0;
    let vb: number = 0;
    let cov: number = 0;
    for (let i = 0; i < n; i++) {
      const da: number = a[i] - ma;
      const db: number = b[i] - mb;
      va += da * da;
      vb += db * db;
      cov += da * db;
    }
    if (va / n < 4 || vb / n < 4) {
      return 1; // 整页几乎无结构（空白页）→ 不构成"错乱"证据
    }
    return cov / Math.sqrt(va * vb);
  }

  /**
   * 分带相关系数**取最差**（第一版口径）：横带按行分组、竖带按列分组，各 `CHECK_BANDS`(16) 条。
   * 空白/纯色带（样本太少或方差 < 4）跳过，不参与判定。
   */
  private static pearsonBands(gs: Float64Array, go: Float64Array, gw: number, gh: number,
    horizontal: boolean): number {
    const nb: number = SrEngine.CHECK_BANDS;
    let worst: number = 1;
    for (let k = 0; k < nb; k++) {
      let n: number = 0;
      let sa: number = 0;
      let sb: number = 0;
      let saa: number = 0;
      let sbb: number = 0;
      let sab: number = 0;
      const a0: number = Math.floor(k * (horizontal ? gh : gw) / nb);
      const a1: number = Math.floor((k + 1) * (horizontal ? gh : gw) / nb);
      for (let i = a0; i < a1; i++) {
        for (let j = 0; j < (horizontal ? gw : gh); j++) {
          const idx: number = horizontal ? i * gw + j : j * gw + i;
          const va: number = gs[idx];
          const vb: number = go[idx];
          n += 1;
          sa += va;
          sb += vb;
          saa += va * va;
          sbb += vb * vb;
          sab += va * vb;
        }
      }
      if (n < 8) {
        continue;
      }
      const ma: number = sa / n;
      const mb: number = sb / n;
      const varA: number = saa / n - ma * ma;
      const varB: number = sbb / n - mb * mb;
      if (varA < 4 || varB < 4) {
        continue;
      }
      const r: number = (sab / n - ma * mb) / Math.sqrt(varA * varB);
      if (r < worst) {
        worst = r;
      }
    }
    return worst;
  }

  /**
   * 最近一次 GPU 超分实际走的路径（native 侧记录）——"到底走没走 XEngine"以前只写在 hilog 里，
   * 应用导出的诊断日志看不到；现在每次 GPU 完成都会把它打进“GPU 超分完成”那行。
   */
  private static gpuPathText(): string {
    let p: number = 0;
    try {
      p = sr.gpuPath();
    } catch (err) {
      return '未知';
    }
    if (p === 1) {
      return 'XEngine 空域超分';
    }
    if (p === 2) {
      return '自研 shader（XEngine 出错回退）';
    }
    if (p === 3) {
      return '自研 shader（XEngine 不可用）';
    }
    if (p === 4) {
      return '失败（未产出）';
    }
    return '未知';
  }

  /**
   * 把 native 侧日志环（EGL/GL/XEngine 关键行，最多 80 条）回放进应用日志——批次结束时调一次。
   * 用途：异步 GPU 失败的具体原因、XEngine 可用性/出错码这些只有 native 知道的细节，
   * 从此都跟着用户导出的诊断日志一起回来（此前只能靠 hilog，取不到）。
   */
  static dumpNativeLogs(): void {
    try {
      const s: string = sr.nativeLogs();
      if (s.length === 0) {
        return;
      }
      const lines: Array<string> = s.split('\n');
      for (let i = 0; i < lines.length; i++) {
        if (lines[i].length > 0) {
          Logger.i(TAG, `[native] ${lines[i]}`);
        }
      }
    } catch (err) {
      // 拿不到就算了（纯诊断，不能影响主流程）
    }
  }

  /**
   * 单张超分：源文件 → 目标文件。
   * `scale` 期望值 1.5–4.0，按请求值直出（不再有输出像素上限降档）；
   * 4x 档会先试系统 AI 超分并自检，不过关才落回 GPU 管线。
   */
  static async upscaleFile(srcPath: string, dstPath: string, scale: number): Promise<SrOutcome> {
    const t0: number = Date.now();
    SrEngine.mark('解码源图');
    const out: SrOutcome = new SrOutcome();
    let f: fileIo.File | undefined = undefined;
    let src: image.ImageSource | undefined = undefined;
    let pm: image.PixelMap | undefined = undefined;
    let outPm: image.PixelMap | undefined = undefined;
    try {
      f = await fileIo.open(srcPath, fileIo.OpenMode.READ_ONLY);
      const imgSrc: image.ImageSource = image.createImageSource(f.fd);
      src = imgSrc;
      const info: image.ImageInfo = await imgSrc.getImageInfo();
      const srcW: number = info.size.width;
      const srcH: number = info.size.height;
      if (srcW <= 0 || srcH <= 0) {
        out.err = '图片尺寸无效';
        return out;
      }
      // 目标倍率：按请求值直出（自拟的输出像素上限已删除，不再降档）
      const eff: number = scale;
      const dstW: number = Math.max(1, Math.round(srcW * eff));
      const dstH: number = Math.max(1, Math.round(srcH * eff));

      const basePm: image.PixelMap = await imgSrc.createPixelMap({
        desiredPixelFormat: image.PixelMapFormat.RGBA_8888
      });
      pm = basePm;
      const srcBuf: ArrayBuffer = new ArrayBuffer(srcW * srcH * 4);
      await basePm.readPixelsToBuffer(srcBuf);
      // 解码/取像素耗时（排查"超分时应用内卡顿"用：这一步是异步的，正常只占几十毫秒）
      Logger.i(TAG, `读取源图 ${srcW}x${srcH}：解码+取像素 ${Date.now() - t0}ms`);
      // ★ v9：每页开头清空像素缓冲复用池
      SrEngine.poolReset();

      // ★ 4x 档：先试系统 AI 超分（NPU 重建，效果远好于插值）。纪律（v11）：
      // ① 放行：整页**原尺寸**喂 AI（不预缩放、不补边、不裁切、不重采样，内容零像素损失）；
      //    任一边超过 `AI_MAX_SIDE`(2048) 的页面跳过 AI（文档口径的输入上限）。
      // ② 执行：**首选 TaskPool 工作线程**（`SrAiWorker.srAiPageTask`）——推理/回读/自检/编码
      //    全在 worker 里跑，主线程不再被逐次冻结（社区材料点名"超分要放 TaskPool"）；
      //    worker 环境不可用（ENV）时本次运行改走下方的主线程旧路径兜底。
      // ③ 自检 + 重试（在 worker 内完成）：产物缩回原尺寸按第一版口径比对（整页 r、16 条横/竖带
      //    取最差 r、平均差）+ 细网格最差格；不过关最多试 `AI_ATTEMPTS` 次，结果完全一致则不再白试。
      // ④ 兜底：试满仍不过关就整页落到下面的 GPU 管线（真机已验证的路径；GPU 侧设备支持时优先 XEngine）。
      // ⑤ 冷却：连续 `AI_MAX_FAILS` 张都没拿到可用产物 → 冷却 2/4/6 页（封顶）再自动试——服务坏档
      //    是"一阵一阵"的，不停用整批（v15 起；成功一张即清零）。
      if (Math.abs(scale - 4.0) < 0.01) {
        if (SrEngine.aiBroken) {
          Logger.i(TAG, `4x ${srcW}x${srcH}：AI 本次运行已停用，走 GPU 管线（${dstW}x${dstH}）`);
        } else if (srcW > SrEngine.AI_MAX_SIDE || srcH > SrEngine.AI_MAX_SIDE) {
          Logger.i(TAG, `4x ${srcW}x${srcH}：整页任一边超 AI 上限 ${SrEngine.AI_MAX_SIDE}，跳过 AI 走 GPU 管线`);
        } else if (SrEngine.aiReady(srcW, srcH, dstW, dstH)) {
          let resolved: boolean = false;
          // ① 首选：TaskPool 工作线程（推理/回读/自检/编码全搬走，主线程只等结果）
          if (!SrEngine.aiWorkerBroken) {
            SrEngine.mark('AI（TaskPool）');
            try {
              const wr: SrWorkerResult = await SrEngine.runAiWorkerTask(srcPath, dstPath);
              if (wr.kind === 'OK') {
                SrEngine.noteAiPass();
                out.ok = true;
                out.effectiveScale = eff;
                out.costMs = Date.now() - t0;
                return out;
              } else if (wr.kind === 'FAIL') {
                SrEngine.noteAiFail(wr.detail);
                resolved = true;
              } else if (wr.kind === 'BROKEN') {
                // ★ v14/v15：服务异常按"连续 2 次 → 冷却"处理（瞬时超时/繁忙很常见，不一次放弃、
                // 也不整批停用；社区材料第 2 条坑：超时后可能返回未完成数据）
                SrEngine.aiProcFails += 1;
                if (SrEngine.aiProcFails >= 2) {
                  SrEngine.enterCooldown(`AI 服务连续 ${SrEngine.aiProcFails} 次异常（最后一次：${wr.detail}）`);
                } else {
                  Logger.w(TAG, `AI 服务异常（TaskPool）：${wr.detail}；累计 ${SrEngine.aiProcFails} 次（连续 2 次触发冷却），本页走 GPU`);
                }
                resolved = true;
              } else if (wr.kind === 'ERR') {
                Logger.w(TAG, `AI 任务池任务异常（${wr.detail}）→ 本页走 GPU 管线`);
                resolved = true;
              } else {
                // ENV：工作线程环境不可用（比如创建不了分析器）→ 本页及后续改走主线程旧路径
                SrEngine.aiWorkerBroken = true;
                Logger.w(TAG, `AI 任务池不可用（${wr.detail}），本页及后续改走主线程 AI 路径`);
              }
            } catch (err) {
              SrEngine.aiWorkerBroken = true;
              Logger.w(TAG, `AI 任务池提交失败（${Logger.errText(err as ESObject)}），本页及后续改走主线程 AI 路径`);
            }
          }
          // ② 后备：主线程旧路径（与 v10 行为一致；也是 TaskPool 不可用时的探针）
          if (!resolved && !SrEngine.aiBroken) {
            // 一页一个会话：analyzer 在本页内复用，页面结束再销毁（官方社区点名的反模式是"每张 create/destroy"）
            const session: AiSession = new AiSession();
            try {
              const done: boolean =
                await SrEngine.aiSinglePage(session, basePm, srcBuf, srcW, srcH, dstPath, eff, t0, out);
              if (done) {
                return out;
              }
            } finally {
              await session.destroy();
            }
          }
        }
      }

      // GPU 管线：异步版（同步版会把 ArkTS 主线程冻结，整页 4x 实测 8.6s）。
      // 异步版是在 napi 工作线程里跑 EGL/GL，个别机型/驱动不允许 ⇒ 失败时退回同步版
      // （同步版一直是可用的，宁可卡一下也不能让 4x 直接失败）。
      // ★ v12：异步失败一次就记住（真机 100% 失败）——本次运行后续 GPU 一律直接同步版。
      const gpuT0: number = Date.now();
      SrEngine.mark('GPU 超分');
      let res: ArrayBuffer | number;
      if (SrEngine.gpuAsyncBroken) {
        res = sr.upscale(srcBuf, srcW, srcH, dstW, dstH, SrEngine.sharpenFor(eff));
      } else {
        res = await sr.upscaleAsync(srcBuf, srcW, srcH, dstW, dstH, SrEngine.sharpenFor(eff));
        if (typeof res === 'number') {
          const asyncCode: number = res as number;
          SrEngine.gpuAsyncBroken = true;
          Logger.w(TAG, `异步 GPU 超分失败（${SrEngine.errText(asyncCode)}），改用同步版（本次运行后续 GPU 一律同步；这一步会短暂卡住界面）`);
          res = sr.upscale(srcBuf, srcW, srcH, dstW, dstH, SrEngine.sharpenFor(eff));
        }
      }
      if (typeof res === 'number') {
        out.err = SrEngine.errText(res as number);
        Logger.w(TAG, `超分失败：${out.err}（${srcPath}）`);
        return out;
      }

      outPm = await image.createPixelMap(res as ArrayBuffer, {
        size: { width: dstW, height: dstH },
        srcPixelFormat: image.PixelMapFormat.RGBA_8888,
        pixelFormat: image.PixelMapFormat.RGBA_8888
      });
      await SrEngine.packAndWrite(outPm, dstPath);

      out.ok = true;
      out.effectiveScale = eff;
      out.costMs = Date.now() - t0;
      Logger.i(TAG, `GPU 超分完成（${srcW}x${srcH} → ${dstW}x${dstH}，${SrEngine.r3(eff)}x，${out.costMs}ms（GPU ${Date.now() - gpuT0}ms，路径 ${SrEngine.gpuPathText()}），JPEG ${Math.round(SrEngine.fileSize(dstPath) / 1024)}KB）`);
    } catch (err) {
      out.err = Logger.errText(err as ESObject);
      Logger.w(TAG, `超分异常：${out.err}（${srcPath}）`);
    } finally {
      if (outPm !== undefined) {
        outPm.release();
      }
      if (pm !== undefined) {
        pm.release();
      }
      if (src !== undefined) {
        src.release();
      }
      if (f !== undefined) {
        await fileIo.close(f);
      }
    }
    out.costMs = Date.now() - t0;
    return out;
  }

  /** 编码 JPEG 落盘（GPU 与 AI 两条路径共用） */
  private static async packAndWrite(pm: image.PixelMap, dstPath: string): Promise<void> {
    const packer: image.ImagePacker = image.createImagePacker();
    try {
      const enc: ArrayBuffer = await packer.packing(pm, { format: 'image/jpeg', quality: 92 });
      const wf = fileIo.openSync(dstPath,
        fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      fileIo.writeSync(wf.fd, enc);
      fileIo.closeSync(wf);
    } finally {
      packer.release();
    }
  }

  /** 删文件（不存在就跳过） */
  private static removeQuiet(path: string): void {
    try {
      fileIo.unlinkSync(path);
    } catch (err) {
      // 本来就没有
    }
  }

  /** 日志里的小数：保留 3 位，别让浮点串刷屏 */
  private static r3(v: number): number {
    return Math.round(v * 1000) / 1000;
  }

  /** 文件字节数（拿不到就 0）——"全黑 41KB 产物"那类问题看这个数字最快 */
  private static fileSize(path: string): number {
    try {
      return fileIo.statSync(path).size;
    } catch (err) {
      return 0;
    }
  }

  private static errText(code: number): string {
    if (code === -1) {
      return '参数非法';
    }
    if (code === -2) {
      return 'GPU 初始化失败（此设备/环境不支持离屏 GLES3）';
    }
    if (code === -3) {
      return '尺寸超过 GPU 纹理上限';
    }
    if (code === -4) {
      return '着色器编译失败';
    }
    if (code === -5) {
      return '渲染失败';
    }
    return `未知错误（${code}）`;
  }
}
