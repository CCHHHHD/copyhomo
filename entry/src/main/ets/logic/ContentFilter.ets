import { Prefs } from '../common/Prefs';
import { Logger } from '../common/Logger';
import { arr, parse, str } from '../common/Json';
import { Comic, ComicDetail, Banner, Tag, Theme, Topic } from '../model/Models';

const TAG: string = 'ContentFilter';

/** 「已确认成人」的 path_word 落盘键 */
const KEY_BLOCKED: string = 'blockedComics';
/** 记录上限：它的用途只是"确认过的别再出现"，不需要无限增长 */
const MAX_BLOCKED: number = 500;

/** AppStorage 里的版本号：过滤规则/屏蔽记录变了就 +1，页面用 `@Watch` 收到后清掉自己已加载的条目 */
const KEY_VERSION: string = 'contentFilterVersion';

/**
 * 逐条核验结论的落盘键，元素形如 `path_word=restrict值`。
 *
 * ★ 为什么必须缓存原始值而不是"安全/成人"布尔：
 *   站点分级是 `0/1/2/3`，阈值可调（标准挡 >=2、严格挡 >=1）。
 *   存原始值的话，用户把阈值调到严格时，之前核过的 `restrict=1` 条目**不用重新联网**就能立刻被挡住。
 */
const KEY_VERDICTS: string = 'adultVerdicts';
/** 核验结论上限（含安全结论，所以要留大一些） */
const MAX_VERDICTS: number = 1200;

/** 标题命中即隐藏（简繁日三套写法都列上；比较前统一转小写，所以 ASCII 词一律写小写） */
const TITLE_WORDS: Array<string> = [
  // —— 站点版本标记：去掉马赛克 ⇒ 必然露骨 ——
  '無修正', '无修正', '無修', '无修', '無碼', '无码', 'r18', 'r-18', '18禁',
  // —— 站点/分类词 ——
  '里番', '裡番', '成人', '情色', '色情', '好色', 'hentai', 'nsfw', 'porn',
  // —— 日文露骨词 ——
  'エロ', 'えっち', 'エッチ', 'セックス', 'ヌード', '痴女', '痴態', '恥態', '痴漢', '癡漢',
  '寝取', 'ntr', '中出', 'ぶっかけ', '顔射', '潮吹', '放尿', '淫', '猥褻', 'わいせつ',
  '調教', '陵辱', 'レイプ', '強姦', '受精', '種付け', '孕ま', '妊娠',
  '肉便器', 'オナニー', '風俗', 'ソープ', 'デリヘル', 'パイズリ', '巨乳', '爆乳',
  '性欲', '性交', '発情', '催淫', '媚薬', 'アクメ', '射精', '精液', 'ペニス', 'おっぱい',
  'おちんちん', 'ふたなり', '触手', '獣姦', '近親', '売春', '援交', 'ラブホ', '盗撮', '催眠',
  '露出狂', '露出プレイ', '露出症', '風俗嬢', '風俗店',
  // —— 中文露骨词（简体 + 繁体） ——
  '強暴', '强暴', '强奸', '輪姦', '轮奸', '迷姦', '迷奸', '调教', '中出', '内射', '內射',
  '口交', '乳交', '肛交', '颜射', '顏射', '高潮', '啊嘿顏', '啊嘿颜', '肉棒', '肉穴', '性奴',
  '性爱', '性愛', '做爱', '做愛', '破处', '破處', '阴毛', '陰毛', '阴唇', '陰唇',
  '阴道', '陰道', '性器', '生殖器', '精子', '勃起', '自慰', '手淫', '賣淫', '卖淫',
  '賣春', '卖春', '全裸', '裸體', '裸体', '发情', '發情', '性慾', '情欲', '情慾',
  '淫亂', '淫乱', '淫蕩', '淫荡', '催情', '春藥', '春药', '媚藥', '觸手', '兽交', '獸交'
];

/**
 * 题材（theme）标签命中即隐藏。
 *
 * ★ 只有「無修正 / Uncensored」这类**站点自己声明去码**的标签才当硬判据；
 *   `C99`–`C108`（同人展）、`彩色`、`愛情`、`TL` 这些正常作品也在用，绝不能当成人标签
 *   —— 实测 `(C103)`/`(C105)` 的同人条目就是 `restrict=0` 的一般向。
 */
