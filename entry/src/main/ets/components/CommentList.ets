import { Api, One } from '../api/CopyApi';
import { Comment, CommentPage } from '../model/Models';
import { Logger } from '../common/Logger';
import { Ui, Icons } from '../common/Ui';
import { LoadState } from '../state/Sources';
import { AppSettings } from '../state/Store';
import { EmptyView, ErrorView, ListFooter, LoadingView } from './StateViews';

const TAG: string = 'CommentList';

/**
 * 一话的吐槽列表（阅读器底部弹层的内容）。
 *
 * ## 接口（事实来源：`research/probe/comments5.ps1` + `research/probe/m5-roasts.json`）
 *
 * `GET https://api.mangacopy.com/api/v3/roasts?chapter_id=<uuid>&limit&offset&_update=true`
 * → `code 200` / `results.total` / `results.list[]`，**不需要登录**。
 *
 * ★ 这个接口**只在 `api.mangacopy.com` 上存在**，内容接口用的那些主机
 *   （`api.2024manga.com` 等）对 `/api/v3/roasts` 一律 404 —— 所以走
 *   `Api.roasts()`（固定主机），**不要**改成 `Api.get()`（那会走主机池）。
 * ★ 请求头必须用 `HotHeaders.comment()`（桌面浏览器 profile、**不带
 *   `platform`/`version`**）；带上那两个头会被判成旧客户端并回
 *   `code 210 請升級到最新的APP(3.0.0)進行使用`。
 *
 * ## 为什么是 `@Component` 而不是页面
 *
 * 它只被 `screens/ReaderPage.ets` 的 `.bindSheet()` 用。章节一换，调用方
 * 用新的 `chapterUuid` 重建这个组件即可（`if` 分支 + 不同 UUID 的 key）。
 */
@Component
export struct CommentList {
  /** 当前章节 UUID；空串时什么都不发（避免把空参数打到服务器） */
  chapterUuid: string = '';
  /** 关闭按钮 */
  onClose: () => void = () => {};

  @State private list: Array<Comment> = [];
  @State private total: number = 0;
  /**
   * 已经取回的条数 = 下一页的 offset。
   *
   * ★ 名字**不能**叫 `offset`：`CustomComponent` 上已经有 `offset`（通用属性）
   *   `10505001 Property 'offset' in type 'CommentList' is not assignable to the
   *   same property in base type 'CustomComponent'` —— 编译期直接失败。
   */
  @State private loadedCount: number = 0;
  @State private state: LoadState = LoadState.IDLE;
  @State private err: string = '';
  @State private hasMore: boolean = true;
  /** 重入闸：不是 UI 状态，改它不需要触发刷新 */
  private loading: boolean = false;
  /** 已经配了代理就别再提示"去配代理" */
  @State private proxyOn: boolean = false;

  aboutToAppear(): void {
    this.proxyOn = AppSettings.proxy().length > 0;
    this.load(true);
  }

  /**
   * 拉一页吐槽。
   * @param reset true = 从头来（首次 / 重试），false = 往后接（到底部）
   */
  private async load(reset: boolean): Promise<void> {
    if (this.loading || this.chapterUuid.length === 0) {
      return;
    }
    this.loading = true;
    if (reset) {
      this.state = LoadState.LOADING;
      this.err = '';
    }
    const off: number = reset ? 0 : this.loadedCount;
    const got: One<CommentPage> = await Api.roasts(this.chapterUuid, off);
    this.loading = false;
    if (!got.ok) {
      this.err = got.fail;
      // 续页失败不算整页失败：保留已拿到的内容，让用户还能再点一次
      if (reset) {
        this.state = LoadState.ERROR;
      } else {
        this.hasMore = true;
      }
      return;
    }
    const page: CommentPage | undefined = got.value;
    if (page === undefined) {
      this.err = '接口没有返回可用数据';
      if (reset) {
        this.state = LoadState.ERROR;
      }
      return;
    }
    const next: Array<Comment> = reset ? [] : this.list.slice();
    for (let i = 0; i < page.list.length; i++) {
      next.push(page.list[i]);
    }
    this.list = next;
    this.total = page.total;
    this.loadedCount = off + page.list.length;
    // 服务器给了 total 就以它为准；total 为 0 时退化成"本页还有内容就还能翻"
    this.hasMore = page.list.length > 0
      && (page.total <= 0 ? true : this.list.length < page.total);
    this.state = this.list.length === 0 ? LoadState.EMPTY : LoadState.OK;
    Logger.i(TAG, `吐槽 offset=${off} 取回 ${page.list.length}，累计 ${this.list.length}/${page.total}`);
  }

