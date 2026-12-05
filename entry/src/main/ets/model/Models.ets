import { str, num, int, arr, field, obj } from '../common/Json';

/**
 * 站点数据模型。
 *
 * 所有 `from()` 工厂都**永不抛异常**：字段缺失一律落到默认值。
 * 站点在不同主机/不同时间返回的字段集合并不完全一致（例如漫画条目里
 * `author` 有时是数组、有时缺失），把它们统一收窄是这里唯一的职责。
 *
 * ## 三种"列表元素"的形态别搞混（实测）
 *
 * - `/api/v3/comics`、`/search/comic`、`/theme/comic/count` → **直接**：`list[i]` 本身就是漫画
 * - `/api/v3/recs`、`/api/v3/ranks`、`/h5/homeIndex` 的推荐/排行段 → **嵌套**：`list[i].comic`
 * - `/h5/homeIndex` 的更新段 → 嵌套 + 章节字段在**外层**（`list[i].name` 是章节名，不是漫画名）
 */

/** 作者 / 题材 / 角色标签的通用三元组 */
export class Tag {
  name: string = '';
  pathWord: string = '';

  static from(v: ESObject): Tag {
    const t: Tag = new Tag();
    t.name = str(field(v, 'name'));
    t.pathWord = str(field(v, 'path_word'));
    return t;
  }
}

/** 合并标签数组为"甲 / 乙 / 丙"，空数组返回空串（UI 侧好判空） */
export function joinTags(list: Array<Tag>, sep: string = ' / '): string {
  const parts: Array<string> = [];
  for (let i = 0; i < list.length; i++) {
    if (list[i].name.length > 0) {
      parts.push(list[i].name);
    }
  }
  return parts.join(sep);
}

export function tagsOf(v: ESObject): Array<Tag> {
  const raw: Array<ESObject> = arr(v);
  const out: Array<Tag> = [];
  for (let i = 0; i < raw.length; i++) {
    out.push(Tag.from(raw[i]));
  }
  return out;
}

/** 漫画条目（列表/推荐/排行里都是它） */
export class Comic {
  name: string = '';
  pathWord: string = '';
  cover: string = '';
  /**
   * 站点的漫画 UUID。
   *
   * ★ 所有列表/详情/历史接口里每条漫画都带这个字段，而它**是云端订阅（收藏）的
   *   写接口唯一认的 id**：`POST /api/v3/member/collect/comic` 的 `comic_id`
   *   必须是 UUID —— 传 `path_word` 服务端会回 `code 210 Error: Must be a valid UUID.`
   *   （真机实测，见 README 第六节第 23 行）。
   */
  uuid: string = '';
  popular: number = 0;
  authors: Array<Tag> = [];
  themes: Array<Tag> = [];
  /**
   * 站点给的**成人向角色标签**（`females` / `males`）。
   *
   * ★ 这是列表层唯一高精度的成人信号：实测 35+ 部正常作品**无一例外全为空**，
   *   而成人类条目恒有 3–15 个（大胸(女) / 中出(女) / 寢取(NTR)(女) / 高潮臉|啊嘿顏(女)…）。
   *   注意它**只在 `/h5/homeIndex` 的推荐段**（`recComics`/`recCartoons`）稳定返回，
   *   `/comics`、`/search/comic`、`/ranks` 里通常也是空数组 —— 所以它精度高但召回不全，
   *   兜底要靠详情页的 `restrict`（见 `logic/ContentFilter.ets`）。
   */
  females: Array<Tag> = [];
  males: Array<Tag> = [];
  /** 排行榜用：名次 */
  sort: number = 0;
  /** 排行榜用：较上期升降（正数=上升） */
  riseSort: number = 0;
  riseNum: number = 0;
  /** 更新流用：本章节名与时间（在外层，不在 comic 里） */
  latestChapter: string = '';
  latestTime: string = '';

  get authorText(): string {
    return joinTags(this.authors);
  }