const THEME_WORDS: Array<string> = [
  '無修正', '无修正', 'uncensored', '無碼', '无码', '成人', 'adult', '情色', '色情', 'hentai', 'r18'
];

/**
 * 首页整段屏蔽。
 *
 * ★ 依据（实测 `/api/v3/h5/homeIndex` 抽样，共 18 条）：
 *   - `rankWeeklyChargeComics`（收費漫畫榜）6/6 全是 `restrict=3 / free_type=2`
 *   - `updateWeeklyChargeComics`（收費漫畫更新）6/6 同上
 *   - `rankWeeklyChargeCartoons`（收費卡通榜）整段是无修版里番
 *   `updateWeeklyChargeCartoons`（收費卡通更新）**不整段砍**：实测该段混有
 *   PSYREN、魔法少女育成計劃 restart 等正常番，只按条目过滤（里番条目标题都带"無修"）。
 *
 * 首页剩下能拿到的只有 `recComics`/`recCartoons` 两段带条目级标签（其余段 theme/females 全空）。
 */
const SECTION_BLOCK: Array<string> = [
  'rankWeeklyChargeComics', 'updateWeeklyChargeComics', 'rankWeeklyChargeCartoons'
];

/**
 * 匹配前先从文本里挖掉的**反例**片段（只用于标题）。
 *
 * ★ 实测踩到的误伤：`戰姬求生記-背負異世界命運的不正經異性交流` 里
 *   「異**性交**流」含子串「性交」，被标题词表命中，而它是排行榜上的正常连载。
 *   把这类片段先删掉再匹配，比把「性交」整条去掉安全（日文标题里「性交」是真信号）。
 */
const TITLE_EXCEPTIONS: Array<string> = ['異性交', '异性交'];

/**
 * 成人内容过滤。
 *
 * ## 为什么要做三层（站点的数据形态决定的，不是设计偏好）
 *
 * 1. **榜单/列表接口根本不返回分级字段**：`/api/v3/comics`、`/search/comic`、
 *    `/api/v3/ranks`、`/api/v3/recs`、`/h5/homeIndex` 的条目里**没有** `restrict` / `free_type`，
 *    只有 name / path_word / cover / author / theme / females / males。
 *    ⇒ 列表层只能用站点给的**标签**（`females`/`males` 角色标签、`theme` 题材标签）
 *      加上标题关键词来挡。
 * 2. **标签召回不全**：`free_type=1`（免费）不等于安全 —— 实测免费库里存在
 *    `restrict=2`（裸露級）的作品，且它们的 `theme`/`females` 都是空的，只有标题看出来。
 * 3. **`/api/v3/comic2/{pw}` 详情里有站点的分级**（这是唯一权威判据）：
 *    `restrict.value` 0=一般向(免費) · 1=擦邊級(免費) · 2=裸露級(免費) · 3=情色級(收費)。
 *    打开详情时按它做**硬判定**，命中的 path_word 记下来（落盘），
 *    以后这个作品在**任何列表里都不再出现**（列表接口不给分级，只能靠记）。
 *
 * ## 分层职责
 *
 * | 层 | 位置 | 依据 |
 * |---|---|---|
 * | 首页整段 | `HomeData.from` | 段名 + 实测构成（见 `SECTION_BLOCK`） |
 * | 条目层 | `ComicSource.reload/append`、`HomeData.from` | `females`/`males` 非空、`theme` 命中、标题关键词、已记录的 path_word |
 * | 详情层 | `Api.comicDetail` + `ComicDetailPage` | 站点 `restrict.value >= level` |
 * | 本地书架 | `LocalLibrary` | 条目层同一套判据（历史里可能留有过滤上线前看过的作品） |
 *
 * ## 阈值
 *
 * 默认 `level = 2`：只挡「裸露級 / 情色級」，**保留 `restrict=1` 的擦邊級**
 * （实测擦邊級多是正常连载，如《暴力萬歲》《班上第二可愛的假小子》，
 * 一刀切会把正常内容一起挡掉）。想更严可以在设置页调成 1。
 */
export class ContentFilter {
  /** 页面监听用的 AppStorage 键（`@StorageProp(...) @Watch(...)`） */
  static readonly KEY_VERSION: string = KEY_VERSION;
  /** 标准：屏蔽 `restrict >= 2`（裸露級 / 情色級） */
  static readonly LEVEL_STANDARD: number = 2;
  /** 严格：屏蔽 `restrict >= 1`（连擦邊級一起） */
  static readonly LEVEL_STRICT: number = 1;

