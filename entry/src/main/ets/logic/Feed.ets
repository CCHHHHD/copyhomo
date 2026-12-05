import { Comic } from '../model/Models';
import { ComicSource, LoadState } from '../state/Sources';
import { Logger } from '../common/Logger';

const TAG: string = 'Feed';

/** 取一页漫画的回调（offset 是已加载条数） */
export type FeedLoader = (offset: number) => Promise<Array<Comic>>;
/** 取总数的回调（可选：站点多数列表接口都会在响应里带 `total`，这里只用于顶部"共 N 部"） */
export type FeedCounter = () => Promise<number>;

/**
 * 分页列表的加载状态机。
 *
 * 刻意做成"逻辑对象 + 屏幕自己持有 @State 快照"的形态（而不是把对象塞进 `@State`）：
 * ArkUI 的 `@State` 只观测**赋值**，对象内部字段变化不会触发刷新；
 * 把状态镜像到屏幕的 `@State` 上是最不容易出错的做法。
 * 屏幕在每次 `await` 之后调一次 `sync()`。
 *
 * ## 三条不变量
 *
 * 1. **同一时刻只有一发在飞**（`loading` 闸门）—— 滚动到底会连续触发 `onReachEnd`，
 *    不拦就会用同一个 offset 打十几发，把站点打成限流（实测被限流后 20 分钟以上才恢复）。
 * 2. **失败要区分"空"与"错"**：`EMPTY` = 请求成功但无数据，`ERROR` = 请求失败。
 * 3. **只在 `reset` 时清空列表**：翻页失败时保留已加载内容，只在底部报错。
 */
export class Feed {
  /**
   * 数据源对象。
   *
   * ★ 它由**页面**持有并传进来（默认才自己新建一份）：`LazyForEach` 要求
   *   数据源对象身份稳定，而"切换筛选条件"会重建 `Feed`——
   *   若每次都换一个新 `ComicSource`，`LazyForEach` 会绑到一个已经被丢弃的对象上。
   */
  source: ComicSource = new ComicSource();
  state: LoadState = LoadState.IDLE;
  err: string = '';
  total: number = 0;
  /** 已加载条数，也是下一页的 offset */
  offset: number = 0;
  hasMore: boolean = true;

  private loading: boolean = false;
  private loader: FeedLoader;
  private counter: FeedCounter | undefined = undefined;
  private tag: string = 'feed';

  constructor(loader: FeedLoader, tag: string, counter: FeedCounter | undefined = undefined,
    source: ComicSource | undefined = undefined) {
    this.loader = loader;
    this.tag = tag;
    this.counter = counter;
    if (source !== undefined) {
      this.source = source;
    }
  }

  get isEmpty(): boolean {
    return this.state === LoadState.EMPTY;
  }

  get isError(): boolean {
    return this.state === LoadState.ERROR;
  }

  get isFirstLoading(): boolean {
    return this.state === LoadState.LOADING && this.offset === 0;
  }

  get count(): number {
    return this.offset;
  }

  /** 首屏/下拉刷新：清空重来 */
  async refresh(): Promise<void> {
    if (this.loading) {
      return;
    }
    this.state = LoadState.LOADING;
    this.err = '';
    this.hasMore = true;
    await this.fetch(0, true);
  }

  /** 触底加载下一页；已无更多时立即返回 */
  async more(): Promise<void> {
    if (this.loading || !this.hasMore || this.state === LoadState.LOADING) {
      return;
    }
    await this.fetch(this.offset, false);
  }

  /** 无数据时点"重试" */
  async retry(): Promise<void> {
    await this.refresh();
  }

  private async fetch(at: number, reset: boolean): Promise<void> {
    this.loading = true;
    const started: number = Date.now();
    try {
      const list: Array<Comic> = await this.loader(at);
      if (reset) {
        this.source.reload(list);
        this.offset = list.length;
      } else {
        this.source.append(list);
        this.offset += list.length;
      }
      // 站点分页以 total 为准而不是列表长度（实测 total 可靠）
      this.hasMore = list.length > 0;
      this.state = this.offset > 0 ? LoadState.OK : LoadState.EMPTY;
      Logger.i(TAG, `${this.tag} offset=${at} 取回 ${list.length}，累计 ${this.offset}（${Date.now() - started}ms）`);
      if (reset && this.counter !== undefined) {
        const t: number = await this.counter();
        if (t > 0) {
          this.total = t;
        }
      }
    } catch (e) {
      // 取 message 而不是 String(e)：`String(new Error(x))` 会多出一个 "Error: " 前缀，
      // 而这段文本会直接显示给用户（含站点原始响应片段）
      const ex: Error = e as Error;
      this.err = ex !== undefined && ex.message !== undefined ? ex.message : String(e);
      // 翻页失败不清空已有内容，只报错 —— 否则用户正在看的内容会突然消失
      this.state = this.offset > 0 ? LoadState.OK : LoadState.ERROR;
      Logger.e(TAG, `${this.tag} offset=${at} 失败：${this.err}`);
    } finally {
      this.loading = false;
    }
  }
}