  get themeText(): string {
    return joinTags(this.themes, ' · ');
  }

  static from(v: ESObject): Comic {
    const c: Comic = new Comic();
    c.name = str(field(v, 'name'));
    c.pathWord = str(field(v, 'path_word'));
    c.cover = str(field(v, 'cover'));
    c.uuid = str(field(v, 'uuid'));
    c.popular = int(field(v, 'popular'));
    c.authors = tagsOf(field(v, 'author'));
    c.themes = tagsOf(field(v, 'theme'));
    c.females = tagsOf(field(v, 'females'));
    c.males = tagsOf(field(v, 'males'));
    c.sort = int(field(v, 'sort'));
    c.riseSort = int(field(v, 'rise_sort'));
    c.riseNum = int(field(v, 'rise_num'));
    // 更新流：外层 name/datetime_created 描述的是章节
    c.latestChapter = str(field(v, 'name'));
    c.latestTime = str(field(v, 'datetime_created'));
    return c;
  }
}

/** 从"直接"形态的元素解析漫画 */
export function comicDirect(v: ESObject): Comic {
  return Comic.from(v);
}

/**
 * 从"嵌套"形态的元素解析漫画（`{comic:{...}, sort:1}`），并把外层名次带进来。
 *
 * ⚠️ 首页的 `rankWeeklyChargeCartoons` 段内层键是 **`cartoon`** 而不是 `comic`
 * （实测），所以这里两个键都要认。
 */
export function comicNested(v: ESObject): Comic {
  let inner: ESObject = field(v, 'comic');
  if (inner === undefined || inner === null) {
    inner = field(v, 'cartoon');
  }
  const c: Comic = inner === undefined || inner === null ? Comic.from(v) : Comic.from(inner);
  if (field(v, 'sort') !== undefined) {
    c.sort = int(field(v, 'sort'));
  }
  if (field(v, 'rise_sort') !== undefined) {
    c.riseSort = int(field(v, 'rise_sort'));
  }
  if (field(v, 'rise_num') !== undefined) {
    c.riseNum = int(field(v, 'rise_num'));
  }
  if (field(v, 'datetime_created') !== undefined) {
    c.latestTime = str(field(v, 'datetime_created'));
  }
  if (field(v, 'name') !== undefined && inner !== undefined) {
    c.latestChapter = str(field(v, 'name'));
  }
  return c;
}

/** 章节分组（`comic2` 详情的 `groups`） */
export class Group {
  pathWord: string = 'default';
  name: string = '默认';
  count: number = 0;

  static from(v: ESObject, fallbackPath: string): Group {
    const g: Group = new Group();
    g.pathWord = str(field(v, 'path_word'), fallbackPath);
    g.name = str(field(v, 'name'), fallbackPath);
    g.count = int(field(v, 'count'));
    return g;
  }
}

/** 章节 */
export class Chapter {
  uuid: string = '';
  name: string = '';
  index: number = 0;
  /** 章节在漫画中的排序值（10/20/30…） */
  ordered: number = 0;
  /** **本话页数**（注意：列表里的 `count` 是"全漫话数"，不是页数） */
  size: number = 0;
  datetimeCreated: string = '';
  prev: string = '';
  next: string = '';
  /**
   * 分组标签（只有其他图源会填，如「单话」「单行本」「番外」，
   * 同组里混着话/卷时是「单行本 · 话」）。详情页据此分节展示；
   * 拷贝漫画等其它图源留空 → 就是原来的平铺。
   */
  grp: string = '';
  /**
   * 章节**实际所属的作品 id**（只有其他图源会填）。
   *
   * 其他图源常把同一部作品拆成"连载版 / 单行本版"两个作品页，详情页里
   * 「单话」那一组链接指向的是**另一个 id**。阅读时要按这个 id 拼章节页地址，
   * 否则会 404。为空时回退到当前作品 id。
   */
  comicId: string = '';

