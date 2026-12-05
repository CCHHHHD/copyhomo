import { Api } from '../api/CopyApi';
import { ChapterList } from '../model/Models';
import { Prefs } from '../common/Prefs';
import { Logger } from '../common/Logger';
import { parse, str, int, arr, field } from '../common/Json';

const TAG: string = 'Follow';

/**
 * 一条追更记录（一部作品一条）。
 *
 * `seenTotal` 是**用户已经看到过的章节总数**（打开详情页 / 点掉角标时更新），
 * `total` 是最近一次从站点查到的最新章节总数 —— 两者之差就是"更新了几话"。
 *
 * ★ 为什么存"总数"而不是"最后章节 uuid"：站点章节列表的 `total` 是权威计数，
 *   而 uuid 在一话被拆/合并时会变；拿总数做差既简单又不会漏。
 *   代价是"删章节"会被算成负数 —— 用 `max(0, …)` 兜住即可。
 */
export class FollowRec {
  pathWord: string = '';
  name: string = '';
  cover: string = '';
  /** 最近一次查到的章节总数 */
  total: number = 0;
  /** 用户已经知晓的章节总数 */
  seenTotal: number = 0;
  /** 待看的新话数（= total - seenTotal，>= 0） */
  newCount: number = 0;
  /** 最近一次检查时间 */
  checkedAt: number = 0;
  followAt: number = 0;

  static from(v: ESObject): FollowRec {
    const r: FollowRec = new FollowRec();
    r.pathWord = str(field(v, 'pathWord'));
    r.name = str(field(v, 'name'));
    r.cover = str(field(v, 'cover'));
    r.total = int(field(v, 'total'));
    r.seenTotal = int(field(v, 'seenTotal'));
    r.newCount = int(field(v, 'newCount'));
    r.checkedAt = int(field(v, 'checkedAt'));
    r.followAt = int(field(v, 'followAt'));
    return r;
  }
}

/**
 * 追更（更新提醒）。
 *
 * 与"订阅"的关系：订阅 = 在书架上留一个入口（本地记录，离线可用）；
 * 追更 = 在这个入口上再叠一层"又更新了几话"。所以追更是订阅的**附加开关**，
 * 只有已订阅的作品才有意义 —— 界面侧据此限制入口（详情页的按钮在未订阅时
 * 会先订阅再打开追更）。
 *
 * ## 刷新策略
 *
 * 章节总数只能联网查（`/chapters` 的 `total`）。全量查一遍几十部作品会打疼
 * 图床/接口，所以：
 * - **节流**：`MIN_GAP_MS` 内不重复跑（进书架就会触发一次，但十分钟内只跑一次）；
 * - **串行 + 间隔**：一次一个，间隔 `STEP_MS`，不并发；
 * - **单次上限**：最多 `MAX_PER_RUN` 部，剩下的留给下一次（按 `checkedAt` 最旧的优先）；
 * - **失败沉默**：查不到就保留旧值，不把角标清零（断网时角标应当还在）。
 *
 * 结果写回 `Prefs` 并 bump 版本号，书架页据此刷新角标。
 */
export class Follow {
  /** AppStorage 键：追更表一变就 +1 */
  static readonly APP_KEY: string = 'followVersion';
  private static readonly KEY: string = 'followList';
  /** 两次自动刷新的最小间隔（10 分钟） */
  private static readonly MIN_GAP_MS: number = 10 * 60 * 1000;
  /** 单次刷新最多查几部（避免开屏打一串请求） */
  private static readonly MAX_PER_RUN: number = 12;
  /** 两次查询之间的间隔 */
  private static readonly STEP_MS: number = 260;

  private static list: Array<FollowRec> = [];
  private static version: number = 0;
  private static refreshing: boolean = false;
  private static lastRun: number = 0;

  static init(): void {
    Follow.list = Follow.decode(Prefs.getString(Follow.KEY, ''));
    // 冷启动先把角标算一遍：Prefs 里存的 newCount 可能是上次的，
    // 但 seenTotal / total 都在，重新算一次保证一致。
    for (let i = 0; i < Follow.list.length; i++) {
      Follow.recalc(Follow.list[i]);
    }
    Follow.bump();
    Logger.i(TAG, `追更：${Follow.list.length} 部，待看 ${Follow.totalNew()} 话`);
  }

  /** 全部追更记录（按最近检查排序，最近看过的在前） */
  static all(): Array<FollowRec> {
    return Follow.list;
  }

  static of(pathWord: string): FollowRec | undefined {
    for (let i = 0; i < Follow.list.length; i++) {
      if (Follow.list[i].pathWord === pathWord) {
        return Follow.list[i];
      }
    }
    return undefined;
  }

  static isOn(pathWord: string): boolean {
    return Follow.of(pathWord) !== undefined;
  }

  static newCountOf(pathWord: string): number {
    const r: FollowRec | undefined = Follow.of(pathWord);
    return r !== undefined ? r.newCount : 0;
  }

