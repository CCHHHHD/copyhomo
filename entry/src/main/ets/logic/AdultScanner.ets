import { Api, One } from '../api/CopyApi';
import { Mhg } from '../api/MhgApi';
import { Comic, ComicDetail } from '../model/Models';
import { ContentFilter } from './ContentFilter';
import { Logger } from '../common/Logger';

const TAG: string = 'AdultScanner';

/** 并发批大小：核验走 `/api/v3/comic2/{pw}`（约 1.2KB / 0.8s），一页 21 条，3 条一批不挤占列表自己的请求 */
const BATCH: number = 3;

/**
 * 逐条核验成人分级（内容过滤的"兜底召回"）。
 *
 * ## 为什么需要它
 *
 * 实测结论：**所有产出列表的接口都不返回 `restrict`**
 * （`/api/v3/comics`、`/api/v3/search/comic`、`/api/v3/ranks`、`/api/v3/h5/homeIndex` 的每一段，
 * 逐条 `restrict=MISSING`；连首页轮播的 `banners[i].comic` 也没有）。
 * 分级只存在于 `/api/v3/comic2/{pw}` 的 `results.comic.restrict`。
 *
 * 后果就是词表召回不全：`後宮開在離婚時`（`hougongkaizailihunshi`，站点 `restrict=2`）
 * 在「愛情」分类列表里标题不含任何露骨词、`theme`/`females`/`males` 也全空，
 * 于是它照样显示；首条轮播 `おいでよ！水龍敬ランド` 同理。
 *
 * 这里做的补偿：列表过滤后把**分级未知**的条目拿去核验一次，
 * 命中阈值就 `ContentFilter.block()` 落盘（`block()` 会 bump 过滤版本号 ⇒
 * 各页面的 `onFilterChanged` → `purgeHidden()`，该条目**当场从已渲染的列表里消失**），
 * 没命中或已确定的结论写进 `ContentFilter` 的分级缓存，同一个作品只核一次。
 *
 * ## 边界
 *
 * - 队列是进程内的，失败不重试、不落盘（下次进列表还会再排一次）；
 * - 每个未知条目一次请求，核验期间条目**先正常显示**，命中后消失 ——
 *   不先隐藏是刻意的：宁可晚 1 秒消失，也不要让整页列表在核验期间空掉。
 */
export class AdultScanner {
  /** 同一时刻只允许一条 pump 在跑（否则列表连续 reload 会排出多份并发） */
  private static running: boolean = false;
  /** 待核验队列（按 path_word 去重） */
  private static queued: Array<Comic> = [];
  private static scanned: number = 0;
  private static hits: number = 0;

  /**
   * 把列表里"分级未知"的条目排进核验队列。
   *
   * 幂等：已记录屏蔽、已核验过的不会再请求；已在队列里的也不会重复入队。
   */
  static scan(list: Array<Comic>): void {
    let added: number = 0;
    for (let i = 0; i < list.length; i++) {
      if (AdultScanner.enqueue(list[i].pathWord, list[i].name)) {
        added++;
      }
    }
    if (added > 0) {
      Logger.i(TAG, `排队核验 ${added} 部（待核 ${AdultScanner.queued.length} 部）`);
      AdultScanner.pump();
    }
  }

  /** 单个条目入队（首页轮播只给得到 `path_word` + 标题，没有 Comic 对象） */
  static scanOne(pathWord: string, name: string): void {
    if (AdultScanner.enqueue(pathWord, name)) {
      AdultScanner.pump();
    }
  }

  private static enqueue(pathWord: string, name: string): boolean {
    if (pathWord.length === 0) {
      return false;
    }
    // 其他图源没有站点分级字段，详情页是一次整页 HTML 抓取（比拷贝的 JSON 贵得多），
    // 逐条核验会把搜索结果的流量放大十几倍。那边不做自动核验。
    if (Mhg.isMhg(pathWord)) {
      return false;
    }
    if (ContentFilter.isBlocked(pathWord) || ContentFilter.verdictOf(pathWord) >= 0) {
      return false;
    }
    for (let j = 0; j < AdultScanner.queued.length; j++) {
      if (AdultScanner.queued[j].pathWord === pathWord) {
        return false;
      }
    }
    const c: Comic = new Comic();
    c.pathWord = pathWord;
    c.name = name;
    AdultScanner.queued.push(c);
    return true;
  }

  static stats(): string {
    return `已核验 ${AdultScanner.scanned} 部，命中 ${AdultScanner.hits} 部，`
      + `待核 ${AdultScanner.queued.length} 部，缓存 ${ContentFilter.verdictCount()} 部`;
  }

  private static pump(): void {
    if (AdultScanner.running) {
      return;
    }
    AdultScanner.running = true;
    AdultScanner.run().then(() => {
      Logger.i(TAG, `核验队列已清空：${AdultScanner.stats()}`);
    }).catch((err: Error) => {
      Logger.w(TAG, `核验中断：${err.message}`);
    });
  }

  private static async run(): Promise<void> {
    while (AdultScanner.queued.length > 0) {
      const batch: Array<Comic> = AdultScanner.queued.splice(0, BATCH);
      const jobs: Array<Promise<void>> = [];
      for (let i = 0; i < batch.length; i++) {
        jobs.push(AdultScanner.one(batch[i]));
      }
      await Promise.all(jobs);
      // 每批落一次盘（每条都写盘会让列表滑动发涩）
      ContentFilter.flushVerdicts();
    }
    AdultScanner.running = false;
  }

  private static async one(c: Comic): Promise<void> {
    const got: One<ComicDetail> = await Api.comicDetail(c.pathWord);
    AdultScanner.scanned++;
    const d: ComicDetail | undefined = got.value;
    if (!got.ok || d === undefined) {
      Logger.w(TAG, `核验失败（不落盘，下次再核）：${c.pathWord} ${got.fail}`);
      return;
    }
    ContentFilter.setVerdict(c.pathWord, d.restrictValue);
    if (!ContentFilter.isAdultRestrict(d.restrictValue)) {
      return;
    }
    AdultScanner.hits++;
    const name: string = c.name.length > 0 ? c.name : d.name;
    // block() 内部会 bump 版本号 ⇒ 各页面 onFilterChanged → purgeHidden，条目当场消失
    ContentFilter.block(c.pathWord, name);
    Logger.i(TAG, `核验命中：${name}（${c.pathWord}）站点分级 ${d.restrictValue}：${d.restrictText}`);
  }
}