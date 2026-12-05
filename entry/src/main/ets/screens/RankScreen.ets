import { Api } from '../api/CopyApi';
import { Comic } from '../model/Models';
import { Feed } from '../logic/Feed';
import { ComicSource, LoadState } from '../state/Sources';
import { Ui } from '../common/Ui';
import { Logger } from '../common/Logger';
import { ImmersiveWindow } from '../common/ImmersiveWindow';
import { DeviceForm } from '../common/DeviceForm';
import { AppSettings } from '../state/Store';
import { DetailParam, ListParam, ListKind, Routes } from '../navigation/Routes';
import { RankRow } from '../components/ComicViews';
import { FilterChip } from '../components/FilterChip';
import { LoadingView, EmptyView, ErrorView, ListFooter, TopSpacer, BottomSpacer } from '../components/StateViews';
import { ContentFilter } from '../logic/ContentFilter';
import { RankColumn } from './RankColumn';

const TAG: string = 'Rank';

/**
 * 排行榜。
 *
 * ## 两种布局
 *
 * - **手机 / 平板竖屏**：单栏行式列表（`RankRow`）——排行的信息主体是名次与升跌，
 *   那是纵向可比较的东西，塞进网格就得把升降箭头挤成一个小角标，读不出来。
 *   平板竖屏下"同排版"但内容按屏宽放大（封面 56→~74、字号随动），
 *   免得 800vp 宽的屏上内容又小又空。
 * - **平板横屏**：日 / 周 / 月三栏并排（`RankColumn`，各栏独立滚动与加载），
 *   受众（少年/少女）切换统一下发给三栏。
 *
 * 切换由 `windowSizeChange`（`ImmersiveWindow.KEY_W/H`）实时驱动 ——
 * 设备一转，这里立刻重排。
 */
@Component
export struct RankScreen {
  stack: NavPathStack = new NavPathStack();
  scroller: Scroller = new Scroller();
  /** 平板横屏三栏各自的滚动容器（三栏要能同时各滚各的，不能共用） */
  private padScrollers: Array<Scroller> = [new Scroller(), new Scroller(), new Scroller()];

  @StorageProp(ImmersiveWindow.KEY_TOP) topInset: number = 0;
  @StorageProp(ImmersiveWindow.KEY_BOTTOM) bottomInset: number = 0;
  @StorageProp(ImmersiveWindow.KEY_W) winW: number = 0;
  @StorageProp(ImmersiveWindow.KEY_H) winH: number = 0;
  @StorageProp(AppSettings.KEY_DISPLAY_MODE) displayMode: number = 0;
  /** 内容过滤版本号：详情页学到新条目后把已加载的排行条目再清一遍 */
  @StorageProp(ContentFilter.KEY_VERSION) @Watch('onFilterChanged') filterVersion: number = 0;

  @State private source: ComicSource = new ComicSource();
  @State private fState: LoadState = LoadState.IDLE;
  @State private fErr: string = '';
  @State private fCount: number = 0;
  @State private fTotal: number = 0;
  @State private fMore: boolean = true;
  @State private dateType: string = 'week';
  @State private audienceType: string = 'male';

  private feed: Feed | undefined = undefined;

  aboutToAppear(): void {
    Logger.i(TAG, '进入排行页');
    this.buildFeed();
    this.reload();
  }

  /** 平板横屏（多栏）是否生效 */
  private padLandscape(): boolean {
    return DeviceForm.isPad(this.winW, this.displayMode) && DeviceForm.isLandscape(this.winW, this.winH);
  }