  /** 到底部自动续页 */
  private loadMore(): void {
    if (this.hasMore && this.state === LoadState.OK) {
      this.load(false);
    }
  }

  @Builder header() {
    Row() {
      Text($r('app.string.reader_roasts'))
        .fontSize(Ui.FONT_TITLE)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.text_primary'))
      if (this.total > 0) {
        Text($r('app.string.comment_total', this.total))
          .fontSize(Ui.FONT_CAPTION)
          .fontColor($r('app.color.text_tertiary'))
          .margin({ left: Ui.SPACE_SM })
      }
      Blank()
      Stack({ alignContent: Alignment.Center }) {
        SymbolGlyph(Icons.close)
          .fontSize(20)
          .fontColor([$r('app.color.text_secondary')])
      }
      // 140×140px 的命中区（40vp）—— 与 HDS 标题栏的返回键同一尺寸，别缩成裸图标
      .width(40)
      .height(40)
      .onClick(() => {
        this.onClose();
      })
    }
    .width('100%')
    .height(Ui.TITLE_BAR_H)
    .padding({ left: Ui.PAGE_PAD, right: Ui.SPACE_SM })
  }

  @Builder row(c: Comment) {
    Row({ space: Ui.SPACE_MD }) {
      // 头像：远程图压在 person 符号上，图裂了也还有个人形，不留白洞
      Stack({ alignContent: Alignment.Center }) {
        SymbolGlyph(Icons.person)
          .fontSize(20)
          .fontColor([$r('app.color.text_tertiary')])
        if (c.avatar.length > 0) {
          Image(c.avatar)
            .width(36)
            .height(36)
            .borderRadius(18)
            .objectFit(ImageFit.Cover)
            .draggable(false)
        }
      }
      .width(36)
      .height(36)

      Column({ space: Ui.SPACE_XS }) {
        Row({ space: Ui.SPACE_SM }) {
          Text(c.userName.length > 0 ? c.userName : '匿名')
            .fontSize(Ui.FONT_CAPTION)
            .fontColor($r('app.color.text_secondary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
          Text(c.timeText)
            .fontSize(Ui.FONT_CAPTION)
            .fontColor($r('app.color.text_tertiary'))
        }
        .width('100%')

        Text(c.text)
          .fontSize(Ui.FONT_BODY)
          .fontColor($r('app.color.text_primary'))
          .lineHeight(21)
          .width('100%')
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .alignItems(VerticalAlign.Top)
    .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD, top: Ui.SPACE_MD, bottom: Ui.SPACE_MD })
  }

  build() {
    Column() {
      this.header()
      if (this.state === LoadState.LOADING || this.state === LoadState.IDLE) {
        Column() {
          LoadingView({ text: $r('app.string.state_loading') })
        }
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else if (this.state === LoadState.ERROR) {
        Column({ space: Ui.SPACE_MD }) {
          ErrorView({
            text: $r('app.string.comment_failed'),
            detail: this.err,
            onRetry: () => {
              this.load(true);
            }
          })
          // 这一类失败十有八九不是站点坏了，而是本机到该主机的路径被掐
          // （实测：TCP 建连后立刻 RST，`code 2300999`，TLS 都没开始）
          if (!this.proxyOn) {
            Text($r('app.string.comment_proxy_hint'))
              .fontSize(Ui.FONT_CAPTION)
              .fontColor($r('app.color.text_tertiary'))
              .textAlign(TextAlign.Center)
              .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD })
          }
        }
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else if (this.state === LoadState.EMPTY) {
        Column() {
          EmptyView({ text: $r('app.string.comment_empty'), symbol: Icons.comment })
        }
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else {
        List() {
          ForEach(this.list, (c: Comment) => {
            ListItem() {
              this.row(c)
            }
          }, (c: Comment) => c.id.toString())
          ListItem() {
            ListFooter({ state: this.state, count: this.list.length, hasMore: this.hasMore })
          }
        }
        .width('100%')
        .layoutWeight(1)
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring)
        .cachedCount(4)
        .onScrollIndex((first: number, last: number) => {
          if (last >= this.list.length - 3) {
            this.loadMore();
          }
        })
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.page_background'))
  }
}