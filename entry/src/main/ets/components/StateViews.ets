import { Ui } from '../common/Ui';
import { LoadState } from '../state/Sources';

/**
 * 状态占位视图。
 *
 * ★ 空/错必须分开：`EMPTY`（请求成功但没数据）与 `ERROR`（请求失败）的
 *   文案与可做的下一步完全不同。把两者混成一句"暂无内容"，用户会以为站点没货，
 *   而真实情况可能是网络断了。
 */
@Component
export struct LoadingView {
  text: ResourceStr = $r('app.string.state_loading');

  build() {
    Column({ space: Ui.SPACE_MD }) {
      LoadingProgress()
        .width(36)
        .height(36)
        .color($r('app.color.brand_primary'))
      Text(this.text)
        .fontSize(Ui.FONT_BODY)
        .fontColor($r('app.color.text_secondary'))
    }
    .width('100%')
    .padding({ top: 64, bottom: 64 })
    .justifyContent(FlexAlign.Center)
  }
}

@Component
export struct EmptyView {
  text: ResourceStr = $r('app.string.state_empty');
  symbol: Resource = $r('sys.symbol.doc_text');

  build() {
    Column({ space: Ui.SPACE_MD }) {
      SymbolGlyph(this.symbol)
        .fontSize(40)
        .fontColor([$r('app.color.text_tertiary')])
      Text(this.text)
        .fontSize(Ui.FONT_BODY)
        .fontColor($r('app.color.text_secondary'))
        .textAlign(TextAlign.Center)
    }
    .width('100%')
    .padding({ top: 64, bottom: 64, left: Ui.PAGE_PAD, right: Ui.PAGE_PAD })
    .justifyContent(FlexAlign.Center)
  }
}

/**
 * 失败视图。
 *
 * `detail` 用来展示**站点原始响应片段**：站点经常用与本问题无关的文案掩盖真因
 * （缺客户端指纹被写成"当前 app 版本过低"，风控被写成"操作太频繁"），
 * 所以只信报文不信文案 —— 把原文给用户看，他截图就能反馈。
 */
@Component
export struct ErrorView {
  text: ResourceStr = $r('app.string.state_error');
  detail: string = '';
  onRetry: () => void = () => {};

  build() {
    Column({ space: Ui.SPACE_MD }) {
      SymbolGlyph($r('sys.symbol.exclamationmark_circle'))
        .fontSize(40)
        .fontColor([$r('app.color.danger')])
      Text(this.text)
        .fontSize(Ui.FONT_BODY)
        .fontColor($r('app.color.text_primary'))
        .textAlign(TextAlign.Center)
      if (this.detail.length > 0) {
        Text(this.detail)
          .fontSize(Ui.FONT_CAPTION)
          .fontColor($r('app.color.text_tertiary'))
          .textAlign(TextAlign.Start)
          .maxLines(6)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .padding(Ui.SPACE_MD)
          .borderRadius(Ui.RADIUS_SM)
          .backgroundColor($r('app.color.surface_card'))
          .width('100%')
      }
      Button($r('app.string.action_retry'))
        .fontSize(Ui.FONT_BODY)
        .backgroundColor($r('app.color.brand_primary'))
        .fontColor($r('app.color.on_brand'))
        .onClick(() => {
          this.onRetry();
        })
    }
    .width('100%')
    .padding({ top: 56, bottom: 56, left: Ui.PAGE_PAD, right: Ui.PAGE_PAD })
    .justifyContent(FlexAlign.Center)
  }
}

/** 列表底部：加载中 / 已到底 */
@Component
export struct ListFooter {
  state: LoadState = LoadState.IDLE;
  count: number = 0;
  hasMore: boolean = true;

  build() {
    Row({ space: Ui.SPACE_SM }) {
      if (this.state === LoadState.LOADING) {
        LoadingProgress()
          .width(16)
          .height(16)
          .color($r('app.color.text_tertiary'))
        Text($r('app.string.state_loading'))
          .fontSize(Ui.FONT_CAPTION)
          .fontColor($r('app.color.text_tertiary'))
      } else if (this.count > 0 && !this.hasMore) {
        Text($r('app.string.state_no_more'))
          .fontSize(Ui.FONT_CAPTION)
          .fontColor($r('app.color.text_tertiary'))
      }
    }
    .width('100%')
    .height(48)
    .justifyContent(FlexAlign.Center)
  }
}

/** 分区标题（首页各段 / 详情页各栏） */
@Component
export struct SectionHeader {
  title: ResourceStr = '';
  onMore: (() => void) | undefined = undefined;

  build() {
    Row() {
      Text(this.title)
        .fontSize(Ui.FONT_TITLE)
        .fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.text_primary'))
        .layoutWeight(1)
      if (this.onMore !== undefined) {
        Row({ space: 2 }) {
          Text($r('app.string.action_more'))
            .fontSize(Ui.FONT_CAPTION)
            .fontColor($r('app.color.text_secondary'))
          SymbolGlyph($r('sys.symbol.chevron_right'))
            .fontSize(12)
            .fontColor([$r('app.color.text_tertiary')])
        }
        .onClick(() => {
          const cb: (() => void) | undefined = this.onMore;
          if (cb !== undefined) {
            cb();
          }
        })
      }
    }
    .width('100%')
    .padding({ top: Ui.SPACE_LG, bottom: Ui.SPACE_SM })
  }
}

/**
 * 顶部让位占位。
 *
 * ★ 让位必须做在**滚动内容的首个 item** 里（或 `contentStartOffset`），
 *   绝不能给根容器加 padding：后者会把整个列表视口往下推，
 *   内容永远滚不到顶栏下面，顶栏的滚动渐变模糊就没有素材可模糊了。
 *   同理，留白用占位 item 而不是 `List` 的 padding。
 */
@Component
export struct TopSpacer {
  gap: number = 0;

  build() {
    Column()
      .width('100%')
      .height(this.gap)
  }
}

/** 底部让位占位（悬浮页签条会压住最后一行内容） */
@Component
export struct BottomSpacer {
  gap: number = 0;

  build() {
    Column()
      .width('100%')
      .height(this.gap)
  }
}