  static from(v: ESObject): Chapter {
    const c: Chapter = new Chapter();
    c.uuid = str(field(v, 'uuid'));
    c.name = str(field(v, 'name'));
    c.index = int(field(v, 'index'));
    c.ordered = int(field(v, 'ordered'));
    c.size = int(field(v, 'size'));
    c.datetimeCreated = str(field(v, 'datetime_created'));
    c.prev = str(field(v, 'prev'));
    c.next = str(field(v, 'next'));
    return c;
  }
}

/** 章节列表（含总数，用于"共 N 话"） */
export class ChapterList {
  list: Array<Chapter> = [];
  total: number = 0;

  static from(v: ESObject): ChapterList {
    const r: ChapterList = new ChapterList();
    const raw: Array<ESObject> = arr(field(v, 'list'));
    for (let i = 0; i < raw.length; i++) {
      r.list.push(Chapter.from(raw[i]));
    }
    r.total = int(field(v, 'total'), r.list.length);
    return r;
  }
}

/** 漫画详情（`/api/v3/comic2/{pathWord}`） */
export class ComicDetail {
  name: string = '';
  pathWord: string = '';
  cover: string = '';
  /** 漫画 UUID —— 云端订阅（收藏）写接口的 `comic_id` 就是它（见 `Comic.uuid`） */
  uuid: string = '';
  brief: string = '';
  popular: number = 0;
  status: string = '';
  /** 免费/收费等展示用文案 */
  freeTypeText: string = '';
  /**
   * 站点分级 `restrict.value` —— **详情接口才返回，列表接口一律没有**：
   * `0` 一般向(免費) · `1` 擦邊級(免費) · `2` 裸露級(免費) · `3` 情色級(收費)。
   *
   * 实测：`>=2` 的样本全是成人内容（`3` 全部 `free_type=2`），
   * `0/1` 的样本全是正常作品（擦邊級里是《暴力萬歲》《班上第二可愛的假小子》这类正常连载）。
   * 内容过滤把它当**硬判据**，见 `logic/ContentFilter.ets`。
   */
  restrictValue: number = 0;
  /** 分级展示文案（如「情色級(收費)」「擦邊級(免費)」） */
  restrictText: string = '';
  /** `free_type.value`：`1` 免費 / `2` 付費（付费本身不等于色情，只作参考） */
  freeTypeValue: number = 0;
  /** 是否被锁（需登录/需 VIP/地区限制） */
  isLock: boolean = false;
  isVip: boolean = false;
  authors: Array<Tag> = [];
  themes: Array<Tag> = [];
  groups: Array<Group> = [];
  lastChapterName: string = '';
  lastChapterUuid: string = '';
  datetimeUpdated: string = '';
  /** 站点字段 `reclass` 是否存在 —— 存在 ⇒ v1 布局（`/chapter/`），否则 v2（`/chapter2/`，当前 404） */
  hasReclass: boolean = false;

  get authorText(): string {
    return joinTags(this.authors);
  }

  get themeText(): string {
    return joinTags(this.themes, ' · ');
  }

