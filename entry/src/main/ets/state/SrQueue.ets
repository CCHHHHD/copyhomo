import { fileIo } from '@kit.CoreFileKit';
import { DownloadRecord, Downloads } from './Downloads';
import { SrEngine, SrOutcome } from '../common/SrEngine';
import { SrNotify } from './SrNotify';
import { SrWatchdog } from './SrWatchdog';
import { Logger } from '../common/Logger';

const TAG: string = 'Sr';

/** 一次超分任务（一本漫画 × 一个范围 × 一个倍率） */
export class SrTask {
  pathWord: string = '';
  comicName: string = '';
  /** 要处理的章节记录（已按范围筛选） */
  recs: Array<DownloadRecord> = [];
  /** 目标倍率（1.5–4.0） */
  scale: number = 2.0;
}

/** 队列对外可见的进度状态（书架"下载"行据此显示） */
export class SrStatus {
  active: boolean = false;
  pathWord: string = '';
  comicName: string = '';
  scale: number = 0;
  /** 章节进度 */
  chapterIndex: number = 0;
  chapterTotal: number = 0;
  /** 页进度（全任务累计） */
  pageDone: number = 0;
  pageTotal: number = 0;
  /** 单页失败数（超纹理上限/解码失败等，跳过继续） */
  failed: number = 0;
  /** 最近一条错误（完成 toast 里带出） */
  lastErr: string = '';
  finishedAt: number = 0;
}

/**
 * GPU 超分队列（串行逐张；与下载队列相互独立）。
 *
 * 源：`<files>/downloads/<pathWord>/<chapterUuid>/N.jpg`
 * 目标：`<files>/sr/<pathWord>/<chapterUuid>/N.jpg`（1 倍档也照存——不影响原图，
 * 阅读器联动留待后续版本；本版先把"能超而且看得见"跑通）。
 *
 * 内存策略：逐张处理、逐张释放（`SrEngine` 内部 finally 释放 PixelMap/ImageSource）；
 * 不再设自拟的输出像素上限（按请求倍率直出，4x 的 1127×1600 = 4508×6400 ≈ 115MB/张）。
 */
export class SrQueue {
  /** 进度变化 +1（AppStorage；UI 用 @StorageProp 监听刷新） */
  static readonly APP_KEY: string = 'srVersion';

  private static status: SrStatus = new SrStatus();
  private static running: boolean = false;

  static current(): SrStatus {
    return SrQueue.status;
  }

  static isActive(): boolean {
    return SrQueue.running;
  }

  /** 入队并启动（已有任务在跑时直接拒绝——界面会给 toast） */
  static enqueue(task: SrTask): boolean {
    if (SrQueue.running) {
      return false;
    }
    const total: number = SrQueue.countPages(task.recs);
    if (total <= 0) {
      return false;
    }
    SrQueue.running = true;
    const st: SrStatus = new SrStatus();
    st.active = true;
    st.pathWord = task.pathWord;
    st.comicName = task.comicName;
    st.scale = task.scale;
    st.chapterTotal = task.recs.length;
    st.pageTotal = total;
    SrQueue.status = st;
    SrQueue.bump();
    Logger.i(TAG, `超分开始：${task.comicName} ${task.recs.length} 话 × ${task.scale}x（约 ${total} 页）`);
    SrQueue.run(task);
    return true;
  }

  private static countPages(recs: Array<DownloadRecord>): number {
    let n: number = 0;
    for (let i = 0; i < recs.length; i++) {
      n += recs[i].total > 0 ? recs[i].total : recs[i].done;
    }
    return n;
  }

