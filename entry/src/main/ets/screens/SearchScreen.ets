import { Api } from '../api/CopyApi';
import { Mhg } from '../api/MhgApi';
import { Comic, Theme } from '../model/Models';
import { Feed } from '../logic/Feed';
import { ComicSource, LoadState } from '../state/Sources';
import { Ui } from '../common/Ui';
import { Logger } from '../common/Logger';
import { ImmersiveWindow } from '../common/ImmersiveWindow';
import { DeviceForm } from '../common/DeviceForm';
import { AppSettings, SearchHistory } from '../state/Store';
import { DetailParam, ListParam, ListKind, Routes } from '../navigation/Routes';
import { CoverCard } from '../components/ComicViews';
import { AccentChip } from '../components/FilterChip';
import { edgeFadeBands } from '../components/EdgeFade';
import { LoadingView, EmptyView, ErrorView, ListFooter, TopSpacer, BottomSpacer, SectionHeader } from '../components/StateViews';
import { ContentFilter } from '../logic/ContentFilter';

const TAG: string = 'Search';

/**
 * 搜索页。
 *
 * ## 三种形态
 *
 * - **手机 / 平板竖屏（浏览态）**：固定搜索框 + 历史 / 热门题材 / 分类浏览 ——
 *   搜索框做成固定的（而不是滚动内容的第一项）：关键词输入是这一页的主任务，
 *   用户滚到结果第 200 条时想改词却要先滚回顶部，是很实际的挫败。
 * - **平板横屏（浏览态）**：左栏（搜索框 + 搜索历史）/ 右栏（热门题材 + 分类浏览）
 *   两栏并排 —— 参考设计图的相对位置；"分类浏览"给一排代表作品封面（可点进详情）。
 * - **结果态**（任何形态）：顶部搜索框 + 结果网格；列数按窗口宽度自适应
 *   （手机 3 列不变，平板竖屏 5 列、横屏 8 列），免得上百 vp 的大卡糊满屏。
 */
@Component
export struct SearchScreen {
  stack: NavPathStack = new NavPathStack();

  @StorageProp(ImmersiveWindow.KEY_TOP) topInset: number = 0;
  @StorageProp(ImmersiveWindow.KEY_BOTTOM) bottomInset: number = 0;
  @StorageProp(ImmersiveWindow.KEY_W) @Watch('onWinChanged') winW: number = 0;
  @StorageProp(ImmersiveWindow.KEY_H) winH: number = 0;
  @StorageProp(AppSettings.KEY_DISPLAY_MODE) displayMode: number = 0;
  /** 搜索历史的条数（数组本身不可观测，用长度当版本号） */
  @StorageProp(SearchHistory.APP_KEY) historyVersion: number = 0;
  /** 内容过滤版本号：详情页学到新条目后把已加载的搜索结果再清一遍 */
  @StorageProp(ContentFilter.KEY_VERSION) @Watch('onFilterChanged') filterVersion: number = 0;

  @State private keyword: string = '';
  @State private qType: string = '';
  /** 图源：0 = 拷贝漫画（默认），1 = 其他图源 */
  @State private src: number = 0;
  /** 已提交搜索的关键词；空串 = 还在浏览态（显示历史与热门标签） */
  @State private submitted: string = '';
  @State private themes: Array<Theme> = [];
  /**
   * 搜索结果数据源 —— **宽松档**（`new ComicSource(true)`）：
   * 跳过"标题词表"这道子串匹配的猜测式过滤，保留全部硬信号。
   * 见 `ContentFilter.hideComic` / `submit()` 的说明。
   */
  @State private source: ComicSource = new ComicSource(true);
  @State private fState: LoadState = LoadState.IDLE;
  @State private fErr: string = '';
  @State private fCount: number = 0;
  @State private fTotal: number = 0;
  @State private fMore: boolean = true;
  @State private loadingThemes: boolean = false;
  /** 平板横屏「分类浏览」的代表作品（第一页，进横屏时拉一次） */
  @State private browseList: Array<Comic> = [];
  @State private browseLoading: boolean = false;

