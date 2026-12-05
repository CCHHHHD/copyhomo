import { Comic } from '../model/Models';
import { Ui } from '../common/Ui';
import { Logger } from '../common/Logger';

const TAG: string = 'CoverCard';

/**
 * 封面图。
 *
 * 站点封面来自 `*.mangafunb.fun`（`s3`/`ss`/`so`/`sm` 是同一 CDN 家族，
 * **不要按主机名分支**）。实测直连可用、无鉴权、无防盗链。
 *
 * 加载失败时必须给一块有底色的占位，而不是留白：
 * 网格里一张图裂了却什么都没有，看起来像布局 bug。
 *
 * 加载中**不用 `Image.alt`**：`alt` 只收静态图资源，原先挂的是 `startIcon`
 * （深底 + 发光弧线），于是每张封面在出图前都是一块黑底发光图，观感很差。
 * 现在改成"白板 + 系统加载动图"：`surface_card` 打底（浅色即纯白，深色
 * 跟随主题成深色卡面），上面压一个系统自带的 `LoadingProgress`；
 * `onComplete` 一到就整层撤掉，失败或空 URL 走下面的缺图占位。
 */
@Component
export struct CoverImage {
  url: string = '';
  radius: number = Ui.RADIUS_MD;
  imgW: Length = '100%';
  imgH: Length = '100%';
  @State private failed: boolean = false;
  @State private loaded: boolean = false;