  private static async run(task: SrTask): Promise<void> {
    const st: SrStatus = SrQueue.status;
    const root: string = `${Downloads.filesRoot()}/sr`;
    const doneAtStart: number = Date.now();
    // ★ 长时任务 + 通知栏进度：整章要跑几分钟~几十分钟，切后台不给系统声明就会被冻结。
    //   通知只是一条旁路，里面任何失败都不会影响超分（见 `SrNotify`）。
    await SrNotify.begin(task.comicName, st.pageTotal);
    // ★ v15：新一批开头重置 AI 健康状态（冷却/连败计数；"坏档是一阵一阵的"，新一批重新给机会）
    SrEngine.resetAiHealth();
    // ★ 主线程看门狗：整个批次期间采样主线程有没有被卡住、卡在哪一步（只诊断，见 `SrWatchdog`）
    SrWatchdog.start();
    for (let c = 0; c < task.recs.length; c++) {
      const rec: DownloadRecord = task.recs[c];
      st.chapterIndex = c + 1;
      const pages: number = rec.total > 0 ? rec.total : rec.done;
      const srcDir: string = Downloads.dirOfRecord(rec);
      const dstDir: string = `${root}/${rec.pathWord}/${rec.chapterUuid}`;
      try {
        if (!fileIo.accessSync(dstDir)) {
          fileIo.mkdirSync(dstDir, true);
        }
      } catch (err) {
        Logger.w(TAG, `超分目录创建失败 ${dstDir}：${Logger.errText(err as ESObject)}`);
        st.failed += pages;
        continue;
      }
      for (let i = 0; i < pages; i++) {
        const srcPath: string = `${srcDir}/${i}.jpg`;
        const dstPath: string = `${dstDir}/${i}.jpg`;
        // 已经超过的（同倍率）跳过——重跑时省时间；倍率不同则以最新覆盖
        const outcome: SrOutcome = await SrEngine.upscaleFile(srcPath, dstPath, task.scale);
        if (outcome.ok) {
          st.pageDone++;
          if (st.pageDone % 5 === 0 || st.pageDone === st.pageTotal) {
            Logger.i(TAG, `超分进度 ${st.pageDone}/${st.pageTotal}`
              + `（${rec.chapterName} 第 ${i + 1} 页 ${outcome.costMs}ms）`);
          }
        } else {
          st.failed++;
          st.lastErr = outcome.err;
          // 单页失败不中断整本（纹理上限/个别解码失败都走这里）
          Logger.w(TAG, `超分跳过：${srcPath} —— ${outcome.err}`);
        }
        SrQueue.bump();
        // 通知栏进度（内部节流：同一整数百分比不重复发）
        await SrNotify.progress(st.pageDone + st.failed, st.pageTotal,
          `${task.comicName}（第 ${st.chapterIndex}/${st.chapterTotal} 话）`);
        // 一页结束：先归零阶段，避免把页间的等待算到上一步头上（看门狗按阶段归因）
        SrEngine.mark('页间空闲');
      }
      // 每章完成 → 把展示元数据写进产品目录（超分栏目从此与原记录解耦）
      SrQueue.writeMeta(rec, task.scale, pages);
    }
    st.active = false;
    st.finishedAt = Date.now();
    SrQueue.running = false;
    SrQueue.bump();
    const cost: number = Math.round((st.finishedAt - doneAtStart) / 1000);
    Logger.i(TAG, `超分完成：${task.comicName} 成功 ${st.pageDone - st.failed}/${st.pageTotal} 页`
      + `，失败 ${st.failed}，耗时 ${cost}s`);
    // native 侧日志（EGL/GL/XEngine 关键行）回放进应用日志——排查"异步 GPU 失败 / XEngine 走没走"用
    SrEngine.dumpNativeLogs();
    // 看门狗小结（卡顿次数/累计卡住时长/主要卡在哪个阶段）——排查"超分时应用内卡顿"的关键一条
    SrEngine.mark('空闲');
    SrWatchdog.stop();
    // 释放长时任务（不释放会被系统强杀）+ 发一条"完成"通知
    await SrNotify.end(st.failed === 0,
      `成功 ${st.pageDone}/${st.pageTotal} 页`
        + (st.failed > 0 ? `，失败 ${st.failed}` : '') + `，耗时 ${cost}s`);
  }

  /** 把展示元数据写进超分目录（`meta.json`）——超分栏目与原始下载记录完全解耦 */
  private static writeMeta(rec: DownloadRecord, scale: number, pages: number): void {
    try {
      const dir: string = `${Downloads.filesRoot()}/sr/${rec.pathWord}/${rec.chapterUuid}`;
      const meta: string = JSON.stringify({
        pathWord: rec.pathWord,
        comicName: rec.comicName,
        cover: rec.cover,
        chapterName: rec.chapterName,
        scale: scale,
        pages: pages,
        // 章节下标：导出"整本超分"时按它排序（与原画本共用同一套顺序）
        order: rec.order
      } as ESObject);
      const f = fileIo.openSync(`${dir}/meta.json`,
        fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      fileIo.writeSync(f.fd, meta);
      fileIo.closeSync(f);
    } catch (err) {
      Logger.w(TAG, `写 meta 失败：${Logger.errText(err as ESObject)}`);
    }
  }

  private static bump(): void {
    const v: number = AppStorage.get<number>(SrQueue.APP_KEY) ?? 0;
    AppStorage.setOrCreate<number>(SrQueue.APP_KEY, v + 1);
  }
}
