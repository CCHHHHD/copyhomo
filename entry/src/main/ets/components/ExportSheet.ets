import { common } from '@kit.AbilityKit';
import { DownloadGroup, DownloadRecord, Downloads } from '../state/Downloads';
import { Export, ExportFormat, ExportPhase, ExportProgress } from '../logic/Export';
import { Ui } from '../common/Ui';
import { Logger } from '../common/Logger';

const TAG: string = 'ExportUI';

/** 不支持的行（列表里标灰 + 「不支持」，不做假按钮） */
class UnsupportedFormat {
  name: string = '';
  why: string = '';
}

/**
 * 导出面板（书架 → 下载 → 左滑「导出」）。
 *
 * ## 三态
 *
 * - **选格式**：CBZ / PDF / EPUB 三行可用；RAR·CBR / 7Z·CBZ7 / MOBI 三行标"不支持"
 *   （系统没有对应编码能力，写出来读不回去 —— 与其做个假按钮，不如说清楚）。
 * - **进行中**：进度条 + "第 N / M 页"，可取消。设计上导出是**长任务**
 *   （几百页要几十秒），所以面板关掉也照跑，再打开还能看到进度。
 * - **完成 / 失败**：给出写了哪些文件、多大；失败给出原因，可直接换格式再来。
 *
 * ★ 状态不放在组件里：真正的进度在 `Export`（静态），本组件只按
 *   `Export.APP_KEY` 版本号把标量拷进 `@State` —— 静态对象改了引用不变，
 *   直接绑对象属性不会触发重绘。
 */
@Component
export struct ExportSheet {
  group: DownloadGroup = new DownloadGroup();
  onClose: () => void = () => {};

  @StorageProp(Export.APP_KEY) @Watch('onTick') ver: number = 0;

  @State private phase: number = ExportPhase.IDLE;
  @State private step: number = 0;
  @State private total: number = 0;
  @State private label: string = '';
  @State private err: string = '';
  @State private files: string = '';
  @State private bytes: number = 0;
  @State private chapters: number = 0;
  @State private sr: boolean = false;
  @State private busy: boolean = false;
  /** 当前进度属于哪一本（见 `ExportProgress.owner`） */
  @State private owner: string = '';

  private unsupported: Array<UnsupportedFormat> = ExportSheet.unsupportedList();

  private static unsupportedList(): Array<UnsupportedFormat> {
    const out: Array<UnsupportedFormat> = [];
    const a: UnsupportedFormat = new UnsupportedFormat();
    a.name = 'RAR / CBR';
    a.why = '系统没有 RAR 编码器';
    out.push(a);
    const b: UnsupportedFormat = new UnsupportedFormat();
    b.name = '7Z / CBZ7';
    b.why = '系统没有 7Z 编码器';
    out.push(b);
    const c: UnsupportedFormat = new UnsupportedFormat();
    c.name = 'MOBI';
    c.why = '系统没有 MOBI 编码器';
    out.push(c);
    return out;
  }

  aboutToAppear(): void {
    this.pull();
  }

  private onTick(): void {
    this.pull();
  }

  private pull(): void {
    const p: ExportProgress = Export.progress();
    this.phase = p.phase;
    this.step = p.step;
    this.total = p.total;
    this.label = p.label;
    this.err = p.err;
    this.files = p.files;
    this.bytes = p.bytes;
    this.chapters = p.chapters;
    this.sr = p.sr;
    this.busy = Export.isBusy();
    this.owner = p.owner;
    // 上一本漫画的导出结果不该出现在这本的面板里（导出进行中除外）
    if (!this.busy && this.phase !== ExportPhase.IDLE
      && this.owner.length > 0 && this.owner !== this.ownerKey()) {
      this.phase = ExportPhase.IDLE;
      this.step = 0;
      this.total = 0;
      this.err = '';
      this.files = '';
      this.bytes = 0;
      this.chapters = 0;
      this.sr = false;
    }
  }

  /** 本面板对应的漫画标识（与 `ExportProgress.owner` 同一套写法） */
  private ownerKey(): string {
    return `${this.group.isSr ? 'sr' : 'base'}:${this.group.pathWord}`;
  }

  /** 本漫画里"已下载完成"的章节数（列表信息用，未开始导出时也能显示） */
  private doneChapters(): number {
    let n: number = 0;
    for (let i = 0; i < this.group.items.length; i++) {
      const r: DownloadRecord = this.group.items[i];
      if (r.status === Downloads.STATUS_DONE && r.total > 0 && r.done >= r.total) {
        n++;
      }
    }
    return n;
  }

  private title(): string {
    const n: string = this.group.comicName.length > 0 ? this.group.comicName : this.group.pathWord;
    return this.group.isSr ? `${n}-超分` : n;
  }

