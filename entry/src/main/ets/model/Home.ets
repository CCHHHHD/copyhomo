import { Comic, Topic, Banner, comicNested, Theme } from './Models';
import { arr, field, int, str } from '../common/Json';
import { ContentFilter } from '../logic/ContentFilter';
import { AdultScanner } from '../logic/AdultScanner';

/**
 * 首页数据。
 *
 * 实测 `/api/v3/h5/homeIndex?platform=3` 返回 28483 字节，一次就够撑起整个首页 ——
 * 不需要为了首页再打十几个请求。
 *
 * ⚠️ 每一段的**元素形态都不一样**，这里把它们统一成 `HomeSection`：
 * - `recComics` / `recCartoons` / `rank*` → `list[i].comic`（嵌套；`rank*Cartoons` 是 `.cartoon`）
 * - `update*` → `list[i].comic` 且**章节名/时间在外层** `list[i].name` / `list[i].datetime_created`
 * - `topics` → `list[i]` 本身就是专题
 */
export class HomeSection {
  /** 站点原始键名，UI 用它映射标题字符串资源 */
  key: string = '';
  /** 1=推荐/排行式漫画网格，2=更新流（带章节名），3=专题横滑 */
  kind: number = 1;
  comics: Array<Comic> = [];
  topics: Array<Topic> = [];
  total: number = 0;

  constructor(key: string, kind: number) {
    this.key = key;
    this.kind = kind;
  }
}

export class HomeData {
  banners: Array<Banner> = [];
  sections: Array<HomeSection> = [];
  /** 供设置页展示"我们收到了什么"，排查首页空白时一眼看出是哪一段没数据 */
  rawKeys: Array<string> = [];

  static from(v: ESObject): HomeData {
    const h: HomeData = new HomeData();
    const bs: Array<ESObject> = arr(field(v, 'banners'));
    for (let i = 0; i < bs.length; i++) {
      const b: Banner = Banner.from(bs[i]);
      // 运营/公告位（comic 为空、out_uuid 是站内路径）不进轮播，否则点进去是死链
      if (b.cover.length > 0 && b.pathWord.length > 0 && !ContentFilter.hideBanner(b)) {
        h.banners.push(b);
      }
    }
    // 轮播的 comic 对象里也没有 restrict（实测），所以同样送去逐条核验
    for (let i = 0; i < h.banners.length; i++) {
      AdultScanner.scanOne(h.banners[i].pathWord, h.banners[i].title);
    }

    const keys: Array<string> = Object.keys(v as Record<string, ESObject>);
    for (let i = 0; i < keys.length; i++) {
      h.rawKeys.push(keys[i]);
    }
    // 固定顺序：推荐 → 排行 → 更新 → 专题（站点键顺序不稳定，不能依赖它）
    // ★ 站点还有一段 `updateWeeklyChargeCartoons`（「動畫更新」）：按产品要求不上首页，
    //   这里刻意不收它 —— `order` 就是首页分区的白名单，不在表里的段不会出现在界面上。
    const order: Array<string> = [
      'recComics', 'recCartoons',
      'rankWeeklyFreeComics', 'rankWeeklyChargeComics', 'rankWeeklyChargeCartoons',
      'updateWeeklyFreeComics', 'updateWeeklyChargeComics',
      'topics'
    ];
    for (let i = 0; i < order.length; i++) {
      const k: string = order[i];
      // 内容过滤：整段都是成人内容的段落直接不要（依据见 ContentFilter.SECTION_BLOCK）
      if (ContentFilter.hideSection(k)) {
        continue;
      }
      const node: ESObject = field(v, k);
      if (node === undefined || node === null) {
        continue;
      }
      if (k === 'topics') {
        const s: HomeSection = new HomeSection(k, 3);
        const list: Array<ESObject> = arr(field(node, 'list'));
        for (let j = 0; j < list.length; j++) {
          const t: Topic = Topic.from(list[j]);
          if (!ContentFilter.hideTopic(t)) {
            s.topics.push(t);
          }
        }
        s.total = int(field(node, 'total'), s.topics.length);
        if (s.topics.length > 0) {
          h.sections.push(s);
        }
        continue;
      }
      const isUpdate: boolean = k.indexOf('update') === 0;
      const s: HomeSection = new HomeSection(k, isUpdate ? 2 : 1);
      const list: Array<ESObject> = arr(field(node, 'list'));
      for (let j = 0; j < list.length; j++) {
        const c: Comic = comicNested(list[j]);
        if (!ContentFilter.hideComic(c)) {
          s.comics.push(c);
        }
      }
      s.total = int(field(node, 'total'), s.comics.length);
      if (s.comics.length > 0) {
        h.sections.push(s);
        // 首页每一段也不返回 restrict（实测），同样逐条核验
        AdultScanner.scan(s.comics);
      }
    }
    return h;
  }
}

/** `/api/v3/comic2/{pw}/query` 的返回（126 字节，全是权限开关） */
export class ComicQuery {
  /** 是否已收藏（未登录恒为 null ⇒ 这里用 hasCollect 区分"没有"与"false"） */
  collect: string = '';
  isLock: boolean = false;
  isLogin: boolean = false;
  isMobileBind: boolean = false;
  isVip: boolean = false;
  restrictDisplay: string = '';

  static from(v: ESObject): ComicQuery {
    const q: ComicQuery = new ComicQuery();
    q.collect = str(field(v, 'collect'));
    q.isLock = str(field(v, 'is_lock')) === 'true' || field(v, 'is_lock') === true;
    q.isLogin = field(v, 'is_login') === true;
    q.isMobileBind = field(v, 'is_mobile_bind') === true;
    q.isVip = field(v, 'is_vip') === true;
    q.restrictDisplay = str(field(field(v, 'restrict'), 'display'));
    return q;
  }
}

/** 主题列表（`filterIndex/comic/tags` 或 `theme/comic/count`） */
export class ThemeList {
  list: Array<Theme> = [];
  total: number = 0;

  static from(v: ESObject): ThemeList {
    const t: ThemeList = new ThemeList();
    const raw: Array<ESObject> = arr(field(v, 'list'));
    const all: Array<Theme> = [];
    for (let i = 0; i < raw.length; i++) {
      all.push(Theme.from(raw[i]));
    }
    // 内容过滤：题材列表里不留「無修正/Uncensored」这类成人题材（点进去只会是一片空）
    t.list = ContentFilter.filterThemes(all);
    t.total = t.list.length;
    return t;
  }
}