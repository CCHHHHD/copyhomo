/**
 * 设计常量与共享 UI 工具。
 *
 * 尺寸一律 vp、字号一律 fp；颜色一律走 `app.color.*` 语义资源
 * （`resources/base` + `resources/dark` 成对覆盖），不写死十六进制字面量 ——
 * 字面量既不能跟随深色模式，也不能参与 `uiMaterial` 的 `colorInvert` 反色。
 */
export class Ui {
  /** HDS 顶栏高度（HdsNavigation MINI 模式下的占位高度，用于内容首项留白） */
  static readonly TITLE_BAR_H: number = 56;
  /** HDS 页签条高度 */
  static readonly TAB_BAR_H: number = 56;
  /** 悬浮页签条与底部安全区之间的额外留白 */
  static readonly TAB_BOTTOM_GAP: number = 8;
  /** 列表末尾额外留白（避免最后一项贴住悬浮页签条） */
  static readonly CONTENT_END_EXTRA: number = 24;
  /** 页面左右边距 */
  static readonly PAGE_PAD: number = 16;

  static readonly SPACE_XS: number = 4;
  static readonly SPACE_SM: number = 8;
  static readonly SPACE_MD: number = 12;
  static readonly SPACE_LG: number = 16;
  static readonly SPACE_XL: number = 24;

  static readonly RADIUS_SM: number = 8;
  static readonly RADIUS_MD: number = 12;
  static readonly RADIUS_LG: number = 16;

  static readonly FONT_TITLE: number = 18;
  static readonly FONT_BODY: number = 14;
  static readonly FONT_CAPTION: number = 12;

  /** 封面宽高比（站点封面是 328x422） */
  static readonly COVER_RATIO: number = 422 / 328;
}

/**
 * 图标常量。
 *
 * ★ 每一个都必须先在
 *   `<DevEco>/sdk/default/openharmony/ets/build-tools/ets-loader/sysResource.js`
 *   的 symbol 段里核对过名字：写错的名字**编译能过**，运行时图标要么空白、
 *   要么直接崩，而且不会给出任何指向"图标名错了"的报错。
 *   已在本机 SDK 上实测 **不存在**、不要使用的名字：
 *   `chart_line` / `chart_bar` / `chart_bar_fill` / `chart_pie`（整个 `chart_*` 系列为空）、
 *   `books_vertical`（只有 `books_vertical_fill`）、`list_bullet_rectangle`、
 *   `arrow_up_arrow_down`、`tray`、`photo`、`line_horizontal_1/2/3`、`gear`
 *   （正解 `gearshape`）、`dot_3`（正解 `ellipsis_message`）。
 *
 *   校验方法（别用 Substring+IndexOf，未命中会抛"长度不能小于 0"）：
 *   ```
 *   $t = Get-Content sysResource.js -Raw
 *   $sym = $t.Substring(169448)            # symbol 段起点
 *   $all = [regex]::Matches($sym,'(?m)^\s{4,}([a-z0-9_]+)\s*:\s*\d+') |
 *          ForEach-Object { $_.Groups[1].Value }
 *   $all -contains 'ranking_fill'
 *   ```
 */
export class Icons {
  static readonly home: Resource = $r('sys.symbol.house');
  static readonly homeOn: Resource = $r('sys.symbol.house_fill');
  static readonly rank: Resource = $r('sys.symbol.ranking');
  static readonly rankOn: Resource = $r('sys.symbol.ranking_fill');
  static readonly search: Resource = $r('sys.symbol.magnifyingglass');
  static readonly library: Resource = $r('sys.symbol.book_pages');
  static readonly libraryOn: Resource = $r('sys.symbol.book_pages_fill');
  static readonly mine: Resource = $r('sys.symbol.person');
  static readonly mineOn: Resource = $r('sys.symbol.person_fill');
  static readonly back: Resource = $r('sys.symbol.chevron_left');
  static readonly next: Resource = $r('sys.symbol.chevron_right');
  static readonly close: Resource = $r('sys.symbol.xmark');
  static readonly refresh: Resource = $r('sys.symbol.arrow_clockwise');
  static readonly settings: Resource = $r('sys.symbol.gearshape');
  static readonly more: Resource = $r('sys.symbol.ellipsis_message');
  static readonly clock: Resource = $r('sys.symbol.clock');
  static readonly star: Resource = $r('sys.symbol.star');
  static readonly starFill: Resource = $r('sys.symbol.star_fill');
  static readonly trash: Resource = $r('sys.symbol.trash');
  static readonly chapterList: Resource = $r('sys.symbol.list_bullet');
  static readonly scroll: Resource = $r('sys.symbol.scroll_vertical');
  static readonly book: Resource = $r('sys.symbol.book');
  static readonly person: Resource = $r('sys.symbol.person');
  static readonly eye: Resource = $r('sys.symbol.eye');
  static readonly empty: Resource = $r('sys.symbol.doc_text');
  static readonly error: Resource = $r('sys.symbol.exclamationmark_circle');
  static readonly warn: Resource = $r('sys.symbol.exclamationmark_triangle');
  static readonly info: Resource = $r('sys.symbol.info_circle');
  static readonly lock: Resource = $r('sys.symbol.lock');
  static readonly heart: Resource = $r('sys.symbol.heart');
  static readonly heartFill: Resource = $r('sys.symbol.heart_fill');
  static readonly plus: Resource = $r('sys.symbol.plus');
  static readonly check: Resource = $r('sys.symbol.checkmark_circle');
  static readonly filter: Resource = $r('sys.symbol.sort');
  static readonly tags: Resource = $r('sys.symbol.square_grid_2x2');
  static readonly history: Resource = $r('sys.symbol.clock_fill');
  static readonly download: Resource = $r('sys.symbol.arrow_down_to_line');
  /** 吐槽 / 评论（`sys.symbol.message` 与 `message_fill` 均已在本机 SDK 核对存在） */
  static readonly comment: Resource = $r('sys.symbol.message');
  static readonly commentFill: Resource = $r('sys.symbol.message_fill');
}