  private static level: number = 2;
  private static ready: boolean = false;
  /** 已确认成人的 path_word（详情页 `restrict` 判定出来的） */
  private static blocked: Array<string> = [];
  /** 逐条核验过的分级：`path_word=restrict值`，最近核验的排在最前 */
  private static verdicts: Array<string> = [];
  /** 结论有改动但还没落盘（`AdultScanner` 一批核完调一次 `flushVerdicts`，避免每条都写一次盘） */
  private static verdictsDirty: boolean = false;

  /** `EntryAbility.onCreate` 里调用一次（早于任何页面加载） */
  static init(level: number): void {
    ContentFilter.level = ContentFilter.normalizeLevel(level);
    if (ContentFilter.ready) {
      return;
    }
    ContentFilter.ready = true;
    ContentFilter.blocked = ContentFilter.load();
    ContentFilter.verdicts = ContentFilter.loadVerdicts();
    AppStorage.setOrCreate<number>(KEY_VERSION, 0);
    Logger.i(TAG, `内容过滤就绪：阈值 restrict>=${ContentFilter.level}，`
      + `已记录屏蔽 ${ContentFilter.blocked.length} 部，已核验 ${ContentFilter.verdicts.length} 部`);
  }

  /** 设置页改阈值用（规则变了要把页面已加载的条目也清一遍，所以 bump 版本号） */
  static setLevel(level: number): void {
    const v: number = ContentFilter.normalizeLevel(level);
    if (v === ContentFilter.level) {
      return;
    }
    ContentFilter.level = v;
    ContentFilter.bump();
  }

  static currentLevel(): number {
    return ContentFilter.level;
  }

  private static normalizeLevel(level: number): number {
    return level <= ContentFilter.LEVEL_STRICT ? ContentFilter.LEVEL_STRICT : ContentFilter.LEVEL_STANDARD;
  }

  // ------------------------------------------------------------------ 已记录的屏蔽

  static isBlocked(pathWord: string): boolean {
    return pathWord.length > 0 && ContentFilter.blocked.indexOf(pathWord) >= 0;
  }

  static blockedCount(): number {
    return ContentFilter.blocked.length;
  }

  /**
   * 记下一个"站点分级判定为成人"的作品。
   *
   * 落盘是必要的：列表接口不返回分级，没有这份记录的话，
   * 同一个作品换个列表（搜索/排行/订阅）又会重新出现。
   */
  static block(pathWord: string, name: string): void {
    if (pathWord.length === 0 || ContentFilter.blocked.indexOf(pathWord) >= 0) {
      return;
    }
    ContentFilter.blocked.unshift(pathWord);
    while (ContentFilter.blocked.length > MAX_BLOCKED) {
      ContentFilter.blocked.pop();
    }
    Prefs.putString(KEY_BLOCKED, JSON.stringify(ContentFilter.blocked));
    ContentFilter.bump();
    Logger.i(TAG, `已屏蔽：${name}（${pathWord}），累计 ${ContentFilter.blocked.length} 部`);
  }

  static clearBlocked(): void {
    ContentFilter.blocked = [];
    Prefs.putString(KEY_BLOCKED, JSON.stringify(ContentFilter.blocked));
    ContentFilter.bump();
  }

  // ------------------------------------------------------------------ 逐条核验结论

  /**
   * 取某部作品「核验过的分级」，`-1` 表示还没核过。
   *
   * ★ 存在的理由：**所有产出列表的接口都不返回 `restrict`**
   *   （`/api/v3/comics`、`/api/v3/search/comic`、`/api/v3/ranks`、首页各段实测逐条 MISSING），
   *   分级只在 `/api/v3/comic2/{pw}` 的 `results.comic.restrict` 里。
   *   所以"某个入口的成人条目要像不存在一样"，只能靠逐条核验 + 把结论记住。
   */
  static verdictOf(pathWord: string): number {
    if (pathWord.length === 0) {
      return -1;
    }
    const k: string = pathWord + '=';
    for (let i = 0; i < ContentFilter.verdicts.length; i++) {
      const e: string = ContentFilter.verdicts[i];
      if (e.indexOf(k) === 0) {
        return ContentFilter.toInt(e.substring(k.length));
      }
    }
    return -1;
  }