  private feed: Feed | undefined = undefined;
  private browseRequested: boolean = false;

  aboutToAppear(): void {
    Logger.i(TAG, '进入搜索页');
    this.loadThemes();
    if (this.padLandscape()) {
      this.loadBrowseBrief();
    }
  }

  /** 平板横屏（两栏浏览态）是否生效 */
  private padLandscape(): boolean {
    return DeviceForm.isPad(this.winW, this.displayMode) && DeviceForm.isLandscape(this.winW, this.winH);
  }

  /** 旋转进入横屏时补拉一次代表性封面 */
  private onWinChanged(): void {
    if (this.padLandscape()) {
      this.loadBrowseBrief();
    }
  }

  private async loadThemes(): Promise<void> {
    this.loadingThemes = true;
    const list: Array<Theme> = await Api.themes();
    this.themes = list;
    this.loadingThemes = false;
    Logger.i(TAG, `热门标签 ${list.length} 个`);
  }

  /** 平板横屏右下的「分类浏览」：拉一页按更新排序的漫画当代表作品封面（只拉一次） */
  private async loadBrowseBrief(): Promise<void> {
    if (this.browseRequested || this.browseLoading) {
      return;
    }
    this.browseRequested = true;
    this.browseLoading = true;
    const list: Array<Comic> = await Api.comics(0, 'datetime_updated', '', '');
    this.browseList = list.slice(0, 18);
    this.browseLoading = false;
    Logger.i(TAG, `分类浏览代表作 ${this.browseList.length} 条`);
  }

  private buildFeed(): void {
    const q: string = this.submitted;
    const qt: string = this.qType;
    if (this.src === 1) {
      // 其他图源：只有一页结果，`offset > 0` 返回空表 → Feed 自动判定"没有更多"
      this.feed = new Feed(
        (o: number) => Mhg.search(q, o),
        `mhg-${q}`,
        () => Mhg.searchTotal(q),
        this.source);
      return;
    }
    this.feed = new Feed(
      (o: number) => Api.search(q, qt, o),
      `search-${q}-${qt}`,
      () => Api.searchTotal(q, qt),
      this.source);
  }

  /** 切换图源：清空当前结果再重搜（两个源的结果不能混着累加 offset） */
  private setSource(i: number): void {
    if (this.src === i) {
      return;
    }
    this.src = i;
    this.source.clear();
    this.fTotal = 0;
    this.fCount = 0;
    this.buildFeed();
    this.reload();
  }

  /** 过滤规则/屏蔽记录变了：清掉已加载的成人条目（搜索结果里混有站点的免费成人同人） */
  private onFilterChanged(): void {
    if (this.source.purgeHidden()) {
      this.pull();
    }
  }

  private pull(): void {
    const f: Feed | undefined = this.feed;
    if (f === undefined) {
      return;
    }
    this.fState = f.state;
    this.fErr = f.err;
    this.fCount = f.offset;
    this.fTotal = f.total;
    this.fMore = f.hasMore;
  }

  private submit(kw: string): void {
    const k: string = kw.trim();
    if (k.length === 0) {
      return;
    }
    this.keyword = k;
    this.submitted = k;
    SearchHistory.add(k);
    Logger.i(TAG, `搜索：${k}（类型 ${this.qType.length > 0 ? this.qType : '全部'}）`);
    // ★ 不再拦截"搜索词命中词表"的查询：标题词表是**子串匹配**，误伤率高到会砸正常作品 ——
    //   实例：「楠木同学高中出道失败了」是一般向，却因"高**中出**道"含"中出"整条被斩、
    //   搜索完全搜不到。结果条目在数据源层走宽松档（`ContentFilter.hideComic(..., false)`：
    //   保留已屏蔽记录 / 核验结论 / 角色标签 / 题材标签四个硬信号），真正的成人作品照样拦得住；
    //   详情页还有站点 `restrict` 硬判据兜底。
    this.buildFeed();
    this.reload();
  }

  private async reload(): Promise<void> {
    const f: Feed | undefined = this.feed;
    if (f === undefined) {
      return;
    }
    await f.refresh();
    this.pull();
  }

