import { Api, ApiResult } from '../api/CopyApi';
import { Comic, Topic } from '../model/Models';
import { HomeData, HomeSection } from '../model/Home';
import { LoadState } from '../state/Sources';
import { Ui } from '../common/Ui';
import { Logger } from '../common/Logger';
import { ImmersiveWindow } from '../common/ImmersiveWindow';
import { DeviceForm } from '../common/DeviceForm';
import { AppSettings } from '../state/Store';
import { Routes, DetailParam, ListParam, ListKind } from '../navigation/Routes';
import { CoverImage, ShelfCard } from '../components/ComicViews';
import { edgeFadeBands } from '../components/EdgeFade';
import { LoadingView, EmptyView, ErrorView, SectionHeader, TopSpacer, BottomSpacer } from '../components/StateViews';
import { ContentFilter } from '../logic/ContentFilter';
import { AdultScanner } from '../logic/AdultScanner';

const TAG: string = 'Home';

/** 站点段名 → 标题字符串资源 */
function titleOf(key: string): Resource {
  if (key === 'recComics') {
    return $r('app.string.home_section_rec_comics');
  }
  if (key === 'recCartoons') {
    return $r('app.string.home_section_rec_cartoons');
  }
  if (key === 'rankWeeklyFreeComics') {
    return $r('app.string.home_section_rank_free');
  }
  if (key === 'rankWeeklyChargeComics') {
    return $r('app.string.home_section_rank_charge');
  }
  if (key === 'rankWeeklyChargeCartoons') {
    return $r('app.string.home_section_rank_cartoon');
  }
  if (key === 'updateWeeklyFreeComics') {
    return $r('app.string.home_section_update_free');
  }
  if (key === 'updateWeeklyChargeComics') {
    return $r('app.string.home_section_update_charge');
  }
  if (key === 'topics') {
    return $r('app.string.home_topics');
  }
  return $r('app.string.home_section_default');
}

/**
 * 首页。
 *
 * ## 顶部轮播 = 「日榜前五」（所有形态生效）
 *
 * 轮播的**结构、样式、交互保持原样**（Swiper 自动轮播 + 底部指示条 + 点击进详情），
 * 只把内容源从官方运营 banner 换成**日榜前五**的封面（`loadTop5()`）：
 * - **手机 / 平板竖屏**：顶部 168 高横幅轮播；
 * - **平板横屏**：左栏竖长条轮播，右栏分区纵列。
 *
 * 右栏里的横滑行（`comicRow` / `topicRow` 的 `pad` 参数 = false）不带左右页边距，
 * 由 ListItem 统一给出——手机版那条"负 padding + 行内 padding"的贴边滚动手感
 * 只在全屏列表里成立，窄列里会让内容外溢到栏外。
 */
@Component
export struct HomeScreen {
  stack: NavPathStack = new NavPathStack();
  scroller: Scroller = new Scroller();

  @StorageProp(ImmersiveWindow.KEY_TOP) topInset: number = 0;
  @StorageProp(ImmersiveWindow.KEY_BOTTOM) bottomInset: number = 0;
  @StorageProp(ImmersiveWindow.KEY_W) winW: number = 0;
  @StorageProp(ImmersiveWindow.KEY_H) winH: number = 0;
  @StorageProp(AppSettings.KEY_DISPLAY_MODE) displayMode: number = 0;
  /** 内容过滤版本号：规则变了就地把首页已解析的数据重新过滤一遍（不重新请求） */
  @StorageProp(ContentFilter.KEY_VERSION) @Watch('onFilterChanged') filterVersion: number = 0;

  @State state: LoadState = LoadState.IDLE;
  @State data: HomeData = new HomeData();
  @State err: string = '';
  @State detail: string = '';
  /** 顶部轮播的当前页（指示条用） */
  @State bannerIndex: number = 0;
  /** 顶部轮播的内容源：日榜前五（独立加载，不阻塞首页分区） */
  @State private top5: Array<Comic> = [];

  /** 首页原始响应：过滤规则变了要用它重新解析（`HomeData.from` 是纯函数，不联网） */
  private raw: ESObject | undefined = undefined;

  aboutToAppear(): void {
    Logger.i(TAG, '进入首页');
    this.load();
    this.loadTop5();
  }

