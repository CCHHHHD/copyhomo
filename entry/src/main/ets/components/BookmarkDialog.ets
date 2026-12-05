import { Ui } from '../common/Ui';

/**
 * 「插入 / 编辑书签」面板（底部弹层内容）。
 *
 * ★ 为什么是普通 `@Component` + `bindSheet`，而不是 `@CustomDialog`：
 *   `CustomDialogController` 只保证"声明为组件成员并在 build 中使用"这一种用法可靠；
 *   在事件回调里 `new` 一个出来再 `open()`，实测（社区与官方问答）经常弹不出来或
 *   拿不到 UI 上下文。阅读页本来就有一个 `bindSheet` 的体系，挂在这里最省事。
 *
 * 同一页再次打开就是"编辑备注"（书签以 (作品, 话, 页) 为唯一键，见 `Bookmarks`），
 * 这时额外给一个「删除书签」。
 */
@Component
export struct BookmarkSheet {
  /**
   * 副标题：`第 12 话 · 第 3 页`
   *
   * ★ 三个数据字段都用 `@Prop`：`bindSheet` 的内容实例可能被复用，
   *   普通成员只在首次创建时取一次值 —— 于是"给 A 页写完备注，翻两页再插书签"
   *   会把 A 页的备注一起带出来。`@Prop` 是父 → 子单向同步，切页时必然刷新。
   */
  @Prop subtitle: string = '';
  /** 初始备注（编辑时是已存在的备注） */
  @Prop @Watch('onInitialChanged') initial: string = '';
  /** true = 这一页已经有书签了（显示删除） */
  @Prop editing: boolean = false;
  onSave: (note: string) => void = (note: string) => {};
  onDelete: () => void = () => {};
  onClose: () => void = () => {};

  @State private note: string = '';

  aboutToAppear(): void {
    this.note = this.initial;
  }

  /** `@Prop` 变化时把输入框拉回新值（不能只在 aboutToAppear 里同步一次） */
  private onInitialChanged(): void {
    this.note = this.initial;
  }

  build() {
    Column({ space: Ui.SPACE_MD }) {
      Row() {
        Text(this.editing ? $r('app.string.bm_edit_title') : $r('app.string.bm_add_title'))
          .fontSize(Ui.FONT_TITLE)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
          .layoutWeight(1)
        SymbolGlyph($r('sys.symbol.xmark'))
          .fontSize(18)
          .fontColor([$r('app.color.text_tertiary')])
          .onClick(() => {
            this.onClose();
          })
      }
      .width('100%')

      Text(this.subtitle)
        .fontSize(Ui.FONT_CAPTION)
        .fontColor($r('app.color.text_tertiary'))
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')

      TextArea({ text: this.note, placeholder: $r('app.string.bm_note_hint') })
        .width('100%')
        .height(96)
        .fontSize(Ui.FONT_BODY)
        .maxLength(120)
        .backgroundColor($r('app.color.tag_bg'))
        .borderRadius(Ui.RADIUS_SM)
        .onChange((v: string) => {
          this.note = v;
        })

      Row({ space: Ui.SPACE_MD }) {
        if (this.editing) {
          Button($r('app.string.bm_delete'))
            .fontSize(Ui.FONT_BODY)
            .fontColor($r('app.color.danger'))
            .backgroundColor($r('app.color.tag_bg'))
            .height(40)
            .onClick(() => {
              this.onDelete();
            })
        }
        Column().layoutWeight(1)
        Button($r('app.string.action_save'))
          .fontSize(Ui.FONT_BODY)
          .fontColor($r('app.color.on_brand'))
          .backgroundColor($r('app.color.brand_primary'))
          .height(40)
          .padding({ left: Ui.SPACE_XL, right: Ui.SPACE_XL })
          .onClick(() => {
            // 备注可以留空（书签本身就是"标记这一页"）
            this.onSave(this.note.trim());
          })
      }
      .width('100%')
      .margin({ top: Ui.SPACE_XS })
    }
    .width('100%')
    .height('100%')
    .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD, top: Ui.SPACE_MD, bottom: Ui.SPACE_MD })
    .alignItems(HorizontalAlign.Start)
  }
}