  build() {
    Stack({ alignContent: Alignment.Center }) {
      if (this.url.length > 0 && !this.failed) {
        Image(this.url)
          .width('100%')
          .height('100%')
          .objectFit(ImageFit.Cover)
          .onComplete(() => {
            this.loaded = true;
          })
          .onError((err: ImageError) => {
            if (!this.failed) {
              this.failed = true;
              Logger.w(TAG, `封面加载失败 ${this.url}：${err.message}`);
            }
          })
      }
      if (this.url.length > 0 && !this.failed && !this.loaded) {
        Column() {
          LoadingProgress()
            .width(Ui.SPACE_XL)
            .height(Ui.SPACE_XL)
            .color($r('app.color.brand_primary'))
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .backgroundColor($r('app.color.surface_card'))
      }
      if (this.url.length === 0 || this.failed) {
        Column({ space: Ui.SPACE_SM }) {
          SymbolGlyph($r('sys.symbol.book'))
            .fontSize(28)
            .fontColor([$r('app.color.text_tertiary')])
          Text($r('app.string.detail_cover_failed'))
            .fontSize(Ui.FONT_CAPTION)
            .fontColor($r('app.color.text_tertiary'))
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .backgroundColor($r('app.color.skeleton'))
      }
    }
    .width(this.imgW)
    .height(this.imgH)
    .borderRadius(this.radius)
    .clip(true)
    .backgroundColor($r('app.color.skeleton'))
  }
}

/**
 * 网格卡片（首页推荐 / 排行 / 搜索结果的通用形态）。
 *
 * 名次徽标只在 `rank > 0` 时出现；前三名用品牌色强调。
 */
@Component
export struct CoverCard {
  comic: Comic = new Comic();
  rank: number = 0;
  onTap: (c: Comic) => void = (c: Comic) => {};

  build() {
    Column({ space: Ui.SPACE_SM }) {
      Stack({ alignContent: Alignment.TopStart }) {
        CoverImage({ url: this.comic.cover, radius: Ui.RADIUS_MD })
        if (this.rank > 0) {
          Text(String(this.rank))
            .fontSize(11)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.rank <= 3 ? $r('app.color.on_brand') : $r('app.color.text_primary'))
            .textAlign(TextAlign.Center)
            .width(20)
            .height(20)
            .borderRadius(10)
            .margin({ left: 6, top: 6 })
            .backgroundColor(this.rank <= 3
              ? $r('app.color.brand_primary')
              : $r('app.color.glass_fallback'))
        }
      }
      .width('100%')
      .aspectRatio(1 / Ui.COVER_RATIO)

      Text(this.comic.name)
        .fontSize(Ui.FONT_BODY)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.text_primary'))
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')

      Text(this.comic.authorText.length > 0 ? this.comic.authorText : $r('app.string.detail_unknown_author'))
        .fontSize(Ui.FONT_CAPTION)
        .fontColor($r('app.color.text_tertiary'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .onClick(() => {
      this.onTap(this.comic);
    })
  }
}

/**
 * 横滑书架里的卡片（固定宽度 —— 横向 `List` 里 `%` 宽度没有参照物，会得到 0）。 */
@Component
export struct ShelfCard {
  comic: Comic = new Comic();
  cardWidth: number = 108;
  showUpdate: boolean = false;
  onTap: (c: Comic) => void = (c: Comic) => {};

  build() {
    Column({ space: Ui.SPACE_XS }) {
      CoverImage({ url: this.comic.cover, radius: Ui.RADIUS_MD, imgH: this.cardWidth * Ui.COVER_RATIO })
      Text(this.comic.name)
        .fontSize(Ui.FONT_CAPTION)
        .fontColor($r('app.color.text_primary'))
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')
      if (this.showUpdate && this.comic.latestChapter.length > 0) {
        Text(this.comic.latestChapter)
          .fontSize(10)
          .fontColor($r('app.color.text_tertiary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
      }
    }
    .width(this.cardWidth)
    .alignItems(HorizontalAlign.Start)
    .onClick(() => {
      this.onTap(this.comic);
    })
  }
}

/**
 * 排行行（名次 + 封面 + 标题 + 升降）。
 *
 * 升降箭头用 `riseSort` 的正负决定方向与颜色：正数上升（成功色）、
 * 负数下降（次要色），持平不画箭头。
 *
 * `coverSize` / `fontScale` 供**平板竖屏**按屏宽放大内容用
 * （默认 56 / 1 = 手机版式，手机与窄窗下的渲染与历史版本逐步一致）。
 */
@Component
export struct RankRow {
  comic: Comic = new Comic();
  rank: number = 0;
  /** 封面宽（vp）；高按 COVER_RATIO 推导 */
  @Prop coverSize: number = 56;
  /** 字号缩放（1 = 手机版式） */
  @Prop fontScale: number = 1;
  onTap: (c: Comic) => void = (c: Comic) => {};

  build() {
    Row({ space: Ui.SPACE_MD }) {
      Text(String(this.rank))
        .fontSize(Ui.FONT_TITLE * this.fontScale)
        .fontWeight(FontWeight.Bold)
        .fontColor(this.rank <= 3 ? $r('app.color.brand_primary') : $r('app.color.text_tertiary'))
        .width(32)
        .textAlign(TextAlign.Center)

      CoverImage({ url: this.comic.cover, radius: Ui.RADIUS_SM, imgW: this.coverSize,
        imgH: this.coverSize * Ui.COVER_RATIO })

      Column({ space: Ui.SPACE_XS }) {
        Text(this.comic.name)
          .fontSize(Ui.FONT_BODY * this.fontScale)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
        Text(this.comic.authorText.length > 0 ? this.comic.authorText : this.comic.themeText)
          .fontSize(Ui.FONT_CAPTION * (this.fontScale > 1.15 ? 1.15 : this.fontScale))
          .fontColor($r('app.color.text_tertiary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      if (this.comic.riseSort !== 0) {
        Row({ space: 2 }) {
          SymbolGlyph(this.comic.riseSort > 0
            ? $r('sys.symbol.arrow_up_to_line')
            : $r('sys.symbol.arrow_down_to_line'))
            .fontSize(12)
            .fontColor([this.comic.riseSort > 0 ? $r('app.color.success') : $r('app.color.text_tertiary')])
          Text(String(Math.abs(this.comic.riseSort)))
            .fontSize(Ui.FONT_CAPTION)
            .fontColor(this.comic.riseSort > 0 ? $r('app.color.success') : $r('app.color.text_tertiary'))
        }
      }
    }
    .width('100%')
    .padding({ top: Ui.SPACE_SM, bottom: Ui.SPACE_SM })
    .onClick(() => {
      this.onTap(this.comic);
    })
  }
}