  /** 平板横屏（左轮播 + 右分区）是否生效 */
  private padLandscape(): boolean {
    return DeviceForm.isPad(this.winW, this.displayMode) && DeviceForm.isLandscape(this.winW, this.winH);
  }

  /**
   * 过滤规则/屏蔽记录变了：拿原始响应重新解析。
   *
   * 不重新请求是有意的 —— 首页 28KB，而"学到一条新屏蔽"随时可能发生，
   * 重新请求会让用户返回首页时看到一次 loading 闪烁。
   */
  private onFilterChanged(): void {
    const raw: ESObject | undefined = this.raw;
    if (raw === undefined) {
      return;
    }
    const h: HomeData | undefined = Api.home(raw);
    if (h !== undefined) {
      this.data = h;
    }
  }

  private async load(): Promise<void> {
    if (this.state === LoadState.LOADING) {
      return;
    }
    this.state = LoadState.LOADING;
    this.err = '';
    this.detail = '';
    const r: ApiResult = await Api.homeIndex();
    if (!r.ok) {
      this.state = LoadState.ERROR;
      this.err = r.err.length > 0 ? r.err : r.message;
      this.detail = r.diag;
      Logger.w(TAG, `首页失败 host=${r.host} http=${r.httpStatus} code=${r.code} ${this.detail}`);
      return;
    }
    const h: HomeData | undefined = Api.home(r.results);
    if (h === undefined || h.sections.length === 0) {
      this.state = LoadState.EMPTY;
      Logger.w(TAG, `首页数据为空：http=${r.httpStatus} code=${r.code} `
        + `键=${h === undefined ? '(未解析)' : (h.rawKeys.length > 0 ? h.rawKeys.join(',') : '(无键)')} `
        + `原文=${r.raw.substring(0, 160)}`);
      return;
    }
    this.data = h;
    this.raw = r.results;
    this.state = LoadState.OK;
    Logger.i(TAG, `首页就绪：分区${h.sections.length}`);
  }

  /**
   * 顶部轮播的内容源：日榜前五（对全部形态生效）。
   *
   * 与首页分区独立接口、独立状态：失败只记日志、不占位 —— 首页分区照常显示
   * （轮播位保持不渲染）。过滤口径与排行榜一致（`ContentFilter.filterList` 标准档），
   * 排行列表接口不返回 restrict，取回后同样逐条核验分级（`AdultScanner.scan`）。
   */
  private async loadTop5(): Promise<void> {
    try {
      const list: Array<Comic> = await Api.ranks('day', 'male', 0);
      const kept: Array<Comic> = ContentFilter.filterList(list);
      const five: Array<Comic> = kept.slice(0, 5);
      AdultScanner.scan(five);
      this.top5 = five;
      Logger.i(TAG, `日榜前五就绪：${five.length} 条`);
    } catch (err) {
      Logger.w(TAG, `日榜前五加载失败：${Logger.errText(err as ESObject)}`);
    }
  }

  private openDetail(c: Comic): void {
    const p: DetailParam = new DetailParam();
    p.pathWord = c.pathWord;
    p.name = c.name;
    p.cover = c.cover;
    p.uuid = c.uuid;
    this.stack.pushPath({ name: Routes.DETAIL, param: p });
  }

  private openRankMore(): void {
    const p: ListParam = new ListParam();
    p.kind = ListKind.RANK;
    p.title = '排行榜';
    p.dateType = 'week';
    p.audienceType = 'male';
    this.stack.pushPath({ name: Routes.LIST, param: p });
  }

  // ---------------------------------------------------------------- 顶部轮播（内容 = 日榜前五）

  /**
   * 轮播的一页。
   *
   * ★ 轮播的**结构与样式完全保持原样**（封面铺满 + 底部渐变遮罩 + 圆角），
   *   只有内容源换了：原来喂的是官方运营 banner，现在喂**日榜前五**的封面
   *   （`this.top5`，字段一一对应），点击直达详情页。
   *   渐变遮罩保留：底图颜色不可控（来自图床），纯白 / 纯黑文字都会在某些封面上失效。
   */
  @Builder
  bannerItem(cover: string, pathWord: string, uuid: string) {
    Stack({ alignContent: Alignment.BottomStart }) {
      CoverImage({ url: cover, radius: Ui.RADIUS_LG })
      // 渐变遮罩：底图颜色不可控（来自图床），纯白 / 纯黑文字都会在某些封面上失效
      Column()
        .width('100%')
        .height('55%')
        .borderRadius({ bottomLeft: Ui.RADIUS_LG, bottomRight: Ui.RADIUS_LG })
        .linearGradient({
          angle: 180,
          colors: [['#00000000', 0.0], ['#B3000000', 1.0]]
        })
    }
    .width('100%')
    .height('100%')
    .onClick(() => {
      const p: DetailParam = new DetailParam();
      p.pathWord = pathWord;
      p.uuid = uuid;
      this.stack.pushPath({ name: Routes.DETAIL, param: p });
    })
  }