  static from(v: ESObject): ComicDetail {
    const d: ComicDetail = new ComicDetail();
    const comic: ESObject = field(v, 'comic');
    d.name = str(field(comic, 'name'));
    d.pathWord = str(field(comic, 'path_word'));
    d.cover = str(field(comic, 'cover'));
    d.uuid = str(field(comic, 'uuid'));
    d.brief = str(field(comic, 'brief'));
    d.popular = int(field(comic, 'popular'));
    d.status = str(field(comic, 'status'));
    d.freeTypeText = str(field(field(comic, 'free_type'), 'display'));
    d.freeTypeValue = int(field(field(comic, 'free_type'), 'value'));
    d.restrictValue = int(field(field(comic, 'restrict'), 'value'));
    d.restrictText = str(field(field(comic, 'restrict'), 'display'));
    d.datetimeUpdated = str(field(comic, 'datetime_updated'));
    d.authors = tagsOf(field(comic, 'author'));
    d.themes = tagsOf(field(comic, 'theme'));
    const last: ESObject = field(comic, 'last_chapter');
    d.lastChapterName = str(field(last, 'name'));
    d.lastChapterUuid = str(field(last, 'uuid'));
    d.hasReclass = field(comic, 'reclass') !== undefined && field(comic, 'reclass') !== null;

    const groupsObj: ESObject = field(comic, 'groups');
    const g: ESObject | undefined = obj(groupsObj);
    if (g !== undefined) {
      const keys: string[] = Object.keys(g as Record<string, ESObject>);
      for (let i = 0; i < keys.length; i++) {
        d.groups.push(Group.from((g as Record<string, ESObject>)[keys[i]], keys[i]));
      }
    }
    if (d.groups.length === 0) {
      const def: Group = new Group();
      def.pathWord = 'default';
      def.name = '默认';
      d.groups.push(def);
    }
    return d;
  }
}

/** 一话的页面地址 */
export class ChapterPages {
  /** 显示顺序的图片 URL 数组（**hotmanga v1 里 contents 顺序就是显示顺序**） */
  urls: Array<string> = [];
  /** 章节名，用于阅读器顶栏 */
  chapterName: string = '';
  comicName: string = '';
  comicPathWord: string = '';
  /** 站点 `words` 字段存在时才会用到（COPY v2 布局才带，v1 恒为空） */
  words: Array<number> = [];

  static from(v: ESObject): ChapterPages {
    const p: ChapterPages = new ChapterPages();
    const ch: ESObject = field(v, 'chapter');
    const contents: Array<ESObject> = arr(field(ch, 'contents'));
    for (let i = 0; i < contents.length; i++) {
      const u: string = str(field(contents[i], 'url'));
      if (u.length > 0) {
        p.urls.push(u);
      }
    }
    // ★ 实测：hotmanga v1 的 contents 顺序即显示顺序（文件名 ...0001..0061 连续），
    //   且响应里**没有 words 字段**。fumiama 的 `words` 置换只在已下线的 COPY v2 上存在。
    //   这里仍保留"若有 words 就按 words 重排"的兼容分支，但绝不能凭空造一个默认置换。
    const wordsRaw: Array<ESObject> = arr(field(ch, 'words'));
    for (let i = 0; i < wordsRaw.length; i++) {
      p.words.push(int(wordsRaw[i]));
    }
    if (p.words.length === p.urls.length && p.urls.length > 0) {
      p.urls = ChapterPages.permute(p.urls, p.words);
    }
    p.chapterName = str(field(ch, 'name'));
    const comic: ESObject = field(v, 'comic');
    p.comicName = str(field(comic, 'name'));
    p.comicPathWord = str(field(comic, 'path_word'));
    return p;
  }

  /**
   * 显示第 i 页用的地址。
   * 站点给了 `words` 时语义是 `display[i] = contents[words.indexOf(i)]`
   * （fumiama `ViewMangaActivity.kt:397-407`）。
   */
  private static permute(urls: Array<string>, words: Array<number>): Array<string> {
    const out: Array<string> = [];
    for (let i = 0; i < urls.length; i++) {
      const at: number = words.indexOf(i);
      out.push(at >= 0 && at < urls.length ? urls[at] : urls[i]);
    }
    return out;
  }
}

/** 首页轮播项 */
export class Banner {
  cover: string = '';
  brief: string = '';
  /** 站内跳转路径，如 `/download`；`comic` 非空时才是漫画 */
  outUuid: string = '';
  pathWord: string = '';
  /** 漫画 UUID（`comic` 非空时才有）—— 详情页订阅要用它，见 `Comic.uuid` */
  uuid: string = '';
  title: string = '';