  /** 竖屏平板的内容放大系数（手机恒 1） */
  private contentScale(): number {
    return DeviceForm.contentScale(this.winW, this.displayMode);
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

  /** 过滤规则/屏蔽记录变了：清掉已加载的成人条目（名次会跟着重排，这是对的） */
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

  private async reload(): Promise<void> {
    const f: Feed | undefined = this.feed;
    if (f === undefined) {
      return;
    }
    await f.refresh();
    this.pull();
    Logger.i(TAG, `排行就绪 ${this.dateType}/${this.audienceType}：${this.fCount} 条`);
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

  // ---------------------------------------------------------------- 平板横屏

  @Builder
  padBuild() {
    Column() {
      // 受众切换（三栏共用；示意图里没有这个控件，但功能不能丢，放在三栏上方一行）
      Row({ space: Ui.SPACE_SM }) {
        FilterChip({
          label: $r('app.string.rank_audience_male'),
          active: this.audienceType === 'male',
          onTap: () => {
            this.audienceType = 'male';
          }
        })
        FilterChip({
          label: $r('app.string.rank_audience_female'),
          active: this.audienceType === 'female',
          onTap: () => {
            this.audienceType = 'female';
          }
        })
        Column().layoutWeight(1)
      }
      .width('100%')
      .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD, bottom: Ui.SPACE_MD })

      Row({ space: Ui.SPACE_MD }) {
        RankColumn({
          stack: this.stack,
          dateType: 'day',
          audienceType: this.audienceType,
          title: $r('app.string.rank_date_day'),
          scroller: this.padScrollers[0]
        })
        RankColumn({
          stack: this.stack,
          dateType: 'week',
          audienceType: this.audienceType,
          title: $r('app.string.rank_date_week'),
          scroller: this.padScrollers[1]
        })
        RankColumn({
          stack: this.stack,
          dateType: 'month',
          audienceType: this.audienceType,
          title: $r('app.string.rank_date_month'),
          scroller: this.padScrollers[2]
        })
      }
      .width('100%')
      .layoutWeight(1)
      .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD })
      .alignItems(VerticalAlign.Top)
    }
    .width('100%')
    .height('100%')
    .padding({
      top: this.topInset + Ui.TITLE_BAR_H,
      bottom: this.bottomInset + Ui.TAB_BAR_H + Ui.TAB_BOTTOM_GAP
    })
  }

  // ---------------------------------------------------------------- 手机 / 平板竖屏

  @Builder
  phoneBuild() {
    List({ scroller: this.scroller, space: 0 }) {
      ListItem() {
        TopSpacer({ gap: this.topInset + Ui.TITLE_BAR_H })
      }

      ListItem() {
        Row({ space: Ui.SPACE_SM }) {
          FilterChip({
            label: $r('app.string.rank_date_day'),
            active: this.dateType === 'day',
            onTap: () => {
              this.dateType = 'day';
              this.buildFeed();
              this.reload();
            }
          })
          FilterChip({
            label: $r('app.string.rank_date_week'),
            active: this.dateType === 'week',
            onTap: () => {
              this.dateType = 'week';
              this.buildFeed();
              this.reload();
            }
          })
          FilterChip({
            label: $r('app.string.rank_date_month'),
            active: this.dateType === 'month',
            onTap: () => {
              this.dateType = 'month';
              this.buildFeed();
              this.reload();
            }
          })
        }
        .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD, bottom: Ui.SPACE_SM })
      }

      ListItem() {
        Row({ space: Ui.SPACE_SM }) {
          FilterChip({
            label: $r('app.string.rank_audience_male'),
            active: this.audienceType === 'male',
            onTap: () => {
              this.audienceType = 'male';
              this.buildFeed();
              this.reload();
            }
          })
          FilterChip({
            label: $r('app.string.rank_audience_female'),
            active: this.audienceType === 'female',
            onTap: () => {
              this.audienceType = 'female';
              this.buildFeed();
              this.reload();
            }
          })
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
        .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD, bottom: Ui.SPACE_SM })
      }

      if (this.fState === LoadState.LOADING && this.fCount === 0) {
        ListItem() {
          LoadingView()
        }
      } else if (this.fState === LoadState.ERROR) {
        ListItem() {
          ErrorView({ text: $r('app.string.state_error'), detail: this.fErr, onRetry: () => { this.reload(); } })
        }
      } else if (this.fState === LoadState.EMPTY) {
        ListItem() {
          EmptyView({ text: $r('app.string.rank_empty') })
        }
      }

      LazyForEach(this.source, (c: Comic, i: number) => {
        ListItem() {
          RankRow({
            comic: c,
            rank: i + 1,
            coverSize: Math.round(56 * this.contentScale()),
            fontScale: 1 + (this.contentScale() - 1) * 0.5,
            onTap: (x: Comic) => { this.openDetail(x); }
          })
        }
        .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD })
      }, (c: Comic) => c.pathWord)

      ListItem() {
        ListFooter({ state: this.fState, count: this.fCount, hasMore: this.fMore })
      }

      ListItem() {
        BottomSpacer({ gap: this.bottomInset + Ui.TAB_BAR_H + Ui.TAB_BOTTOM_GAP + Ui.CONTENT_END_EXTRA })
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
  }

  build() {
    if (this.padLandscape()) {
      this.padBuild()
    } else {
      this.phoneBuild()
    }
  }
}