  private start(fmt: number): void {
    if (Export.isBusy()) {
      this.toast('已有导出任务在进行中');
      return;
    }
    if (this.doneChapters() === 0) {
      this.toast('这本漫画还没有下载完成的章节');
      return;
    }
    let ctx: common.UIAbilityContext | undefined = undefined;
    try {
      ctx = getContext(this) as common.UIAbilityContext;
    } catch (e) {
      ctx = undefined;
    }
    if (ctx === undefined) {
      this.toast('拿不到应用上下文，导出失败');
      return;
    }
    Logger.i(TAG, `开始导出：${this.title()} 格式=${fmt}`);
    Export.start(ctx, this.group, fmt);
  }

  private toast(msg: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: msg, duration: 1600 });
    } catch (err) {
      Logger.w(TAG, `toast 失败：${Logger.errText(err as ESObject)}`);
    }
  }

  private sizeText(): string {
    const mb: number = this.bytes / (1024 * 1024);
    if (mb >= 1) {
      return `${Math.round(mb * 10) / 10} MB`;
    }
    return `${Math.max(1, Math.round(this.bytes / 1024))} KB`;
  }

  private fmtName(f: number): string {
    if (f === ExportFormat.PDF) {
      return 'PDF';
    }
    if (f === ExportFormat.EPUB) {
      return 'EPUB';
    }
    return 'CBZ';
  }

  // ---------------------------------------------------------------- 视图

  @Builder
  header() {
    Row({ space: Ui.SPACE_SM }) {
      Column({ space: 2 }) {
        Text($r('app.string.export_title'))
          .fontSize(Ui.FONT_TITLE)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
        Text(this.title())
          .fontSize(Ui.FONT_CAPTION)
          .fontColor($r('app.color.text_secondary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      SymbolGlyph($r('sys.symbol.xmark'))
        .fontSize(18)
        .fontColor([$r('app.color.text_tertiary')])
        .onClick(() => {
          this.onClose();
        })
    }
    .width('100%')
    .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD, top: Ui.SPACE_LG, bottom: Ui.SPACE_MD })
  }

  @Builder
  fmtRow(name: string, hint: string, supported: boolean, fmt: number) {
    Row({ space: Ui.SPACE_MD }) {
      Column({ space: 2 }) {
        Text(name)
          .fontSize(Ui.FONT_BODY)
          .fontWeight(FontWeight.Medium)
          .fontColor(supported ? $r('app.color.text_primary') : $r('app.color.text_tertiary'))
        Text(hint)
          .fontSize(Ui.FONT_CAPTION)
          .fontColor(supported ? $r('app.color.text_secondary') : $r('app.color.text_tertiary'))
          .maxLines(2)
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      if (supported) {
        SymbolGlyph($r('sys.symbol.chevron_right'))
          .fontSize(16)
          .fontColor([$r('app.color.text_tertiary')])
      } else {
        Text($r('app.string.export_unsupported'))
          .fontSize(Ui.FONT_CAPTION)
          .fontColor($r('app.color.text_tertiary'))
          .padding({ left: 8, right: 8, top: 3, bottom: 3 })
          .borderRadius(9)
          .backgroundColor($r('app.color.tag_bg'))
      }
    }
    .width('100%')
    .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD, top: Ui.SPACE_MD, bottom: Ui.SPACE_MD })
    .onClick(() => {
      if (supported) {
        this.start(fmt);
      }
    })
  }

  @Builder
  pickView() {
    Column() {
      Text(`已下载完成 ${this.doneChapters()} / 共 ${this.group.items.length} 话`
        + (this.group.isSr ? '（超分版）' : ''))
        .fontSize(Ui.FONT_CAPTION)
        .fontColor($r('app.color.text_tertiary'))
        .width('100%')
        .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD, bottom: Ui.SPACE_SM })

      this.fmtRow('CBZ', '图片按顺序装进一个压缩包，多数漫画阅读器可直接打开',
        true, ExportFormat.CBZ)
      Divider().color($r('app.color.divider_color')).margin({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD })
      this.fmtRow('PDF', '单文件、按页排版，适合分享与打印', true, ExportFormat.PDF)
      Divider().color($r('app.color.divider_color')).margin({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD })
      this.fmtRow('EPUB', '单文件电子书，阅读器里可翻页、可跳章节', true, ExportFormat.EPUB)
      Divider().color($r('app.color.divider_color')).margin({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD })

      ForEach(this.unsupported, (u: UnsupportedFormat) => {
        this.fmtRow(u.name, u.why, false, -1)
      }, (u: UnsupportedFormat) => u.name)

      Text($r('app.string.export_hint'))
        .fontSize(Ui.FONT_CAPTION)
        .fontColor($r('app.color.text_tertiary'))
        .width('100%')
        .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD, top: Ui.SPACE_MD })
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  buildView() {
    Column({ space: Ui.SPACE_MD }) {
      Row({ space: Ui.SPACE_SM }) {
        Text($r('app.string.export_progress'))
          .fontSize(Ui.FONT_BODY)
          .fontColor($r('app.color.text_primary'))
        Column().layoutWeight(1)
        Text(`${this.step} / ${this.total > 0 ? this.total : 1}`)
          .fontSize(Ui.FONT_CAPTION)
          .fontColor($r('app.color.text_secondary'))
      }
      .width('100%')

      Progress({
        value: this.step,
        total: this.total > 0 ? this.total : 1,
        type: ProgressType.Linear
      })
        .width('100%')
        .height(6)
        .color($r('app.color.brand_primary'))

      Text(this.label)
        .fontSize(Ui.FONT_CAPTION)
        .fontColor($r('app.color.text_secondary'))
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')

      Text(`格式 ${this.fmtName(Export.progress().fmt)}`
        + (this.sr ? ` · 含超分版另存（_sr）` : '')
        + ` · 共 ${this.chapters} 话`)
        .fontSize(Ui.FONT_CAPTION)
        .fontColor($r('app.color.text_tertiary'))
        .width('100%')

      if (this.phase === ExportPhase.ASK) {
        Text($r('app.string.export_ask'))
          .fontSize(Ui.FONT_CAPTION)
          .fontColor($r('app.color.text_secondary'))
          .width('100%')
      }

      Button($r('app.string.export_cancel'))
        .width('100%')
        .height(44)
        .backgroundColor($r('app.color.surface_card_pressed'))
        .fontColor($r('app.color.text_primary'))
        .onClick(() => {
          Export.cancel();
        })
    }
    .width('100%')
    .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD, top: Ui.SPACE_MD })
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  doneView() {
    Column({ space: Ui.SPACE_MD }) {
      Row({ space: Ui.SPACE_SM }) {
        SymbolGlyph($r('sys.symbol.checkmark_circle'))
          .fontSize(22)
          .fontColor([$r('app.color.success')])
        Text($r('app.string.export_done'))
          .fontSize(Ui.FONT_TITLE)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
      }
      .width('100%')

      Text(this.files.length > 0 ? this.files : this.label)
        .fontSize(Ui.FONT_BODY)
        .fontColor($r('app.color.text_primary'))
        .width('100%')

      Text(`共 ${this.sizeText()}${this.sr ? '（含 _sr 超分文件）' : ''}`)
        .fontSize(Ui.FONT_CAPTION)
        .fontColor($r('app.color.text_secondary'))
        .width('100%')

      Button($r('app.string.export_close'))
        .width('100%')
        .height(44)
        .onClick(() => {
          this.onClose();
        })

      Text($r('app.string.export_done_hint'))
        .fontSize(Ui.FONT_CAPTION)
        .fontColor($r('app.color.text_tertiary'))
        .width('100%')
    }
    .width('100%')
    .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD, top: Ui.SPACE_LG })
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  failView() {
    Column({ space: Ui.SPACE_MD }) {
      Row({ space: Ui.SPACE_SM }) {
        SymbolGlyph($r('sys.symbol.exclamationmark_circle'))
          .fontSize(22)
          .fontColor([$r('app.color.danger')])
        Text(this.phase === ExportPhase.CANCEL
          ? $r('app.string.export_cancelled') : $r('app.string.export_failed'))
          .fontSize(Ui.FONT_TITLE)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
      }
      .width('100%')

      if (this.err.length > 0) {
        Text(this.err)
          .fontSize(Ui.FONT_CAPTION)
          .fontColor($r('app.color.text_secondary'))
          .width('100%')
      }

      Button($r('app.string.export_retry'))
        .width('100%')
        .height(44)
        .onClick(() => {
          Export.reset();
          this.pull();
        })

      Button($r('app.string.action_close'))
        .width('100%')
        .height(44)
        .backgroundColor($r('app.color.surface_card_pressed'))
        .fontColor($r('app.color.text_primary'))
        .onClick(() => {
          this.onClose();
        })
    }
    .width('100%')
    .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD, top: Ui.SPACE_LG })
    .alignItems(HorizontalAlign.Start)
  }

  build() {
    Column() {
      this.header()

      if (this.phase === ExportPhase.DONE) {
        this.doneView()
      } else if (this.phase === ExportPhase.FAILED || this.phase === ExportPhase.CANCEL) {
        this.failView()
      } else if (this.phase === ExportPhase.ASK || this.phase === ExportPhase.BUILD) {
        this.buildView()
      } else {
        this.pickView()
      }

      Blank()
    }
    .width('100%')
    .height('100%')
    .alignItems(HorizontalAlign.Start)
  }
}
