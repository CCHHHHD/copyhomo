import { Comic, Chapter, TopicItem } from '../model/Models';
import { ContentFilter } from '../logic/ContentFilter';
import { AdultScanner } from '../logic/AdultScanner';

/**
 * 列表加载状态。
 *
 * 界面必须区分 `EMPTY`（请求成功但没数据）与 `ERROR`（请求失败）——
 * 这两者的文案和可用的下一步动作完全不同（前者可能换个关键词，后者是重试）。
 * 混成一个"没内容"会让用户以为是站点没货。
 */
export enum LoadState {
  IDLE = 0,
  LOADING = 1,
  OK = 2,
  EMPTY = 3,
  ERROR = 4
}

/**
 * `LazyForEach` 的数据源基类。
 *
 * ★ `LazyForEach` 要求**稳定 key**（用条目自身的 id），
 *   而 `ForEach` 恰好相反（用内容签名）。
 *   这里 `keyOf` 全部取站点稳定标识（`pathWord` / `uuid`），
 *   **绝不用数组下标** —— 用下标会让"加载下一页插入新数据"时整列表重建，
 *   表现为滚动位置跳动、图片闪烁重载。
 */
export abstract class BaseSource<T> implements IDataSource {
  protected items: Array<T> = [];
  protected listeners: Array<DataChangeListener> = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): T {
    return this.items[index];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    if (this.listeners.indexOf(listener) < 0) {
      this.listeners.push(listener);
    }
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const i: number = this.listeners.indexOf(listener);
    if (i >= 0) {
      this.listeners.splice(i, 1);
    }
  }

  /** 整体替换（首屏/刷新） */
  reload(list: Array<T>): void {
    this.items = list;
    for (let i = 0; i < this.listeners.length; i++) {
      this.listeners[i].onDataReloaded();
    }
  }

  /** 追加（下一页） */
  append(list: Array<T>): void {
    if (list.length === 0) {
      return;
    }
    const base: number = this.items.length;
    for (let i = 0; i < list.length; i++) {
      this.items.push(list[i]);
    }
    for (let i = 0; i < this.listeners.length; i++) {
      this.listeners[i].onDataAdd(base);
    }
  }

  clear(): void {
    if (this.items.length === 0) {
      return;
    }
    this.items = [];
    for (let i = 0; i < this.listeners.length; i++) {
      this.listeners[i].onDataReloaded();
    }
  }

  /** 打个补丁（例如收藏状态变化） */
  notifyChange(index: number): void {
    if (index < 0 || index >= this.items.length) {
      return;
    }
    for (let i = 0; i < this.listeners.length; i++) {
      this.listeners[i].onDataChange(index);
    }
  }

  isNotEmpty(): boolean {
    return this.items.length > 0;
  }
}

export class ComicSource extends BaseSource<Comic> {
  /**
   * 宽松档（搜索链路）：跳过"标题词表"这道猜测式过滤，只保留硬信号。
   * 见 `ContentFilter.hideComic` 的说明 —— 「高中出道」被「中出」子串误伤就是这个开关要解决的。
   */
  private lenient: boolean = false;

  constructor(lenient: boolean = false) {
    super();
    this.lenient = lenient;
  }

  /**
   * 内容过滤落点：**在数据源层过滤，不在 API 层**。
   *
   * ★ 原因：`logic/Feed.ets` 用返回数组的长度推进分页 offset
   *   （`this.offset = list.length` / `this.offset += list.length`），
   *   如果在 `Api.comicsOf` 里就把条目删掉，offset 会少算、翻页会重复取同一段。
   *   放在这里，offset 仍按站点原始条数推进，被过滤掉的条目只是"不上屏"。
   *   代价是偏移错位时会重叠，所以下面 `append` 再按 `pathWord` 去重
   *   （`LazyForEach` 的 key 就是 pathWord，重复 key 会让列表渲染出错）。
   */
  reload(list: Array<Comic>): void {
    const kept: Array<Comic> = ContentFilter.filterList(list, !this.lenient);
    super.reload(kept);
    // ★ 兜底召回：列表接口一律不返回 restrict，这里把幸存的条目送去逐条核验分级，
    //   命中阈值的会被 ContentFilter.block() 落盘并 bump 版本号 ⇒ 各页面 purgeHidden 当场清掉。
    AdultScanner.scan(kept);
  }

  append(list: Array<Comic>): void {
    const fresh: Array<Comic> = [];
    for (let i = 0; i < list.length; i++) {
      const c: Comic = list[i];
      if (ContentFilter.hideComic(c, !this.lenient)) {
        continue;
      }
      if (this.indexOf(c.pathWord) >= 0 || ComicSource.contains(fresh, c.pathWord)) {
        continue;
      }
      fresh.push(c);
    }
    super.append(fresh);
    AdultScanner.scan(fresh);
  }

  /**
   * 已经加载进来的条目里再清一遍（详情页刚学会一条新的成人 path_word、
   * 或者用户在设置里调严了阈值时调用；有变化才通知 UI 重建）。
   */
  purgeHidden(): boolean {
    let removed: boolean = false;
    for (let i = this.items.length - 1; i >= 0; i--) {
      if (ContentFilter.hideComic(this.items[i], !this.lenient)) {
        this.items.splice(i, 1);
        removed = true;
      }
    }
    if (removed) {
      for (let k = 0; k < this.listeners.length; k++) {
        this.listeners[k].onDataReloaded();
      }
    }
    return removed;
  }

  private static contains(list: Array<Comic>, pathWord: string): boolean {
    for (let i = 0; i < list.length; i++) {
      if (list[i].pathWord === pathWord) {
        return true;
      }
    }
    return false;
  }

  indexOf(pathWord: string): number {
    for (let i = 0; i < this.items.length; i++) {
      if (this.items[i].pathWord === pathWord) {
        return i;
      }
    }
    return -1;
  }

  has(pathWord: string): boolean {
    return this.indexOf(pathWord) >= 0;
  }

  remove(pathWord: string): void {
    const i: number = this.indexOf(pathWord);
    if (i < 0) {
      return;
    }
    this.items.splice(i, 1);
    for (let k = 0; k < this.listeners.length; k++) {
      this.listeners[k].onDataDelete(i);
    }
  }
}

export class ChapterSource extends BaseSource<Chapter> {
}

export class TopicSource extends BaseSource<TopicItem> {
}