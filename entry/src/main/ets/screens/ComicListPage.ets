import { Api } from '../api/CopyApi';
import { Comic, TopicItem, Theme } from '../model/Models';
import { Feed } from '../logic/Feed';
import { ComicSource, LoadState } from '../state/Sources';
import { Ui } from '../common/Ui';
import { Logger } from '../common/Logger';
import { ImmersiveWindow } from '../common/ImmersiveWindow';
import { DeviceForm } from '../common/DeviceForm';
import { ListParam, ListKind, DetailParam, Routes } from '../navigation/Routes';
import { HdsNavDestination, HdsNavDestinationTitleMode } from '@kit.UIDesignKit';
import { CoverCard } from '../components/ComicViews';
import { HdsBars } from '../common/HdsBars';
import { SystemMaterial, MaterialTier } from '../common/SystemMaterial';
import { FilterChip } from '../components/FilterChip';
import { LoadingView, EmptyView, ErrorView, ListFooter, TopSpacer, BottomSpacer } from '../components/StateViews';
import { ContentFilter } from '../logic/ContentFilter';

const TAG: string = 'ListPage';

/**
 * 通用漫画列表页。
 *
 * 排行 / 最近更新 / 分类浏览 / 搜索 / 云端订阅 / 专题 —— 这一整套的布局完全一样，
 * 差别只在"下一批数据从哪个接口取"。做成一个页面而不是七个：
 * 每复制一份页面就多一份会各自漂移的代码。
 */
@Component
export struct ComicListPage {
  param: ListParam = new ListParam();
  stack: NavPathStack = new NavPathStack();

  @StorageProp(ImmersiveWindow.KEY_TOP) topInset: number = 0;
  @StorageProp(ImmersiveWindow.KEY_BOTTOM) bottomInset: number = 0;
  /** 窗口宽度：网格列数随它实时重排（旋转/分屏后不会还按旧宽度排） */
  @StorageProp(ImmersiveWindow.KEY_W) winW: number = 0;
  /**
   * 内容过滤的版本号。
   *
   * ★ 为什么需要它：列表接口不返回分级，成人判定只能在**打开详情**时才拿到；
   *   用户从详情页返回时，这一页还活着、DSL 里已经渲染过那一条。
   *   `ContentFilter` 每次学到新条目就 +1，这里收到通知后把已加载的条目再清一遍。
   */
  @StorageProp(ContentFilter.KEY_VERSION) @Watch('onFilterChanged') filterVersion: number = 0;

  /** 数据源由页面持有（身份必须稳定，见 `Feed.source` 的注释） */
  @State private source: ComicSource = new ComicSource();
  /** 材质档位：顶栏的沉浸光感跟随"设置 → 材质"这一档（与首页同一份样式） */
  @StorageProp(SystemMaterial.KEY_TIER) materialTier: MaterialTier = MaterialTier.AUTO;
  /** 顶栏的滚动渐变模糊要绑一个 Scroller 才会跟手（与首页 `bindToScrollable` 同理） */
  private bodyScroller: Scroller = new Scroller();
  /** 镜像出来的加载状态：`Feed` 内部字段不是可观测对象 */
  @State private fState: LoadState = LoadState.IDLE;
  @State private fErr: string = '';
  @State private fTotal: number = 0;
  @State private fCount: number = 0;
  @State private fMore: boolean = true;
  /** 筛选条件的界面副本（改动后重建 Feed 并重新拉第一页） */
  @State private dateType: string = 'week';
  @State private audienceType: string = 'male';
  @State private qType: string = '';
  /**
   * 分类页（`ListKind.BROWSE`）的两个维度。
   *
   * ★ 只有这两个，因为官方筛选目录只给这两个：`/api/v3/h5/filterIndex/comic/tags`
   *   的 `results` 就 `{ theme: [...], ordering: [...] }` 两个键，
   *   `ordering` 只有 `datetime_updated` 与 `popular`。
   *   （曾按上游加了"已完结 / 连载中"，实测接口完全忽略进度参数 —— 见 `Routes.ListKind`。）
   */
  @State private browseTheme: string = '';
  @State private browseOrder: string = '-datetime_updated';
  /** 题材目录，进页面时拉一次 */
  @State private themes: Array<Theme> = [];

  private feed: Feed | undefined = undefined;

  aboutToAppear(): void {
    this.dateType = this.param.dateType;
    this.audienceType = this.param.audienceType;
    this.qType = this.param.qType;
    this.browseTheme = this.param.theme;
    this.buildFeed();
    this.reload();
    if (this.param.kind === ListKind.BROWSE) {
      this.loadThemes();
    }
  }

