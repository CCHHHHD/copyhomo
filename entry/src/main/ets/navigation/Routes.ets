import { str, field, int, bool } from '../common/Json';

/**
 * 路由名（`NavPathStack.pushPath({ name })` 用）。
 */
export class Routes {
  static readonly DETAIL: string = 'ComicDetail';
  static readonly READER: string = 'Reader';
  static readonly LIST: string = 'ComicList';
  static readonly SETTINGS: string = 'Settings';
  static readonly LOGIN: string = 'Login';
  /** 已下载章节列表（书架"下载"页 → 某本漫画的二级页） */
  static readonly DL_CHAPTERS: string = 'DlChapters';
}

/**
 * 通用列表页的形态。
 *
 * 把它做成一个页面而不是七个：这些列表的**布局完全一样**
 * （封面网格 + 分页 + 底部状态），差别只在"下一批数据从哪个接口取"。
 * 每复制一份页面就多一份会各自漂移的代码。
 */
export enum ListKind {
  /** 排行（date_type + audience_type） */
  RANK = 0,
  /** 最近更新（`ordering=-datetime_updated`） */
  LATEST = 1,
  /** 按人气（`ordering=-popular`） */
  POPULAR = 2,
  /** 按题材筛选（`theme=<path_word>`） */
  THEME = 3,
  /** 关键词搜索 */
  SEARCH = 4,
  /** 云端订阅（需登录，未登录会 401） */
  COLLECT = 5,
  /** 专题内容 */
  TOPIC = 6,
  /**
   * ★ 这里原先还有 `FINISHED = 7` / `ONGOING = 8`（已完结 / 连载中）。
   *   实测这两个入口**不可能正确**：`/api/v3/comics` 完全忽略进度参数，
   *   `top=finish`、`top=ongoing`、`status=finish`、`done=1`、`is_finish=1`
   *   五组请求的 `results.total` 与首条作品**一模一样**（都是 51276 / 怠尊祕史，
   *   见 `research/probe/filter2.ps1`）。官方筛选目录
   *   `/api/v3/h5/filterIndex/comic/tags` 也只给出两个维度：`theme` 与
   *   `ordering ∈ {datetime_updated, popular}` —— **站点自己就没有进度筛选**。
   *   留着枚举值只会让人以为能按进度筛，所以删掉，值 7 / 8 就此空缺。
   */
  /** 云端浏览历史（需登录） */
  CLOUD_HISTORY = 9,
  /** 分类筛选（题材 `theme` + 排序 `ordering`，见 `ComicListPage.filterBar()`） */
  BROWSE = 10
}

export class DetailParam {
  pathWord: string = '';
  name: string = '';
  cover: string = '';
  /** 漫画 UUID —— 云端订阅（收藏）要它；列表页拿得到就带过来（详情页兜底用 `ComicDetail.uuid`） */
  uuid: string = '';
}

export class ReaderParam {
  pathWord: string = '';
  chapterUuid: string = '';
  chapterName: string = '';
  comicName: string = '';
  cover: string = '';
  /** true = 读超分版（从"XX-超分"栏目进入；与在线阅读/原版下载阅读完全隔离） */
  sr: boolean = false;
  /**
   * true = 忽略本地进度、从本话第一页开始。
   * 用于下载页的「从头开始」：那一步点的是"第一话"，但第一话可能正是
   * 上次停下的地方，不强制忽略就会又跳回上次那一页。
   */
  fromStart: boolean = false;
  /**
   * 指定要落在第几页（1-based）；0 = 不指定（按进度恢复）。
   * 书签跳转用它 —— 那一页未必是"上次读到的页"，所以不能用进度恢复。
   */
  page: number = 0;
}

export class ListParam {
  kind: number = ListKind.LATEST;
  title: string = '';
  /** SEARCH：关键词；THEME：题材 path_word；TOPIC：专题 path_word */
  arg: string = '';
  /** RANK：`day` / `week` / `month` */
  dateType: string = 'week';
  /** RANK：`male` / `female` */
  audienceType: string = 'male';
  /** SEARCH：`''` / `name` / `author` */
  qType: string = '';
  /** 主题 path_word */
  theme: string = '';
}

/** 已下载章节列表页（二级页）的参数：只认 pathWord，其余从下载库现取 */
export class DlParam {
  pathWord: string = '';
  comicName: string = '';
  cover: string = '';
  /** true = 这是"XX-超分"组（章节列表来自超分库） */
  sr: boolean = false;
}

/**
 * 路由参数的收敛层。
 *
 * `pushPath` 传进来的 `param` 是 `ESObject`，页面侧若直接 `as` 断言，
 * 一旦上游漏字段就会在运行期炸在某个不知名的 `Text` 上。
 * 这里逐字段收敛并给默认值，页面拿到的永远是形状正确的对象。
 */
export function asDetailParam(v: ESObject): DetailParam {
  const p: DetailParam = new DetailParam();
  p.pathWord = str(field(v, 'pathWord'));
  p.name = str(field(v, 'name'));
  p.cover = str(field(v, 'cover'));
  p.uuid = str(field(v, 'uuid'));
  return p;
}

export function asReaderParam(v: ESObject): ReaderParam {
  const p: ReaderParam = new ReaderParam();
  p.pathWord = str(field(v, 'pathWord'));
  p.chapterUuid = str(field(v, 'chapterUuid'));
  p.chapterName = str(field(v, 'chapterName'));
  p.comicName = str(field(v, 'comicName'));
  p.cover = str(field(v, 'cover'));
  p.sr = bool(field(v, 'sr'));
  p.fromStart = bool(field(v, 'fromStart'));
  p.page = int(field(v, 'page'));
  return p;
}

export function asListParam(v: ESObject): ListParam {
  const p: ListParam = new ListParam();
  p.kind = int(field(v, 'kind'), ListKind.LATEST);
  p.title = str(field(v, 'title'));
  p.arg = str(field(v, 'arg'));
  p.dateType = str(field(v, 'dateType'), 'week');
  p.audienceType = str(field(v, 'audienceType'), 'male');
  p.qType = str(field(v, 'qType'));
  p.theme = str(field(v, 'theme'));
  return p;
}

export function asDlParam(v: ESObject): DlParam {
  const p: DlParam = new DlParam();
  p.pathWord = str(field(v, 'pathWord'));
  p.comicName = str(field(v, 'comicName'));
  p.cover = str(field(v, 'cover'));
  p.sr = bool(field(v, 'sr'));
  return p;
}