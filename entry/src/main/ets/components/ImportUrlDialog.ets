import { promptAction } from '@kit.ArkUI';
import { Ui } from '../common/Ui';
import { Mhg } from '../api/MhgApi';

/**
 * 「导入作品链接」弹窗。
 *
 * 为什么需要：其他图源有一部分作品**站内搜索搜不到**（下架/合并/只保留直链），
 * 但订阅过、或者手里有 URL 的人打开链接就能看。没有这个入口，用户只能
 * 自己在浏览器里打开、再也没法在书架上追更。
 *
 * 这里只负责"收一个链接并做格式校验"，真正的抓取/订阅在书架页做
 * （`onSubmit` 回调）—— 弹窗不碰网络，失败提示也就不会卡在这个小窗里。
 */
@CustomDialog
export struct ImportUrlDialog {
  controller?: CustomDialogController;
  /** 用户点了「导入」（参数是原始输入，父级自己解析） */
  onSubmit: (raw: string) => void = () => {};

  @State private url: string = '';

  private submit(): void {
    const raw: string = this.url.trim();
    if (raw.length === 0) {
      promptAction.showToast({ message: '先粘贴作品链接', duration: 1400 });
      return;
    }
    if (Mhg.parseLink(raw).length === 0) {
      promptAction.showToast({
        message: '没认出作品编号，示例：manhua' + 'gui.com/comic/2712/',
        duration: 2200
      });
      return;
    }
    if (this.controller !== undefined) {
      this.controller.close();
    }
    this.onSubmit(raw);
  }

  build() {
    Column({ space: Ui.SPACE_MD }) {
      Text('导入作品链接')
        .fontSize(Ui.FONT_TITLE)
        .fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.text_primary'))
        .width('100%')

      Text('有些作品搜不到，但知道链接就能订阅。把作品页地址粘进来即可。')
        .fontSize(Ui.FONT_CAPTION)
        .fontColor($r('app.color.text_secondary'))
        .width('100%')

      TextInput({ text: this.url, placeholder: 'https://www.manhua' + 'gui.com/comic/2712/' })
        .type(InputType.Normal)
        .enterKeyType(EnterKeyType.Done)
        .fontSize(Ui.FONT_BODY)
        .height(44)
        .backgroundColor($r('app.color.tag_bg'))
        .borderRadius(Ui.RADIUS_SM)
        .onChange((v: string) => {
          this.url = v;
        })
        .onSubmit(() => {
          this.submit();
        })

      Row({ space: Ui.SPACE_MD }) {
        Button('取消')
          .layoutWeight(1)
          .height(42)
          .backgroundColor($r('app.color.tag_bg'))
          .fontColor($r('app.color.text_primary'))
          .onClick(() => {
            if (this.controller !== undefined) {
              this.controller.close();
            }
          })
        Button('导入')
          .layoutWeight(1)
          .height(42)
          .onClick(() => {
            this.submit();
          })
      }
      .width('100%')
    }
    .width('100%')
    .padding(Ui.PAGE_PAD)
    .backgroundColor($r('app.color.page_background'))
    .borderRadius(Ui.RADIUS_LG)
  }
}