  /** 记下核验结论（只改内存，落盘交给 `flushVerdicts` 批量做） */
  static setVerdict(pathWord: string, restrictValue: number): void {
    if (pathWord.length === 0 || restrictValue < 0 || restrictValue > 9) {
      return;
    }
    const k: string = pathWord + '=';
    const next: Array<string> = [k + restrictValue];
    for (let i = 0; i < ContentFilter.verdicts.length; i++) {
      if (ContentFilter.verdicts[i].indexOf(k) !== 0) {
        next.push(ContentFilter.verdicts[i]);
      }
    }
    while (next.length > MAX_VERDICTS) {
      next.pop();
    }
    ContentFilter.verdicts = next;
    ContentFilter.verdictsDirty = true;
  }

  /** 一批核验结束后落盘一次（每条都写盘会让列表滑动明显发涩） */
  static flushVerdicts(): void {
    if (!ContentFilter.verdictsDirty) {
      return;
    }
    ContentFilter.verdictsDirty = false;
    Prefs.putString(KEY_VERDICTS, JSON.stringify(ContentFilter.verdicts));
  }

  static verdictCount(): number {
    return ContentFilter.verdicts.length;
  }

  /** 已核验过的作品在**当前阈值**下算不算成人（阈值从标准调到严格也能立刻生效，不用重新联网） */
  static isAdultVerdict(pathWord: string): boolean {
    const v: number = ContentFilter.verdictOf(pathWord);
    return v >= 0 && ContentFilter.isAdultRestrict(v);
  }

  private static toInt(text: string): number {
    const n: number = Number.parseInt(text, 10);
    return Number.isNaN(n) ? -1 : n;
  }

  private static loadVerdicts(): Array<string> {
    const raw: string = Prefs.getString(KEY_VERDICTS, '');
    if (raw.length === 0) {
      return [];
    }
    const v: ESObject | undefined = parse(raw);
    if (v === undefined) {
      return [];
    }
    const a: Array<ESObject> = arr(v);
    const out: Array<string> = [];
    for (let i = 0; i < a.length; i++) {
      const s: string = str(a[i]);
      if (s.indexOf('=') > 0) {
        out.push(s);
      }
    }
    return out;
  }

  private static load(): Array<string> {
    const raw: string = Prefs.getString(KEY_BLOCKED, '');
    if (raw.length === 0) {
      return [];
    }
    const v: ESObject | undefined = parse(raw);
    if (v === undefined) {
      return [];
    }
    const a: Array<ESObject> = arr(v);
    const out: Array<string> = [];
    for (let i = 0; i < a.length; i++) {
      const s: string = str(a[i]);
      if (s.length > 0) {
        out.push(s);
      }
    }
    return out;
  }

  private static bump(): void {
    const v: number = AppStorage.get<number>(KEY_VERSION) ?? 0;
    AppStorage.setOrCreate<number>(KEY_VERSION, v + 1);
  }

  // ------------------------------------------------------------------ 条目层判据

  /** 详情层的硬判据：站点的 `restrict.value` 到没到阈值 */
  static isAdultRestrict(restrictValue: number): boolean {
    return restrictValue >= ContentFilter.level;
  }

  static isAdultDetail(d: ComicDetail): boolean {
    return ContentFilter.isAdultRestrict(d.restrictValue);
  }

  /** 标题里有没有露骨词 */
  static hideName(name: string): boolean {
    return ContentFilter.hit(ContentFilter.scrub(name), TITLE_WORDS);
  }

  /** 题材标签（名字或 path_word）命中成人题材 */
  static hideTag(t: Tag): boolean {
    return ContentFilter.hit(t.name, THEME_WORDS) || ContentFilter.hit(t.pathWord, THEME_WORDS);
  }

  /** 首页段是否整段不展示 */
  static hideSection(key: string): boolean {
    return SECTION_BLOCK.indexOf(key) >= 0;
  }

  static hideTopic(t: Topic): boolean {
    return ContentFilter.hideName(t.title) || ContentFilter.isBlocked(t.pathWord);
  }

