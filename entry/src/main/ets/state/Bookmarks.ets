import { Prefs } from '../common/Prefs';
import { Logger } from '../common/Logger';
import { parse, str, int, bool, arr, field } from '../common/Json';

const TAG: string = 'Bookmark';

/**
 * 一条书签：**(作品, 话, 页) 三元组唯一**。
 *
 * 同一页反复"加书签"实际是改备注 —— 所以 id 直接由三元组拼出来，
 * 不需要额外的自增 id（也就不会出现"同一页两条书签"的脏数据）。
 */
export class Bookmark {
  id: string = '';
  pathWord: string = '';
  comicName: string = '';
  cover: string = '';
  chapterUuid: string = '';
  chapterName: string = '';
  /** 数据页序号（1-based，与阅读历史/页码标签同口径） */
  page: number = 1;
  /** 用户备注（经典场景说明）；可为空 */
  note: string = '';
  /** true = 超分版（与原版共享 pathWord，但进度/书签分表存） */
  sr: boolean = false;
  createdAt: number = 0;
  updatedAt: number = 0;

  static ofId(pathWord: string, chapterUuid: string, page: number, sr: boolean): string {
    return `${sr ? 'sr:' : ''}${pathWord}#${chapterUuid}#${page}`;
  }

  static from(v: ESObject): Bookmark {
    const b: Bookmark = new Bookmark();
    b.id = str(field(v, 'id'));
    b.pathWord = str(field(v, 'pathWord'));
    b.comicName = str(field(v, 'comicName'));
    b.cover = str(field(v, 'cover'));
    b.chapterUuid = str(field(v, 'chapterUuid'));
    b.chapterName = str(field(v, 'chapterName'));
    b.page = int(field(v, 'page'), 1);
    b.note = str(field(v, 'note'));
    b.sr = bool(field(v, 'sr'));
    b.createdAt = int(field(v, 'createdAt'));
    b.updatedAt = int(field(v, 'updatedAt'));
    return b;
  }
}

/**
 * 本地书签库（纯本机，不走站点接口）。
 *
 * 站点的收藏/历史接口未登录一律 401，而书签是"私人标记"，本来就不该依赖账号。
 * 存储用 preferences 的一个 JSON 数组，最多 `MAX` 条（LRU：新增时淘汰最旧的）。
 *
 * 排序：最近创建的在前（列表里"刚记下的场景"最靠上）。
 */
export class Bookmarks {
  /** AppStorage 键：书签表一变就 +1，书架/阅读页据此刷新 */
  static readonly APP_KEY: string = 'bookmarkVersion';
  private static readonly KEY: string = 'bookmarkList';
  private static readonly MAX: number = 500;

  private static list: Array<Bookmark> = [];
  private static version: number = 0;

  static init(): void {
    Bookmarks.list = Bookmarks.decode(Prefs.getString(Bookmarks.KEY, ''));
    Bookmarks.list.sort((a: Bookmark, b: Bookmark) => b.createdAt - a.createdAt);
    Bookmarks.bump();
    Logger.i(TAG, `书签：${Bookmarks.list.length} 条`);
  }

  /** 全部书签（新的在前） */
  static all(): Array<Bookmark> {
    return Bookmarks.list;
  }

  /** 某部作品的书签（按页码升序，便于在阅读器里"上一处/下一处"） */
  static ofComic(pathWord: string, sr: boolean): Array<Bookmark> {
    const out: Array<Bookmark> = [];
    for (let i = 0; i < Bookmarks.list.length; i++) {
      const b: Bookmark = Bookmarks.list[i];
      if (b.pathWord === pathWord && b.sr === sr) {
        out.push(b);
      }
    }
    out.sort((a: Bookmark, b: Bookmark) => {
      if (a.chapterUuid === b.chapterUuid) {
        return a.page - b.page;
      }
      // 不同话之间按创建时间（章节序在本地拿不到，创建顺序是最接近阅读顺序的近似）
      return a.createdAt - b.createdAt;
    });
    return out;
  }

  static count(): number {
    return Bookmarks.list.length;
  }

  static countOf(pathWord: string): number {
    let n: number = 0;
    for (let i = 0; i < Bookmarks.list.length; i++) {
      if (Bookmarks.list[i].pathWord === pathWord) {
        n++;
      }
    }
    return n;
  }

  /** 精确到"这一页"的书签（有就返回，用于"编辑备注 / 取消书签"） */
  static at(pathWord: string, chapterUuid: string, page: number, sr: boolean): Bookmark | undefined {
    const id: string = Bookmark.ofId(pathWord, chapterUuid, page, sr);
    for (let i = 0; i < Bookmarks.list.length; i++) {
      if (Bookmarks.list[i].id === id) {
        return Bookmarks.list[i];
      }
    }
    return undefined;
  }

  /**
   * 记一个书签（同一页重复调用 = 覆盖备注）。
   * 返回最终的备注文本（调用方据此 toast）。
   */
  static put(pathWord: string, comicName: string, cover: string,
    chapterUuid: string, chapterName: string, page: number, note: string, sr: boolean): Bookmark {
    const id: string = Bookmark.ofId(pathWord, chapterUuid, page, sr);
    const now: number = Date.now();
    for (let i = 0; i < Bookmarks.list.length; i++) {
      const b: Bookmark = Bookmarks.list[i];
      if (b.id === id) {
        b.note = note;
        b.comicName = comicName.length > 0 ? comicName : b.comicName;
        b.cover = cover.length > 0 ? cover : b.cover;
        b.chapterName = chapterName.length > 0 ? chapterName : b.chapterName;
        b.updatedAt = now;
        Bookmarks.save();
        return b;
      }
    }
    const b: Bookmark = new Bookmark();
    b.id = id;
    b.pathWord = pathWord;
    b.comicName = comicName;
    b.cover = cover;
    b.chapterUuid = chapterUuid;
    b.chapterName = chapterName;
    b.page = page;
    b.note = note;
    b.sr = sr;
    b.createdAt = now;
    b.updatedAt = now;
    Bookmarks.list.unshift(b);
    while (Bookmarks.list.length > Bookmarks.MAX) {
      Bookmarks.list.pop();
    }
    Bookmarks.save();
    return b;
  }

  static remove(id: string): void {
    for (let i = Bookmarks.list.length - 1; i >= 0; i--) {
      if (Bookmarks.list[i].id === id) {
        Bookmarks.list.splice(i, 1);
      }
    }
    Bookmarks.save();
  }

  // ---------------------------------------------------------------- 内部

  private static save(): void {
    Prefs.putString(Bookmarks.KEY, JSON.stringify(Bookmarks.list));
    Bookmarks.bump();
  }

  private static bump(): void {
    Bookmarks.version++;
    AppStorage.setOrCreate<number>(Bookmarks.APP_KEY, Bookmarks.version);
  }

  private static decode(raw: string): Array<Bookmark> {
    if (raw.length === 0) {
      return [];
    }
    const v: ESObject | undefined = parse(raw);
    const a: Array<ESObject> = arr(v);
    const out: Array<Bookmark> = [];
    for (let i = 0; i < a.length; i++) {
      const b: Bookmark = Bookmark.from(a[i]);
      if (b.id.length === 0) {
        // 老数据兜底：id 缺失就现拼一个
        b.id = Bookmark.ofId(b.pathWord, b.chapterUuid, b.page, b.sr);
      }
      if (b.pathWord.length > 0 && b.chapterUuid.length > 0) {
        out.push(b);
      }
    }
    return out;
  }
}