  /** 横滑的漫画行（每段站点固定给 6 条，无需虚拟化）；`pad` = 行内是否带左右页边距 */
  @Builder
  comicRow(section: HomeSection, pad: boolean) {
    Scroll() {
      Row({ space: Ui.SPACE_MD }) {
        ForEach(section.comics, (c: Comic) => {
          ShelfCard({
            comic: c,
            cardWidth: 104,
            showUpdate: section.kind === 2,
            onTap: (x: Comic) => { this.openDetail(x); }
          })
        }, (c: Comic) => c.pathWord)
      }
      .padding({ left: pad ? Ui.PAGE_PAD : 0, right: pad ? Ui.PAGE_PAD : 0 })
    }
    .scrollable(ScrollDirection.Horizontal)
    .scrollBar(BarState.Off)
    .width('100%')
    .height(190)
  }

  /** 专题横滑（kind 3）；`pad` 含义同上。 */
  @Builder
  topicRow(section: HomeSection, pad: boolean) {
    Scroll() {
      Row({ space: Ui.SPACE_MD }) {
        ForEach(section.topics, (t: Topic) => {
          Column({ space: Ui.SPACE_XS }) {
            CoverImage({ url: t.cover, imgW: 152, imgH: 94 })
            Text(t.title)
              .fontSize(Ui.FONT_CAPTION)
              .fontColor($r('app.color.text_primary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width(152)
          }
          .width(152)
          .alignItems(HorizontalAlign.Start)
          .onClick(() => {
            const p: ListParam = new ListParam();
            p.kind = ListKind.TOPIC;
            p.title = t.title;
            p.arg = t.pathWord;
            this.stack.pushPath({ name: Routes.LIST, param: p });
          })
        }, (t: Topic) => t.pathWord)
      }
      .padding({ left: pad ? Ui.PAGE_PAD : 0, right: pad ? Ui.PAGE_PAD : 0 })
    }
    .scrollable(ScrollDirection.Horizontal)
    .scrollBar(BarState.Off)
    .width('100%')
    .height(150)
  }

  // ---------------------------------------------------------------- 平板横屏

  /** 平板横屏左栏：轮播（内容 = 日榜前五封面，结构与手机轮播一致，占满左栏） */
  @Builder
  padBanner() {
    Stack({ alignContent: Alignment.Bottom }) {
      Swiper() {
        ForEach(this.top5, (c: Comic) => {
          this.bannerItem(c.cover, c.pathWord, c.uuid)
        }, (c: Comic) => `t5-${c.pathWord}`)
      }
      .autoPlay(true)
      .interval(4200)
      .loop(true)
      .indicator(false)
      .width('100%')
      .height('100%')
      .onChange((i: number) => {
        this.bannerIndex = i;
      })
      Row({ space: 4 }) {
        ForEach(this.top5, (c: Comic, i: number) => {
          Column()
            .width(i === this.bannerIndex ? 14 : 5)
            .height(5)
            .borderRadius(3)
            .backgroundColor(i === this.bannerIndex ? $r('app.color.brand_primary') : '#80FFFFFF')
        }, (c: Comic, i: number) => `${c.pathWord}-${i}`)
      }
      .margin({ bottom: Ui.SPACE_SM })
    }
    .width(DeviceForm.sideWidth(this.winW))
    .height('100%')
  }

  @Builder
  padBuild() {
    Row({ space: Ui.SPACE_LG }) {
      if (this.top5.length > 0) {
        this.padBanner()
      }

      // 右栏：分区纵列（自己的滚动；结构与手机版一致，只是窄了），
      // 滚动区上下叠渐变模糊过渡带（顶栏下沿 / 页签条上方不再硬切）
      Stack({ alignContent: Alignment.TopStart }) {
        List({ scroller: this.scroller, space: 0 }) {
          if (this.state === LoadState.LOADING && this.data.sections.length === 0) {
            ListItem() {
              LoadingView()
            }
          } else if (this.state === LoadState.ERROR) {
            ListItem() {
              ErrorView({ text: this.err, detail: this.detail, onRetry: () => { this.load(); } })
            }
          } else if (this.state === LoadState.EMPTY
            || (this.state === LoadState.OK && this.data.sections.length === 0)) {
            ListItem() {
              EmptyView()
            }
          }

          ForEach(this.data.sections, (s: HomeSection) => {
            ListItem() {
              Column() {
                SectionHeader({
                  title: titleOf(s.key),
                  onMore: s.key.indexOf('rank') === 0
                    ? () => { this.openRankMore(); }
                    : undefined
                })
                if (s.kind === 3) {
                  this.topicRow(s, false)
                } else {
                  this.comicRow(s, false)
                }
              }
              .width('100%')
            }
          }, (s: HomeSection) => s.key)

          ListItem() {
            BottomSpacer({ gap: Ui.CONTENT_END_EXTRA })
          }
        }
        .width('100%')
        .height('100%')
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring)

        edgeFadeBands(44, 40, $r('app.color.page_background'), $r('app.color.fade_page_clear'))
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

  // ---------------------------------------------------------------- 手机 / 平板竖屏

  @Builder
  phoneBuild() {
    List({ scroller: this.scroller, space: 0 }) {
      ListItem() {
        TopSpacer({ gap: this.topInset + Ui.TITLE_BAR_H })
      }

      if (this.state === LoadState.LOADING && this.data.sections.length === 0) {
        ListItem() {
          LoadingView()
        }
      } else if (this.state === LoadState.ERROR) {
        ListItem() {
          ErrorView({ text: this.err, detail: this.detail, onRetry: () => { this.load(); } })
        }
      } else if (this.state === LoadState.EMPTY || (this.state === LoadState.OK && this.data.sections.length === 0)) {
        ListItem() {
          EmptyView()
        }
      }

      // 顶部轮播：结构与样式同原版（168 高横幅 + 指示条），内容 = 日榜前五封面
      if (this.top5.length > 0) {
        ListItem() {
          Stack({ alignContent: Alignment.Bottom }) {
            Swiper() {
              ForEach(this.top5, (c: Comic) => {
                this.bannerItem(c.cover, c.pathWord, c.uuid)
              }, (c: Comic) => `t5-${c.pathWord}`)
            }
            .autoPlay(true)
            .interval(4200)
            .loop(true)
            .indicator(false)
            .width('100%')
            .height('100%')
            .onChange((i: number) => {
              this.bannerIndex = i;
            })
            Row({ space: 4 }) {
              ForEach(this.top5, (c: Comic, i: number) => {
                Column()
                  .width(i === this.bannerIndex ? 14 : 5)
                  .height(5)
                  .borderRadius(3)
                  .backgroundColor(i === this.bannerIndex ? $r('app.color.brand_primary') : '#80FFFFFF')
              }, (c: Comic, i: number) => `${c.pathWord}-${i}`)
            }
            .margin({ bottom: Ui.SPACE_SM })
          }
          .width('100%')
          .height(168)
          .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD })
          .margin({ top: Ui.SPACE_SM })
        }
      }

      ForEach(this.data.sections, (s: HomeSection) => {
        ListItem() {
          Column() {
            SectionHeader({
              title: titleOf(s.key),
              onMore: s.key.indexOf('rank') === 0
                ? () => { this.openRankMore(); }
                : undefined
            })
            if (s.kind === 3) {
              this.topicRow(s, true)
            } else {
              this.comicRow(s, true)
            }
          }
          .width('100%')
          .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD })
        }
      }, (s: HomeSection) => s.key)

      ListItem() {
        BottomSpacer({ gap: this.bottomInset + Ui.TAB_BAR_H + Ui.TAB_BOTTOM_GAP + Ui.CONTENT_END_EXTRA })
      }
    }
    .width('100%')
    .height('100%')
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring)
    .backgroundColor(Color.Transparent)
    .padding({ left: -Ui.PAGE_PAD, right: -Ui.PAGE_PAD })
  }

  build() {
    if (this.padLandscape()) {
      this.padBuild()
    } else {
      this.phoneBuild()
    }
  }
}
