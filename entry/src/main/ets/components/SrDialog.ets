import { LengthMetrics } from '@kit.ArkUI';
import { DownloadGroup, DownloadRecord } from '../state/Downloads';
import { Ui } from '../common/Ui';
import { AccentChip } from './FilterChip';
import { Logger } from '../common/Logger';

/** 倍率档位（用户可选） */
const SCALES: Array<number> = [1.5, 2, 2.5, 3, 3.5, 4];

/**
 * 「GPU 超分」弹窗：选倍率 + 章节范围（整本 / 某章 / 范围章节），确认后交给 `SrQueue`。
 *
 * 用法（LibraryScreen）：`srTarget`（当前点的那本）在 open 前赋值，
 * `onStart(scale, recs)` 里把算好的章节清单入队。
 */
@CustomDialog
export struct SrDialog {
  controller?: CustomDialogController;
  group: DownloadGroup | undefined = undefined;
  onStart: (scale: number, recs: Array<DownloadRecord>) => void = () => {};

  @State private srScale: number = 2;
  /** 0 整本 / 1 某章 / 2 范围 */
  @State private rangeMode: number = 0;
  @State private singleIdx: number = 0;
  @State private fromIdx: number = 0;
  @State private toIdx: number = 0;

  private chapterOptions(): Array<SelectOption> {
    const out: Array<SelectOption> = [];
    const g: DownloadGroup | undefined = this.group;
    if (g === undefined) {
      return out;
    }
    for (let i = 0; i < g.items.length; i++) {
      out.push({ value: `${i + 1}. ${g.items[i].chapterName}` });
    }
    return out;
  }

  private labelOf(i: number): string {
    const g: DownloadGroup | undefined = this.group;
    if (g === undefined || i < 0 || i >= g.items.length) {
      return '';
    }
    return `${i + 1}. ${g.items[i].chapterName}`;
  }

  /** 依据当前选择生成要处理的章节清单（范围自动纠正顺序） */
  private pickRecs(): Array<DownloadRecord> {
    const out: Array<DownloadRecord> = [];
    const g: DownloadGroup | undefined = this.group;
    if (g === undefined) {
      return out;
    }
    if (this.rangeMode === 0) {
      for (let i = 0; i < g.items.length; i++) {
        out.push(g.items[i]);
      }
      return out;
    }
    if (this.rangeMode === 1) {
      if (this.singleIdx >= 0 && this.singleIdx < g.items.length) {
        out.push(g.items[this.singleIdx]);
      }
      return out;
    }
    const lo: number = this.fromIdx <= this.toIdx ? this.fromIdx : this.toIdx;
    const hi: number = this.fromIdx <= this.toIdx ? this.toIdx : this.fromIdx;
    for (let i = lo; i <= hi && i < g.items.length; i++) {
      if (i >= 0) {
        out.push(g.items[i]);
      }
    }
    return out;
  }

  build() {
    Column({ space: Ui.SPACE_MD }) {
      Text($r('app.string.sr_title'))
        .fontSize(17)
        .fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.text_primary'))
        .width('100%')

      Text(this.group !== undefined ? this.group.comicName : '')
        .fontSize(Ui.FONT_CAPTION)
        .fontColor($r('app.color.text_tertiary'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')

      // —— 倍率 ——
      Text($r('app.string.sr_scale'))
        .fontSize(Ui.FONT_CAPTION)
        .fontColor($r('app.color.text_secondary'))
        .width('100%')
      Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(8), cross: LengthMetrics.vp(8) } }) {
        ForEach(SCALES, (s: number) => {
          AccentChip({
            label: `${s}×`,
            active: this.srScale === s,
            onTap: () => {
              this.srScale = s;
            }
          })
        }, (s: number) => `${s}`)
      }
      .width('100%')

      // —— 范围 ——
      Text($r('app.string.sr_range'))
        .fontSize(Ui.FONT_CAPTION)
        .fontColor($r('app.color.text_secondary'))
        .width('100%')
      Row({ space: 8 }) {
        AccentChip({
          label: $r('app.string.sr_range_all'),
          active: this.rangeMode === 0,
          onTap: () => {
            this.rangeMode = 0;
          }
        })
        AccentChip({
          label: $r('app.string.sr_range_one'),
          active: this.rangeMode === 1,
          onTap: () => {
            this.rangeMode = 1;
          }
        })
        AccentChip({
          label: $r('app.string.sr_range_span'),
          active: this.rangeMode === 2,
          onTap: () => {
            this.rangeMode = 2;
          }
        })
      }
      .width('100%')

      if (this.rangeMode === 1) {
        Select(this.chapterOptions())
          .selected(this.singleIdx)
          .value(this.labelOf(this.singleIdx))
          .font({ size: Ui.FONT_BODY })
          .width('100%')
          .onSelect((index: number) => {
            this.singleIdx = index;
          })
      }

      if (this.rangeMode === 2) {
        Row({ space: Ui.SPACE_SM }) {
          Select(this.chapterOptions())
            .selected(this.fromIdx)
            .value(this.labelOf(this.fromIdx))
            .font({ size: Ui.FONT_CAPTION })
            .layoutWeight(1)
            .onSelect((index: number) => {
              this.fromIdx = index;
            })
          Select(this.chapterOptions())
            .selected(this.toIdx)
            .value(this.labelOf(this.toIdx))
            .font({ size: Ui.FONT_CAPTION })
            .layoutWeight(1)
            .onSelect((index: number) => {
              this.toIdx = index;
            })
        }
        .width('100%')
      }

      // —— 操作 ——
      Row({ space: Ui.SPACE_MD }) {
        Button($r('app.string.sr_cancel'))
          .fontSize(Ui.FONT_BODY)
          .fontColor($r('app.color.text_secondary'))
          .backgroundColor($r('app.color.tag_bg'))
          .layoutWeight(1)
          .onClick(() => {
            this.controller?.close();
          })
        Button($r('app.string.sr_start'))
          .fontSize(Ui.FONT_BODY)
          .fontColor($r('app.color.on_brand'))
          .backgroundColor($r('app.color.brand_primary'))
          .layoutWeight(1)
          .onClick(() => {
            const recs: Array<DownloadRecord> = this.pickRecs();
            Logger.i('SrDialog', `点击开始：scale=${this.srScale} 章节=${recs.length}（group=${this.group !== undefined}）`);
            this.controller?.close();
            if (recs.length > 0) {
              this.onStart(this.srScale, recs);
            }
          })
      }
      .width('100%')
      .margin({ top: Ui.SPACE_SM })
    }
    .width('100%')
    .padding(Ui.SPACE_LG)
    .alignItems(HorizontalAlign.Start)
  }
}
