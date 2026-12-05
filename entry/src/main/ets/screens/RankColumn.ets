import { Api } from '../api/CopyApi';
import { Comic } from '../model/Models';
import { Feed } from '../logic/Feed';
import { ComicSource, LoadState } from '../state/Sources';
import { Ui } from '../common/Ui';
import { Logger } from '../common/Logger';
import { DetailParam, ListParam, ListKind, Routes } from '../navigation/Routes';
import { RankRow } from '../components/ComicViews';
import { edgeFadeBands } from '../components/EdgeFade';
import { LoadingView, EmptyView, ErrorView, ListFooter, BottomSpacer } from '../components/StateViews';
import { ContentFilter } from '../logic/ContentFilter';

const TAG: string = 'RankCol';

/**
 * 排行榜的单栏（平板横屏的三栏布局：日榜 / 周榜 / 月榜）。
 *
 * 每栏是一张圆角卡片：栏头（标题 + 更多）+ 自己的列表 + 自己的滚动与触底加载；
 * 三栏数据互不干扰，只有"受众"（少年/少女）由父组件统一下发（@Prop + @Watch）。
 * 平板横屏的其它页面（首页/搜索/书架）共用同一套"卡片分栏"风格，保持一致。
 *
 * ★ 每个栏都要有**自己的 `Scroller`**（父组件 new 好传进来）：三栏同时可滚，
 *   共用同一个 Scroller 会互相打架。
 */
@Component
export struct RankColumn {
  stack: NavPathStack = new NavPathStack();
  /** 时间维度：day / week / month —— 建栏后不变 */
  dateType: string = 'day';
  /** 受众：male / female —— 切了要换数据（@Prop + @Watch） */
  @Prop @Watch('onAudienceChanged') audienceType: string = 'male';
  title: ResourceStr = '';
  scroller: Scroller = new Scroller();

  @State private source: ComicSource = new ComicSource();
  @State private state: LoadState = LoadState.IDLE;
  @State private err: string = '';
  @State private count: number = 0;
  @State private more: boolean = true;
  /** 内容过滤版本号：详情页学到新条目后把已加载的排行条目再清一遍 */
  @StorageProp(ContentFilter.KEY_VERSION) @Watch('onFilterChanged') filterVersion: number = 0;

  private feed: Feed | undefined = undefined;
  private started: boolean = false;

  aboutToAppear(): void {
    this.started = true;
    this.buildFeed();
    this.reload();
  }

  /** 受众切换：重建 Feed 并重拉（@Prop 初值也会回调，用 started 挡掉那次） */
  private onAudienceChanged(): void {
    if (!this.started) {
      return;
    }
    this.buildFeed();
    this.reload();
  }

  /** 过滤规则/屏蔽记录变了：清掉已加载的成人条目（名次会跟着重排，这是对的） */
  private onFilterChanged(): void {
    if (this.source.purgeHidden()) {
      this.pull();
    }
  }

  private buildFeed(): void {
    const dt: string = this.dateType;
    const at: string = this.audienceType;
    this.feed = new Feed(
      (o: number) => Api.ranks(dt, at, o),
      `rank-${dt}-${at}`,
      () => Api.rankTotal(dt, at),
      this.source);
  }

  private pull(): void {
    const f: Feed | undefined = this.feed;
    if (f === undefined) {
      return;
    }
    this.state = f.state;
    this.err = f.err;
    this.count = f.offset;
    this.more = f.hasMore;
  }

  private async reload(): Promise<void> {
    const f: Feed | undefined = this.feed;
    if (f === undefined) {
      return;
    }
    await f.refresh();
    this.pull();
    Logger.i(TAG, `排行栏就绪 ${this.dateType}/${this.audienceType}：${this.count} 条`);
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

  private openAll(): void {
    const p: ListParam = new ListParam();
    p.kind = ListKind.RANK;
    p.title = '排行榜';
    p.dateType = this.dateType;
    p.audienceType = this.audienceType;
    this.stack.pushPath({ name: Routes.LIST, param: p });
  }

  build() {
    Column() {
      // 栏头：标题 + 已加载数 + 「更多」入口
      Row({ space: Ui.SPACE_SM }) {
        Text(this.title)
          .fontSize(Ui.FONT_TITLE)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
        Text(this.count > 0 ? `${this.count}` : '')
          .fontSize(Ui.FONT_CAPTION)
          .fontColor($r('app.color.text_tertiary'))
        Column().layoutWeight(1)
        Row({ space: 2 }) {
          Text($r('app.string.action_more'))
            .fontSize(Ui.FONT_CAPTION)
            .fontColor($r('app.color.text_secondary'))
          SymbolGlyph($r('sys.symbol.chevron_right'))
            .fontSize(12)
            .fontColor([$r('app.color.text_tertiary')])
        }
        .onClick(() => {
          this.openAll();
        })
      }
      .width('100%')
      .padding({ left: Ui.SPACE_MD, right: Ui.SPACE_MD, top: Ui.SPACE_MD, bottom: Ui.SPACE_SM })

      Divider().color($r('app.color.divider_color')).margin({ left: Ui.SPACE_MD, right: Ui.SPACE_MD })

      // 滚动区 + 上下渐变模糊过渡带：栏头下沿与卡片底边不再硬切
      Stack({ alignContent: Alignment.TopStart }) {
        List({ scroller: this.scroller, space: 0 }) {
          if (this.state === LoadState.LOADING && this.count === 0) {
            ListItem() {
              LoadingView()
            }
          } else if (this.state === LoadState.ERROR) {
            ListItem() {
              ErrorView({ text: $r('app.string.state_error'), detail: this.err, onRetry: () => { this.reload(); } })
            }
          } else if (this.state === LoadState.EMPTY) {
            ListItem() {
              EmptyView({ text: $r('app.string.rank_empty') })
            }
          }

          LazyForEach(this.source, (c: Comic, i: number) => {
            ListItem() {
              RankRow({ comic: c, rank: i + 1, coverSize: 64, onTap: (x: Comic) => { this.openDetail(x); } })
            }
            .padding({ left: Ui.SPACE_MD, right: Ui.SPACE_MD })
          }, (c: Comic) => c.pathWord)

          ListItem() {
            ListFooter({ state: this.state, count: this.count, hasMore: this.more })
          }

          ListItem() {
            BottomSpacer({ gap: Ui.CONTENT_END_EXTRA })
          }
        }
        .width('100%')
        .height('100%')
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring)
        .cachedCount(6)
        .onScrollIndex((start: number, end: number) => {
          if (end >= this.source.totalCount() - 4) {
            this.loadMore();
          }
        })

        edgeFadeBands(40, 32, $r('app.color.surface_card'), $r('app.color.fade_card_clear'))
      }
      .width('100%')
      .layoutWeight(1)
    }
    .layoutWeight(1)
    .height('100%')
    .borderRadius(Ui.RADIUS_LG)
    .backgroundColor($r('app.color.surface_card'))
    .clip(true)
  }
}