  /** 题材目录：拉一次就够（站点固定 20 多个题材，不是分页数据） */
  private async loadThemes(): Promise<void> {
    if (this.themes.length > 0) {
      return;
    }
    const list: Array<Theme> = await Api.themes();
    this.themes = list;
    Logger.i(TAG, `分类题材载入 ${list.length} 个`);
  }

  /** 过滤规则/屏蔽记录变了（详情页刚学会一条、设置里调了阈值）：清掉已加载的成人条目 */
  private onFilterChanged(): void {
    if (this.source.purgeHidden()) {
      this.pull();
    }
  }

  /** 按 `ListParam.kind` 组装装载器 */
  private buildFeed(): void {
    const p: ListParam = this.param;
    const kind: number = p.kind;
    const dt: string = this.dateType;
    const at: string = this.audienceType;
    const qt: string = this.qType;
    const arg: string = p.arg;
    const theme: string = p.theme;

    if (kind === ListKind.RANK) {
      this.feed = new Feed(
        (o: number) => Api.ranks(dt, at, o),
        `rank-${dt}-${at}`,
        () => Api.rankTotal(dt, at),
        this.source);
    } else if (kind === ListKind.SEARCH) {
      this.feed = new Feed(
        (o: number) => Api.search(arg, qt, o),
        `search-${arg}-${qt}`,
        () => Api.searchTotal(arg, qt),
        this.source);
    } else if (kind === ListKind.COLLECT) {
      this.feed = new Feed(
        (o: number) => Api.collects(o),
        'collect',
        undefined,
        this.source);
    } else if (kind === ListKind.CLOUD_HISTORY) {
      this.feed = new Feed(
        (o: number) => Api.browseHistory(o),
        'cloud-history',
        undefined,
        this.source);
    } else if (kind === ListKind.BROWSE) {
      this.feed = new Feed(
        (o: number) => Api.comics(o, this.browseOrder, '', this.browseTheme),
        `browse-${this.browseOrder}-${this.browseTheme}`,
        () => Api.comicsTotal(this.browseOrder, this.browseTheme),
        this.source);
    } else if (kind === ListKind.THEME || kind === ListKind.POPULAR) {
      this.feed = new Feed(
        (o: number) => Api.comics(o, '-popular', '', theme),
        `comics-popular-${theme}`,
        () => Api.comicsTotal('-popular', theme),
        this.source);
    } else if (kind === ListKind.TOPIC) {
      this.feed = new Feed(
        (o: number) => ComicListPage.topicAsComics(arg, o),
        `topic-${arg}`,
        undefined,
        this.source);
    } else {
      // LATEST：最近更新
      this.feed = new Feed(
        (o: number) => Api.comics(o, '-datetime_updated', ''),
        'comics-latest',
        () => Api.comicsTotal('-datetime_updated', ''),
        this.source);
    }
  }

  /**
   * 网格列数：手机维持 3 列；屏越宽列越多，单列封面始终压在 160vp 以内。
   *
   * ★ 这里原先写死 `'1fr 1fr 1fr'`，平板横屏上一列能到 400vp+，
   *   一屏只剩三张大图。与搜索/书架页共用 `DeviceForm.gridCols`，
   *   同一套断点，改完各页面观感一致。
   */
  private listCols(): number {
    return DeviceForm.gridCols(this.winW - 2 * Ui.PAGE_PAD, Ui.SPACE_MD, 160, 3, 8);
  }

  /**
   * 专题条目 → 通用漫画形态。
   *
   * 专题接口返回的是 `TopicItem`（`title` 而不是 `name`，跳转键在 `comic_path_word`），
   * 这里在进入列表页之前就归一化，页面里不必再为专题写分支。
   */
  private static async topicAsComics(pathWord: string, offset: number): Promise<Array<Comic>> {
    const items: Array<TopicItem> = await Api.topicItems(pathWord, offset);
    const out: Array<Comic> = [];
    for (let i = 0; i < items.length; i++) {
      const it: TopicItem = items[i];
      const c: Comic = new Comic();
      c.pathWord = it.comicPathWord.length > 0 ? it.comicPathWord : it.pathWord;
      c.name = it.title;
      c.cover = it.cover;
      if (c.pathWord.length > 0) {
        out.push(c);
      }
    }
    return out;
  }

  private pull(): void {
    const f: Feed | undefined = this.feed;
    if (f === undefined) {
      return;
    }
    this.fState = f.state;
    this.fErr = f.err;
    this.fTotal = f.total;
    this.fCount = f.offset;
    this.fMore = f.hasMore;
  }

  private async reload(): Promise<void> {
    const f: Feed | undefined = this.feed;
    if (f === undefined) {
      return;
    }
    await f.refresh();
    this.pull();
    Logger.i(TAG, `${this.param.title} 就绪：${this.fCount}/${this.fTotal} state=${this.fState}`);
  }