  private async loadMore(): Promise<void> {
    const f: Feed | undefined = this.feed;
    if (f === undefined) {
      return;
    }
    await f.more();
    this.pull();
  }

  private openDetail(c: Comic): void {
    const p: DetailParam = new DetailParam();
    p.pathWord = c.pathWord;
    p.name = c.name;
    p.cover = c.cover;
    p.uuid = c.uuid;
    this.stack.pushPath({ name: Routes.DETAIL, param: p });
  }

  private openTheme(t: Theme): void {
    const p: ListParam = new ListParam();
    p.kind = ListKind.THEME;
    p.title = t.name;
    p.theme = t.pathWord;
    this.stack.pushPath({ name: Routes.LIST, param: p });
  }

  private browse(): void {
    const p: ListParam = new ListParam();
    p.kind = ListKind.BROWSE;
    p.title = '分类';
    this.stack.pushPath({ name: Routes.LIST, param: p });
  }

  /** 结果网格的列数（手机 3 列不变；平板竖屏 5 / 横屏 8） */
  private resultCols(): number {
    return DeviceForm.gridCols(this.winW - 2 * Ui.PAGE_PAD, Ui.SPACE_MD, 160, 3, 8);
  }

  /** 平板横屏两栏：右栏可用宽（屏宽 - 页边距 - 左栏 - 中缝） */
  private padRightW(): number {
    return this.winW - 2 * Ui.PAGE_PAD - DeviceForm.sideWidth(this.winW) - Ui.SPACE_LG;
  }

  /** 平板横屏「分类浏览」封面网格的列数 */
  private padBrowseCols(): number {
    const avail: number = this.padRightW() - 2 * Ui.SPACE_LG;
    return DeviceForm.gridCols(avail, Ui.SPACE_MD, 150, 4, 8);
  }

  // ---------------------------------------------------------------- 搜索框

  /** 搜索输入框（形态共用）；`topGap`/`sidePad` 由调用形态决定 */
  @Builder
  searchBox(topGap: number, sidePad: number) {
    Row({ space: Ui.SPACE_SM }) {
      Row({ space: Ui.SPACE_XS }) {
        SymbolGlyph($r('sys.symbol.magnifyingglass'))
          .fontSize(16)
          .fontColor([$r('app.color.text_tertiary')])
        TextInput({ text: this.keyword, placeholder: $r('app.string.search_hint') })
          .placeholderColor($r('app.color.text_tertiary'))
          .placeholderFont({ size: Ui.FONT_BODY })
          .fontSize(Ui.FONT_BODY)
          .fontColor($r('app.color.text_primary'))
          .backgroundColor(Color.Transparent)
          .padding(0)
          .layoutWeight(1)
          .enterKeyType(EnterKeyType.Search)
          .onChange((v: string) => {
            this.keyword = v;
          })
          .onSubmit(() => {
            this.submit(this.keyword);
          })
        if (this.keyword.length > 0) {
          SymbolGlyph($r('sys.symbol.xmark_circle_fill'))
            .fontSize(16)
            .fontColor([$r('app.color.text_tertiary')])
            .onClick(() => {
              this.keyword = '';
              this.submitted = '';
            })
        }
      }
      .layoutWeight(1)
      .height(38)
      .padding({ left: Ui.SPACE_MD, right: Ui.SPACE_MD })
      .borderRadius(19)
      .backgroundColor($r('app.color.tag_bg'))

      Text($r('app.string.action_search'))
        .fontSize(Ui.FONT_BODY)
        .fontColor($r('app.color.brand_primary'))
        .onClick(() => {
          this.submit(this.keyword);
        })
    }
    .width('100%')
    .padding({ left: sidePad, right: sidePad, top: topGap, bottom: Ui.SPACE_SM })
  }

  // ---------------------------------------------------------------- 浏览态（手机 / 平板竖屏）