  /**
   * 首页轮播条目。
   *
   * 实测 `banners[i].comic` 里**没有** `restrict`，只有 `name`/`path_word`/`cover`，
   * 所以轮播是"词表 + 核验结论"两道，核验由 `AdultScanner` 补上
   * （真实漏点：首条轮播 `おいでよ！水龍敬ランド` 就是标题看不出来的成人作品）。
   */
  static hideBanner(b: Banner): boolean {
    return ContentFilter.hideName(b.title)
      || ContentFilter.isBlocked(b.pathWord)
      || ContentFilter.isAdultVerdict(b.pathWord);
  }

  /**
   * 列表条目该不该隐藏。
   *
   * 四个**硬信号**（命中任一即隐藏）：
   * 1. 已记录（详情页确认过成人）；
   * 2. 逐条核验过的分级（列表接口不给 restrict，这是唯一能覆盖"标题正常、题材空白"的成人作品的路）；
   * 3. 站点给的 `females`/`males` **角色标签非空** —— 实测成人条目恒有 3–15 个
   *    （大胸(女)/中出(女)/寢取(NTR)(女)/高潮臉(女)…），而 35+ 部正常作品**无一例外全为空**，
   *    精度很高（召回不全，兜底交给详情层）；
   * 4. 题材标签命中词表。
   *
   * 外加一道**猜测式**的"标题词表"过滤（`byTitle`，默认开）。
   * ★ `byTitle = false` 是**宽松档**（搜索 → 详情 → 阅读器链路用）：跳过标题词表 ——
   *   它是**子串匹配**，误伤率高到会砸正常作品。实例：「楠木同学高中出道失败了」是一般向，
   *   却因标题里"高**中出**道"含子串"中出"被整条斩掉，搜索完全搜不到。
   *   宽松档下四个硬信号全部保留：真正的成人作品（标签/核验/记录）照样拦得住；
   *   万一漏网，详情页的 `restrict` 硬判据 + 阅读器兜底仍会各拦一道。
   */
  static hideComic(c: Comic, byTitle: boolean = true): boolean {
    if (c.pathWord.length > 0 && ContentFilter.isBlocked(c.pathWord)) {
      return true;
    }
    // 逐条核验过的分级（列表接口不给 restrict，这是唯一能覆盖"标题正常、题材空白"的成人作品的路）
    if (ContentFilter.isAdultVerdict(c.pathWord)) {
      return true;
    }
    if (byTitle && ContentFilter.hideName(c.name)) {
      return true;
    }
    if (c.females.length > 0 || c.males.length > 0) {
      return true;
    }
    for (let i = 0; i < c.themes.length; i++) {
      if (ContentFilter.hideTag(c.themes[i])) {
        return true;
      }
    }
    return false;
  }

  /** `byTitle` 默认与 `hideComic` 一致；搜索链路传 `false`（宽松档） */
  static filterList(list: Array<Comic>, byTitle: boolean = true): Array<Comic> {
    const out: Array<Comic> = [];
    for (let i = 0; i < list.length; i++) {
      if (!ContentFilter.hideComic(list[i], byTitle)) {
        out.push(list[i]);
      }
    }
    return out;
  }

  /** 题材列表里把成人题材（無修正/Uncensored…）去掉，避免用户点进去只看得到被过滤的空列表 */
  static filterThemes(list: Array<Theme>): Array<Theme> {
    const out: Array<Theme> = [];
    for (let i = 0; i < list.length; i++) {
      const t: Theme = list[i];
      if (!ContentFilter.hit(t.name, THEME_WORDS) && !ContentFilter.hit(t.pathWord, THEME_WORDS)) {
        out.push(t);
      }
    }
    return out;
  }

  /** 把标题里的反例片段挖掉（大小写无关由 `hit` 统一处理，这里只在原串上做删除） */
  private static scrub(text: string): string {
    let out: string = text;
    for (let i = 0; i < TITLE_EXCEPTIONS.length; i++) {
      const bad: string = TITLE_EXCEPTIONS[i];
      if (out.indexOf(bad) >= 0) {
        out = out.split(bad).join('　');
      }
    }
    return out;
  }

  private static hit(text: string, words: Array<string>): boolean {
    if (text.length === 0) {
      return false;
    }
    const t: string = text.toLowerCase();
    for (let i = 0; i < words.length; i++) {
      if (t.indexOf(words[i]) >= 0) {
        return true;
      }
    }
    return false;
  }
}