  static from(v: ESObject): Banner {
    const b: Banner = new Banner();
    b.cover = str(field(v, 'cover'));
    b.brief = str(field(v, 'brief'));
    b.outUuid = str(field(v, 'out_uuid'));
    const comic: ESObject = field(v, 'comic');
    b.pathWord = str(field(comic, 'path_word'));
    b.uuid = str(field(comic, 'uuid'));
    b.title = str(field(comic, 'name'), b.brief);
    return b;
  }
}

/** 专题 */
export class Topic {
  title: string = '';
  cover: string = '';
  pathWord: string = '';
  type: number = 0;

  static from(v: ESObject): Topic {
    const t: Topic = new Topic();
    t.title = str(field(v, 'title'));
    t.cover = str(field(v, 'cover'));
    t.pathWord = str(field(v, 'path_word'));
    t.type = int(field(v, 'type'));
    return t;
  }
}

/** 标签（题材/分区），来自 `theme/comic/count` 或 `filterIndex/comic/tags` */
export class Theme {
  name: string = '';
  pathWord: string = '';
  /** 该标签下的作品数（部分接口给 `count`，部分不给） */
  count: number = 0;

  static from(v: ESObject): Theme {
    const t: Theme = new Theme();
    t.name = str(field(v, 'name'));
    t.pathWord = str(field(v, 'path_word'));
    t.count = int(field(v, 'count'));
    return t;
  }
}

/** 带总数的分页结果 */
export class Page<T> {
  list: Array<T> = [];
  total: number = 0;
  limit: number = 0;
  offset: number = 0;
}

/**
 * 一条吐槽 / 评论。
 *
 * 实测字段（`GET https://api.mangacopy.com/api/v3/roasts?chapter_id=…`，
 * 见 `research/probe/m5-roasts.json`）：
 * ```json
 * { "id": 94210, "create_at": "2026-10-06 06:10:50",
 *   "user_id": "2a63…", "user_name": "laytea",
 *   "user_avatar": "https://s3.mangafunb.fun/user/cover/copymanga.png",
 *   "comment": "这是人类想出的剧情吗。…" }
 * ```
 * 注意正文键叫 `comment`，**不是** `content` / `text`。
 */
export class Comment {
  id: number = 0;
  userName: string = '';
  avatar: string = '';
  text: string = '';
  /** 站点原样的 `YYYY-MM-DD HH:MM:SS` */
  createAt: string = '';

  static from(v: ESObject): Comment {
    const c: Comment = new Comment();
    c.id = int(field(v, 'id'));
    c.userName = str(field(v, 'user_name'));
    c.avatar = str(field(v, 'user_avatar'));
    c.text = str(field(v, 'comment'));
    c.createAt = str(field(v, 'create_at'));
    return c;
  }

  /** 界面只显示到分钟：`2026-10-06 06:10` */
  get timeText(): string {
    return this.createAt.length >= 16 ? this.createAt.substring(0, 16) : this.createAt;
  }
}

/** 吐槽分页结果 */
export class CommentPage {
  list: Array<Comment> = [];
  total: number = 0;

  static from(v: ESObject): CommentPage {
    const p: CommentPage = new CommentPage();
    p.total = int(field(v, 'total'));
    const raw: Array<ESObject> = arr(field(v, 'list'));
    for (let i = 0; i < raw.length; i++) {
      p.list.push(Comment.from(raw[i]));
    }
    return p;
  }
}

/** 专题内容条目 */
export class TopicItem {
  title: string = '';
  cover: string = '';
  pathWord: string = '';
  comicPathWord: string = '';
  brief: string = '';

  static from(v: ESObject): TopicItem {
    const t: TopicItem = new TopicItem();
    t.title = str(field(v, 'title'));
    t.cover = str(field(v, 'cover'));
    t.pathWord = str(field(v, 'path_word'));
    t.brief = str(field(v, 'brief'));
    const comic: ESObject = field(v, 'comic');
    t.comicPathWord = str(field(comic, 'path_word'));
    return t;
  }
}