  /** 所有追更作品加起来还有多少话没看（书架分段栏/入口上可以显示） */
  static totalNew(): number {
    let n: number = 0;
    for (let i = 0; i < Follow.list.length; i++) {
      n += Follow.list[i].newCount;
    }
    return n;
  }

  /**
   * 开关追更。返回开启后的状态（true = 正在追更）。
   *
   * `total` = 当前已知的章节总数（详情页刚拉到章节表时传进来；
   * 传 0 表示"不知道"——那就先记 0，等后台刷新补上）。
   */
  static toggle(pathWord: string, name: string, cover: string, total: number): boolean {
    const i: number = Follow.indexOf(pathWord);
    if (i >= 0) {
      Follow.list.splice(i, 1);
      Follow.save();
      Logger.i(TAG, `取消追更：${name}`);
      return false;
    }
    const r: FollowRec = new FollowRec();
    r.pathWord = pathWord;
    r.name = name;
    r.cover = cover;
    r.total = total > 0 ? total : 0;
    // 刚开启时"已看过的"就是当前总数 —— 从现在起再有新增才提醒
    r.seenTotal = r.total;
    r.newCount = 0;
    r.followAt = Date.now();
    r.checkedAt = 0;
    Follow.list.unshift(r);
    Follow.save();
    Logger.i(TAG, `开启追更：${name}（当前 ${total} 话）`);
    return true;
  }

  /** 用户已经看到最新了：把 seenTotal 抬到 total，角标清零 */
  static markSeen(pathWord: string, total: number = 0): void {
    const r: FollowRec | undefined = Follow.of(pathWord);
    if (r === undefined) {
      return;
    }
    const t: number = total > 0 ? total : r.total;
    if (t > 0) {
      r.total = t;
    }
    if (r.total > r.seenTotal) {
      r.seenTotal = r.total;
    }
    r.newCount = 0;
    Follow.save();
  }

  /** 记下最新总数（详情页拉到章节表时调用，比后面查一次更准） */
  static noteTotal(pathWord: string, total: number): void {
    const r: FollowRec | undefined = Follow.of(pathWord);
    if (r === undefined || total <= 0) {
      return;
    }
    r.total = total;
    r.checkedAt = Date.now();
    Follow.recalc(r);
    Follow.save();
  }

  /**
   * 后台刷新更新数。进书架时调用（`force=false` 会被节流）。
   * 不 await 也行（调用方 fire-and-forget）；返回的 Promise 只用于测试。
   */
  static async refresh(force: boolean = false): Promise<void> {
    if (Follow.refreshing || Follow.list.length === 0) {
      return;
    }
    const now: number = Date.now();
    if (!force && now - Follow.lastRun < Follow.MIN_GAP_MS) {
      return;
    }
    Follow.refreshing = true;
    Follow.lastRun = now;
    // 最久没查的优先，避免老条目永远排不上
    const order: Array<FollowRec> = Follow.list.slice();
    order.sort((a: FollowRec, b: FollowRec) => a.checkedAt - b.checkedAt);
    let checked: number = 0;
    for (let i = 0; i < order.length && checked < Follow.MAX_PER_RUN; i++) {
      const r: FollowRec = order[i];
      try {
        const cl: ChapterList = await Api.chapters(r.pathWord, 'default', 0);
        if (cl.total > 0) {
          r.total = cl.total;
          r.checkedAt = Date.now();
          Follow.recalc(r);
          checked++;
        }
      } catch (err) {
        // 单部失败不影响其他（断网时全都失败，角标保持原样）
        Logger.d(TAG, `追更检查失败 ${r.pathWord}：${Logger.errText(err as ESObject)}`);
      }
      await Follow.sleep(Follow.STEP_MS);
    }
    Follow.save();
    Logger.i(TAG, `追更刷新完成：检查 ${checked} 部，共 ${Follow.totalNew()} 话待看`);
    Follow.refreshing = false;
  }

  // ---------------------------------------------------------------- 内部

  private static recalc(r: FollowRec): void {
    const diff: number = r.total - r.seenTotal;
    r.newCount = diff > 0 ? diff : 0;
  }

  private static indexOf(pathWord: string): number {
    for (let i = 0; i < Follow.list.length; i++) {
      if (Follow.list[i].pathWord === pathWord) {
        return i;
      }
    }
    return -1;
  }

  private static save(): void {
    Prefs.putString(Follow.KEY, JSON.stringify(Follow.list));
    Follow.bump();
  }

  private static bump(): void {
    Follow.version++;
    AppStorage.setOrCreate<number>(Follow.APP_KEY, Follow.version);
  }

  private static sleep(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(() => {
        resolve();
      }, ms);
    });
  }

  private static decode(raw: string): Array<FollowRec> {
    if (raw.length === 0) {
      return [];
    }
    const v: ESObject | undefined = parse(raw);
    const a: Array<ESObject> = arr(v);
    const out: Array<FollowRec> = [];
    for (let i = 0; i < a.length; i++) {
      const r: FollowRec = FollowRec.from(a[i]);
      if (r.pathWord.length > 0) {
        out.push(r);
      }
    }
    return out;
  }
}
