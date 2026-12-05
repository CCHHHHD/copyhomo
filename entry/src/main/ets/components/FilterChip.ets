import { Ui } from '../common/Ui';

/**
 * 筛选胶囊 —— 排行时间/受众、搜索类型、分类题材与排序、设置里的主题与材质档位，
 * 全都是"一排小胶囊，点一个换选中"的同一个东西。
 *
 * ★★ 为什么是 `@Component` 而不是 `@Builder` —— 这是本文件存在的唯一理由。
 *
 *   ArkUI V1 的 `@Builder` **按值传参时不会因为参数变化而重绘**：参数在首次
 *   构建时就被捕获，之后调用点再传新值也只是复用旧结果。表现是"点了没反应"：
 *   真机实测（`RankScreen`）点「日榜」后数据确实换成了 `rank-day-male`
 *   （日志 `Copy.Feed: rank-day-male offset=0 取回 21`），但胶囊底色仍停在
 *   「周榜」—— 用户看不出筛选生效了。用 `@Builder` 的按引用传参（`$$`）只接受
 *   单个对象，为几个布尔值包一层对象反而更难读。
 *
 *   `@Component` + `@Prop` 是单向同步：父组件一改，子组件就重绘。改完实测
 *   选中态会跟着走。
 *
 *   ⚠️ 放在 `ForEach` 里的胶囊（分类题材那一排）光靠 `@Prop` 还不够：
 *      `ForEach` 对 key 未变的条目**整条跳过**，连子组件都不更新，
 *      所以调用方要把"是否选中"写进 key。见 `ComicListPage.browseBar()`。
 */

/** 选中态填充品牌色（排行、分类排序、设置项） */
@Component
export struct FilterChip {
  label: ResourceStr = '';
  /** ★ 必须是 `@Prop`：普通成员只在首次构建时赋值，父组件再改也不会同步 */
  @Prop active: boolean = false;
  /** 换行排布的胶囊组（设置页）需要留出行间距 */
  @Prop wrap: boolean = false;
  /** 点击回调：普通成员即可，闭包在调用时才读值 */
  onTap: () => void = () => {};

  build() {
    Text(this.label)
      .fontSize(Ui.FONT_CAPTION)
      .fontColor(this.active ? $r('app.color.on_brand') : $r('app.color.text_secondary'))
      .padding(this.wrap
        ? { left: 14, right: 14, top: 7, bottom: 7 }
        : { left: 14, right: 14, top: 6, bottom: 6 })
      .borderRadius(this.wrap ? 15 : 14)
      .backgroundColor(this.active ? $r('app.color.brand_primary') : $r('app.color.tag_bg'))
      .margin({ right: this.wrap ? Ui.SPACE_SM : 0, bottom: this.wrap ? Ui.SPACE_SM : 0 })
      .onClick(() => {
        this.onTap();
      })
  }
}

/** 选中态用品牌色浅底 + 品牌色文字（搜索页的热门题材、搜索类型） */
@Component
export struct AccentChip {
  label: ResourceStr = '';
  @Prop active: boolean = false;
  onTap: () => void = () => {};

  build() {
    Text(this.label)
      .fontSize(Ui.FONT_CAPTION)
      .fontColor(this.active ? $r('app.color.brand_primary') : $r('app.color.text_secondary'))
      .padding({ left: 12, right: 12, top: 6, bottom: 6 })
      .borderRadius(14)
      .backgroundColor(this.active ? $r('app.color.brand_primary_dim') : $r('app.color.tag_bg'))
      .onClick(() => {
        this.onTap();
      })
  }
}

/**
 * 分段控件的一半：选中半透明亮底加粗，两半等宽（书架页订阅/历史/下载）。
 *
 * ★ 选中底走 `seg_active_bg`（半透明）而不是不透明的 `surface_card`：
 *   这个分段条是**玻璃悬浮栏**（`ShelfSegBar`）的内容，选中块如果是实心白，
 *   会把栏底的玻璃效果整块盖住 —— 半透明亮底既保留"选中"的层次，
 *   又不挡背后的模糊采样。
 */
@Component
export struct SegChip {
  label: ResourceStr = '';
  @Prop active: boolean = false;
  onTap: () => void = () => {};

  build() {
    Text(this.label)
      .fontSize(Ui.FONT_BODY)
      .fontWeight(this.active ? FontWeight.Bold : FontWeight.Normal)
      .fontColor(this.active ? $r('app.color.text_primary') : $r('app.color.text_secondary'))
      .textAlign(TextAlign.Center)
      .layoutWeight(1)
      .height(36)
      .borderRadius(18)
      .backgroundColor(this.active ? $r('app.color.seg_active_bg') : Color.Transparent)
      .onClick(() => {
        this.onTap();
      })
  }
}