  @Builder
  browseContent() {
    List({ space: 0 }) {
      ListItem() {
        Column() {
          SectionHeader({
            title: $r('app.string.search_history'),
            onMore: SearchHistory.list().length > 0
              ? () => { SearchHistory.clear(); }
              : undefined
          })
          if (SearchHistory.list().length === 0) {
            Text($r('app.string.search_empty_query'))
              .fontSize(Ui.FONT_CAPTION)
              .fontColor($r('app.color.text_tertiary'))
          } else {
            Flex({ wrap: FlexWrap.Wrap }) {
              ForEach(SearchHistory.list(), (h: string) => {
                AccentChip({
                  label: h,
                  active: false,
                  onTap: () => {
                    this.submit(h);
                  }
                })
              }, (h: string) => h)
            }
            .width('100%')
          }

          SectionHeader({ title: $r('app.string.search_hot_tags') })
          if (this.loadingThemes && this.themes.length === 0) {
            LoadingView()
          } else if (this.themes.length === 0) {
            EmptyView()
          } else {
            Flex({ wrap: FlexWrap.Wrap }) {
              ForEach(this.themes, (t: Theme) => {
                AccentChip({
                  label: t.count > 0 ? `${t.name} ${t.count}` : t.name,
                  active: false,
                  onTap: () => {
                    this.openTheme(t);
                  }
                })
              }, (t: Theme) => t.pathWord)
            }
            .width('100%')
          }

          SectionHeader({
            title: $r('app.string.search_browse_title'),
            onMore: () => { this.browse(); }
          })
        }
        .width('100%')
        .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD })
      }