  private async loadMore(): Promise<void> {
    const f: Feed | undefined = this.feed;
    if (f === undefined) {
      return;
    }
    await f.more();
    this.pull();
  }

  /** 切换筛选条件：数据源身份不变，只是换一个装载器重新拿 */
  private applyFilter(): void {
    this.buildFeed();
    this.reload();
  }

  private openDetail(c: Comic): void {
    const p: DetailParam = new DetailParam();
    p.pathWord = c.pathWord;
    p.name = c.name;
    p.cover = c.cover;
    p.uuid = c.uuid;
    this.stack.pushPath({ name: Routes.DETAIL, param: p });
  }

  @Builder
  filterBar() {
    if (this.param.kind === ListKind.BROWSE) {
      this.browseBar()
    } else {
      Scroll() {
        Row({ space: Ui.SPACE_SM }) {
          if (this.param.kind === ListKind.RANK) {
            FilterChip({
              label: $r('app.string.rank_date_day'),
              active: this.dateType === 'day',
              onTap: () => {
                this.dateType = 'day';
                this.applyFilter();
              }
            })
            FilterChip({
              label: $r('app.string.rank_date_week'),
              active: this.dateType === 'week',
              onTap: () => {
                this.dateType = 'week';
                this.applyFilter();
              }
            })
            FilterChip({
              label: $r('app.string.rank_date_month'),
              active: this.dateType === 'month',
              onTap: () => {
                this.dateType = 'month';
                this.applyFilter();
              }
            })
            Column().width(1).height(16).backgroundColor($r('app.color.divider_color'))
            FilterChip({
              label: $r('app.string.rank_audience_male'),
              active: this.audienceType === 'male',
              onTap: () => {
                this.audienceType = 'male';
                this.applyFilter();
              }
            })
            FilterChip({
              label: $r('app.string.rank_audience_female'),
              active: this.audienceType === 'female',
              onTap: () => {
                this.audienceType = 'female';
                this.applyFilter();
              }
            })
          } else if (this.param.kind === ListKind.SEARCH) {
            FilterChip({
              label: $r('app.string.search_type_all'),
              active: this.qType === '',
              onTap: () => {
                this.qType = '';
                this.applyFilter();
              }
            })
            FilterChip({
              label: $r('app.string.search_type_name'),
              active: this.qType === 'name',
              onTap: () => {
                this.qType = 'name';
                this.applyFilter();
              }
            })
            FilterChip({
              label: $r('app.string.search_type_author'),
              active: this.qType === 'author',
              onTap: () => {
                this.qType = 'author';
                this.applyFilter();
              }
            })
          }
        }
        .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD })
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .width('100%')
      .height(40)
    }
  }

  /**
   * 分类页的筛选条：题材（横滑）+ 排序（两枚）。
   *
   * 排序只列官方目录给出的两个值 —— 接口对 `ordering` 是"认得的就用、
   * 不认得的当没给"，所以这里绝不发明第三个值，否则用户点了没反应还看不出错。
   */
  @Builder
  browseBar() {
    Column({ space: Ui.SPACE_SM }) {
      Row({ space: Ui.SPACE_SM }) {
        Text($r('app.string.browse_order'))
          .fontSize(Ui.FONT_CAPTION)
          .fontColor($r('app.color.text_tertiary'))
        FilterChip({
          label: $r('app.string.browse_order_updated'),
          active: this.browseOrder === '-datetime_updated',
          onTap: () => {
            this.browseOrder = '-datetime_updated';
            this.applyFilter();
          }
        })
        FilterChip({
          label: $r('app.string.browse_order_popular'),
          active: this.browseOrder === '-popular',
          onTap: () => {
            this.browseOrder = '-popular';
            this.applyFilter();
          }
        })
      }
      .width('100%')
      .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD })

      Scroll() {
        Row({ space: Ui.SPACE_SM }) {
          FilterChip({
            label: $r('app.string.browse_theme_all'),
            active: this.browseTheme === '',
            onTap: () => {
              this.browseTheme = '';
              this.applyFilter();
            }
          })
          // ★ key 里带上"是否选中"：`ForEach` 对 key 未变的条目整条跳过，
          //   连子组件都不更新，光靠 `FilterChip` 的 `@Prop` 是刷不出来的。
          ForEach(this.themes, (t: Theme) => {
            FilterChip({
              label: t.name,
              active: this.browseTheme === t.pathWord,
              onTap: () => {
                this.browseTheme = t.pathWord;
                this.applyFilter();
              }
            })
          }, (t: Theme) => `${t.pathWord}-${this.browseTheme === t.pathWord ? 1 : 0}`)
        }
        .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD })
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .width('100%')
      .height(40)
    }
    .width('100%')
  }

  /**
   * ★ 正文必须放进一个**显式的 `NavDestination`**。
   *
   *   本页原先的 `build()` 直接返回 `Grid()`，靠 ArkUI 自动兜底包一层
   *   `NavDestination`。后果是 `NavDestinationContent` 拿不到确定高度，
   *   `Grid` 的 `.height('100%')` 解成 0 —— 标题栏和返回键正常，**正文一个字都不渲染**，
   *   而数据层日志一切正常（`就绪：21/11903 state=2`），只有控件树里
   *   `NavDestinationContent` 是空的。`SettingsPage`/`LoginPage`/`ComicDetailPage`/`ReaderPage`
   *   都写了显式 `NavDestination()`，所以它们没这个问题。
   */
  build() {
    // ★ 顶栏不再自绘：`HdsNavDestination` 的 `titleBar` 与首页 `HdsNavigation` 走的是
    //   同一份样式构造（`HdsBars.titleBar` → `systemMaterialEffect`），沉浸光感
    //   （滚动渐变模糊 / 状态栏让位 / 材质档位 / 温控）全部由系统出，观感与首页一致。
    //   自绘顶栏只能近似 `backgroundBlurStyle`，拿不到系统材质，已被它替掉。
    HdsNavDestination() {
      Stack({ alignContent: Alignment.TopStart }) {
        this.body()
      }
      .width('100%')
      .height('100%')
    }
    .titleMode(HdsNavDestinationTitleMode.MINI)
    .titleBar(HdsBars.titleBar(this.param.title, this.materialTier, true))
    // 不绑 scrollable，顶栏的滚动渐变模糊不会跟手
    .bindToScrollable([this.bodyScroller])
  }

  @Builder
  body() {
    Grid(this.bodyScroller) {
      GridItem() {
        TopSpacer({ gap: this.topInset + Ui.TITLE_BAR_H })
      }
      .columnStart(0)
      .columnEnd(this.listCols() - 1)

      if (this.param.kind === ListKind.RANK || this.param.kind === ListKind.SEARCH
        || this.param.kind === ListKind.BROWSE) {
        GridItem() {
          this.filterBar()
        }
        .columnStart(0)
        .columnEnd(this.listCols() - 1)
      }

      if (this.fTotal > 0) {
        GridItem() {
          Text(this.fCount < this.fTotal
            ? `${this.fCount} / ${this.fTotal}`
            : $r('app.string.state_no_more'))
            .fontSize(Ui.FONT_CAPTION)
            .fontColor($r('app.color.text_tertiary'))
            .padding({ left: Ui.PAGE_PAD, bottom: Ui.SPACE_SM })
        }
        .columnStart(0)
        .columnEnd(this.listCols() - 1)
      }

      if (this.fState === LoadState.LOADING && this.source.totalCount() === 0) {
        GridItem() {
          LoadingView()
        }
        .columnStart(0)
        .columnEnd(this.listCols() - 1)
      } else if (this.fState === LoadState.ERROR) {
        GridItem() {
          ErrorView({ text: $r('app.string.state_error'), detail: this.fErr, onRetry: () => { this.reload(); } })
        }
        .columnStart(0)
        .columnEnd(this.listCols() - 1)
      } else if (this.fState === LoadState.EMPTY) {
        GridItem() {
          EmptyView()
        }
        .columnStart(0)
        .columnEnd(this.listCols() - 1)
      }

      LazyForEach(this.source, (c: Comic) => {
        GridItem() {
          CoverCard({ comic: c, onTap: (x: Comic) => { this.openDetail(x); } })
        }
      }, (c: Comic) => c.pathWord)

      GridItem() {
        ListFooter({ state: this.fState, count: this.fCount, hasMore: this.fMore })
      }
      .columnStart(0)
      .columnEnd(this.listCols() - 1)

      GridItem() {
        BottomSpacer({ gap: this.bottomInset + Ui.TAB_BAR_H + Ui.TAB_BOTTOM_GAP + Ui.CONTENT_END_EXTRA })
      }
      .columnStart(0)
      .columnEnd(this.listCols() - 1)
    }
    .columnsTemplate(DeviceForm.colTemplate(this.listCols()))
    .columnsGap(Ui.SPACE_MD)
    .rowsGap(Ui.SPACE_LG)
    .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD })
    .width('100%')
    .height('100%')
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring)
    .cachedCount(6)
    .onScrollIndex((first: number, last: number) => {
      // 提前 4 行就开始取下一页，滚到底不用等
      if (last >= this.source.totalCount() - 4) {
        this.loadMore();
      }
    })
  }
}
