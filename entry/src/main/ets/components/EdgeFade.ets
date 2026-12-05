/**
 * 平板横屏分栏的"上下渐变过渡带"（全局构建函数）。
 *
 * ## 解决什么
 *
 * 分栏卡片里的滚动内容经过"栏头下沿"与"卡片底边"时是**硬裁切**的：
 * 半截行贴在栏头下面、最后一行贴着卡片边缘消失。这个函数生成一条覆盖层：
 * 上下各一条**从容器底色到全透明的渐变** —— 内容滚进带内逐渐被底色吞掉，
 * 到达边缘时已经完全消失。
 *
 * ## ★ 为什么不加"背景模糊"（重要教训）
 *
 * 第一版在带子上叠了 `backgroundBlurStyle(BlurStyle.COMPONENT_THICK)`，
 * 真机实测效果是全屏大色块：`backgroundBlurStyle` 的模糊半径极大，
 * 把带子背后的封面糊成一块浓色，且**材质层会压掉同组件上的 `linearGradient`
 * 蒙层** —— 结果只剩"高模糊色块"，不是渐变过渡。本工程对"模糊 + 渐变"
 * 的正确组合在别处已有先例（`ShelfSegBar` 用 `backgroundEffect` 自绘玻璃，
 * 那是"静态玻璃栏"的场景）；滚动边缘过渡用**纯渐变**才是干净且稳的形态。
 *
 * ## 用法（Stack 三层，覆盖层放在最后）
 *
 * ```ts
 * Stack({ alignContent: Alignment.TopStart }) {
 *   Column() { this.someList() }.width('100%').height('100%')
 *   edgeFadeBands(40, 32, $r('app.color.surface_card'), $r('app.color.fade_card_clear'))
 * }
 * .width('100%')
 * .layoutWeight(1)
 * ```
 *
 * ## 两个颜色参数
 *
 * 渐变的"实色端"必须与所在容器的底色**同色**（否则退化成一块色条）：
 * 卡片里传 `surface_card` + `fade_card_clear`；页面级（页面底色）传
 * `page_background` + `fade_page_clear`。`*_clear` 是同色全透明版 ——
 * 渐变中间段才不会偏灰。
 *
 * ## 命中测试
 *
 * 覆盖层设置了 `HitTestMode.None`（自身与子节点都不响应、也不阻塞下层），
 * 滑动/点击直接穿透到下面的列表。
 */
@Builder
export function edgeFadeBands(topH: number, bottomH: number, bg: ResourceColor, clear: ResourceColor) {
  Column() {
    if (topH > 0) {
      Column()
        .width('100%')
        .height(topH)
        .linearGradient({
          angle: 180,
          colors: [[bg, 0.0], [clear, 1.0]]
        })
    }
    Column().layoutWeight(1)
    if (bottomH > 0) {
      Column()
        .width('100%')
        .height(bottomH)
        .linearGradient({
          angle: 180,
          colors: [[clear, 0.0], [bg, 1.0]]
        })
    }
  }
  .width('100%')
  .height('100%')
  .hitTestBehavior(HitTestMode.None)
}