      ListItem() {
        BottomSpacer({ gap: this.bottomInset + Ui.TAB_BAR_H + Ui.TAB_BOTTOM_GAP + Ui.CONTENT_END_EXTRA })
      }
    }
    .width('100%')
    .layoutWeight(1)
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring)
  }

  /** 平板横屏左栏：搜索历史卡片（撑满剩余高度，内部可滚） */
  @Builder
  padHistoryCard() {
    Column() {
      SectionHeader({
        title: $r('app.string.search_history'),
        onMore: SearchHistory.list().length > 0
          ? () => { SearchHistory.clear(); }
          : undefined
      })
      if (SearchHistory.list().length === 0) {
        Text($r('app.string.search_empty_query'))
          .fontSize(Ui.FONT_CAPTION)
          .fontColor($r('app.color.text_tertiary'))
          .width('100%')
      } else {
        Stack({ alignContent: Alignment.TopStart }) {
          Scroll() {
            Flex({ wrap: FlexWrap.Wrap }) {
              ForEach(SearchHistory.list(), (h: string) => {
                AccentChip({
                  label: h,
                  active: false,
                  onTap: () => {
                    this.submit(h);
                  }
                })
              }, (h: string) => h)
            }
            .width('100%')
          }
          .width('100%')
          .height('100%')
          .scrollBar(BarState.Off)
          .edgeEffect(EdgeEffect.Spring)

          edgeFadeBands(36, 28, $r('app.color.surface_card'), $r('app.color.fade_card_clear'))
        }
        .width('100%')
        .layoutWeight(1)
      }
    }
    .width('100%')
    .layoutWeight(1)
    .padding(Ui.SPACE_LG)
    .borderRadius(Ui.RADIUS_LG)
    .backgroundColor($r('app.color.surface_card'))
    .clip(true)
    .alignItems(HorizontalAlign.Start)
  }

  /** 平板横屏右上：热门题材卡片 */
  @Builder
  padThemesCard() {
    Column() {
      SectionHeader({ title: $r('app.string.search_hot_tags') })
      if (this.loadingThemes && this.themes.length === 0) {
        LoadingView()
      } else if (this.themes.length === 0) {
        EmptyView()
      } else {
        Stack({ alignContent: Alignment.TopStart }) {
          Scroll() {
            Flex({ wrap: FlexWrap.Wrap }) {
              ForEach(this.themes, (t: Theme) => {
                AccentChip({
                  label: t.count > 0 ? `${t.name} ${t.count}` : t.name,
                  active: false,
                  onTap: () => {
                    this.openTheme(t);
                  }
                })
              }, (t: Theme) => t.pathWord)
            }
            .width('100%')
          }
          .width('100%')
          .height('100%')
          .scrollBar(BarState.Off)
          .edgeEffect(EdgeEffect.Spring)

          edgeFadeBands(36, 28, $r('app.color.surface_card'), $r('app.color.fade_card_clear'))
        }
        .width('100%')
        .layoutWeight(1)
      }
    }
    .width('100%')
    .height('42%')
    .padding(Ui.SPACE_LG)
    .borderRadius(Ui.RADIUS_LG)
    .backgroundColor($r('app.color.surface_card'))
    .clip(true)
    .alignItems(HorizontalAlign.Start)
  }

  /** 平板横屏右下：分类浏览卡片（代表作品封面，点击进详情；"更多"进分类页） */
  @Builder
  padBrowseCard() {
    Column() {
      SectionHeader({
        title: $r('app.string.search_browse_title'),
        onMore: () => { this.browse(); }
      })
      if (this.browseList.length === 0) {
        Row({ space: Ui.SPACE_MD }) {
          if (this.browseLoading) {
            LoadingProgress()
              .width(24)
              .height(24)
              .color($r('app.color.brand_primary'))
          }
          Text($r('app.string.state_loading'))
            .fontSize(Ui.FONT_CAPTION)
            .fontColor($r('app.color.text_tertiary'))
        }
        .width('100%')
        .padding({ top: Ui.SPACE_MD })
      } else {
        Stack({ alignContent: Alignment.TopStart }) {
          Grid() {
            ForEach(this.browseList, (c: Comic) => {
              GridItem() {
                CoverCard({ comic: c, onTap: (x: Comic) => { this.openDetail(x); } })
              }
            }, (c: Comic) => c.pathWord)
          }
          .columnsTemplate(DeviceForm.colTemplate(this.padBrowseCols()))
          .columnsGap(Ui.SPACE_MD)
          .rowsGap(Ui.SPACE_LG)
          .width('100%')
          .height('100%')
          .scrollBar(BarState.Off)
          .edgeEffect(EdgeEffect.Spring)

          edgeFadeBands(36, 28, $r('app.color.surface_card'), $r('app.color.fade_card_clear'))
        }
        .width('100%')
        .layoutWeight(1)
      }
    }
    .width('100%')
    .layoutWeight(1)
    .padding(Ui.SPACE_LG)
    .borderRadius(Ui.RADIUS_LG)
    .backgroundColor($r('app.color.surface_card'))
    .clip(true)
    .alignItems(HorizontalAlign.Start)
  }

  /** 平板横屏：左（搜索框 + 历史）/ 右（题材 + 分类浏览）两栏 */
  @Builder
  padBuild() {
    Row({ space: Ui.SPACE_LG }) {
      Column({ space: Ui.SPACE_LG }) {
        this.searchBox(0, 0)
        this.padHistoryCard()
      }
      .width(DeviceForm.sideWidth(this.winW))
      .height('100%')

      Column({ space: Ui.SPACE_LG }) {
        this.padThemesCard()
        this.padBrowseCard()
      }
      .layoutWeight(1)
      .height('100%')
    }
    .width('100%')
    .height('100%')
    .padding({
      left: Ui.PAGE_PAD,
      right: Ui.PAGE_PAD,
      top: this.topInset + Ui.TITLE_BAR_H,
      bottom: this.bottomInset + Ui.TAB_BAR_H + Ui.TAB_BOTTOM_GAP
    })
  }

  // ---------------------------------------------------------------- 结果态

  @Builder
  resultGrid() {
    Grid() {
      GridItem() {
        TopSpacer({ gap: Ui.CONTENT_END_EXTRA })
      }
      .columnStart(0)
      .columnEnd(this.resultCols() - 1)

      GridItem() {
        Column({ space: Ui.SPACE_XS }) {
          // 图源切换：两个源的分页/字段完全不同，必须分开搜（不能混着累加 offset）
          Row({ space: Ui.SPACE_SM }) {
            AccentChip({
              label: $r('app.string.search_src_copy'),
              active: this.src === 0,
              onTap: () => {
                this.setSource(0);
              }
            })
            AccentChip({
              label: $r('app.string.search_src_mhg'),
              active: this.src === 1,
              onTap: () => {
                this.setSource(1);
              }
            })
            Column().layoutWeight(1)
          }
          .width('100%')

          Row({ space: Ui.SPACE_SM }) {
            if (this.src === 0) {
              AccentChip({
                label: $r('app.string.search_type_all'),
                active: this.qType === '',
                onTap: () => {
                  this.qType = '';
                  this.buildFeed();
                  this.reload();
                }
              })
              AccentChip({
                label: $r('app.string.search_type_name'),
                active: this.qType === 'name',
                onTap: () => {
                  this.qType = 'name';
                  this.buildFeed();
                  this.reload();
                }
              })
              AccentChip({
                label: $r('app.string.search_type_author'),
                active: this.qType === 'author',
                onTap: () => {
                  this.qType = 'author';
                  this.buildFeed();
                  this.reload();
                }
              })
            } else {
              Text($r('app.string.search_src_mhg_note'))
                .fontSize(Ui.FONT_CAPTION)
                .fontColor($r('app.color.text_tertiary'))
            }
            Column().layoutWeight(1)
            if (this.fTotal > 0) {
              Text(`${this.fCount}/${this.fTotal}`)
                .fontSize(Ui.FONT_CAPTION)
                .fontColor($r('app.color.text_tertiary'))
            }
          }
          .width('100%')
        }
        .width('100%')
        .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD, bottom: Ui.SPACE_SM })
      }
      .columnStart(0)
      .columnEnd(this.resultCols() - 1)

      if (this.fState === LoadState.LOADING && this.source.totalCount() === 0) {
        GridItem() {
          LoadingView()
        }
        .columnStart(0)
        .columnEnd(this.resultCols() - 1)
      } else if (this.fState === LoadState.ERROR) {
        GridItem() {
          ErrorView({ text: $r('app.string.state_error'), detail: this.fErr, onRetry: () => { this.reload(); } })
        }
        .columnStart(0)
        .columnEnd(this.resultCols() - 1)
      } else if (this.fState === LoadState.EMPTY) {
        GridItem() {
          EmptyView()
        }
        .columnStart(0)
        .columnEnd(this.resultCols() - 1)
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
      .columnEnd(this.resultCols() - 1)

      GridItem() {
        BottomSpacer({ gap: this.bottomInset + Ui.TAB_BAR_H + Ui.TAB_BOTTOM_GAP + Ui.CONTENT_END_EXTRA })
      }
      .columnStart(0)
      .columnEnd(this.resultCols() - 1)
    }
    .columnsTemplate(DeviceForm.colTemplate(this.resultCols()))
    .columnsGap(Ui.SPACE_MD)
    .rowsGap(Ui.SPACE_LG)
    .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD })
    .width('100%')
    .layoutWeight(1)
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring)
    .cachedCount(6)
    .onScrollIndex((first: number, last: number) => {
      if (last >= this.source.totalCount() - 4) {
        this.loadMore();
      }
    })
  }

  /** 手机 / 平板竖屏：固定搜索框 +（结果网格 或 浏览内容） */
  @Builder
  phoneBuild() {
    Column() {
      this.searchBox(this.topInset + Ui.TITLE_BAR_H, Ui.PAGE_PAD)

      if (this.submitted.length > 0) {
        if (this.padLandscape()) {
          // 平板横屏的结果网格：搜索框下沿 / 页签条上方叠渐变模糊过渡带
          Stack({ alignContent: Alignment.TopStart }) {
            Column() {
              this.resultGrid()
            }
            .width('100%')
            .height('100%')

            edgeFadeBands(44, 40, $r('app.color.page_background'), $r('app.color.fade_page_clear'))
          }
          .width('100%')
          .layoutWeight(1)
        } else {
          this.resultGrid()
        }
      } else {
        this.browseContent()
      }
    }
    .width('100%')
    .height('100%')
  }

  build() {
    if (this.padLandscape() && this.submitted.length === 0) {
      this.padBuild()
    } else {
      this.phoneBuild()
    }
  }
}
