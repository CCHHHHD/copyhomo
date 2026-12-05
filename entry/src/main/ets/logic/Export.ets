import { common } from '@kit.AbilityKit';
import { fileIo, picker } from '@kit.CoreFileKit';
import { image } from '@kit.ImageKit';
import { DownloadGroup, DownloadRecord, Downloads } from '../state/Downloads';
import { SrLibrary } from '../state/SrLibrary';
import { Logger } from '../common/Logger';
import { ImageSniff, JpegMeta, PdfWriter, ZipWriter } from './Archive';

const TAG: string = 'Export';

/** 导出格式（只列真正能做的三种） */
export class ExportFormat {
  static readonly CBZ: number = 0;
  static readonly PDF: number = 1;
  static readonly EPUB: number = 2;

  static extOf(f: number): string {
    if (f === ExportFormat.PDF) {
      return 'pdf';
    }
    if (f === ExportFormat.EPUB) {
      return 'epub';
    }
    return 'cbz';
  }
}

/** 导出阶段 */
export class ExportPhase {
  /** 空闲（面板显示格式列表） */
  static readonly IDLE: number = 0;
  /** 正在等系统保存框返回位置 */
  static readonly ASK: number = 1;
  /** 正在写文件 */
  static readonly BUILD: number = 2;
  /** 完成 */
  static readonly DONE: number = 3;
  /** 失败 */
  static readonly FAILED: number = 4;
  /** 用户取消（保存框里取消 / 主动中止） */
  static readonly CANCEL: number = 5;
}

/** 一次导出的进度快照（UI 逐帧读它，非响应式；靠 `APP_KEY` 版本号触发重绘） */
export class ExportProgress {
  phase: number = ExportPhase.IDLE;
  /** 已处理页数 */
  step: number = 0;
  /** 总页数（按章节声明的页数算；缺文件的页也占一格，进度条才不会突然跳） */
  total: number = 0;
  /** 本次导出覆盖的章节数 */
  chapters: number = 0;
  /** 是否包含"超分版"另存文件 */
  sr: boolean = false;
  /** 当前动作（显示在进度条下方） */
  label: string = '';
  /** 失败原因 */
  err: string = '';
  /** 写出的文件名（完成时） */
  files: string = '';
  /** 写出的字节数（完成时） */
  bytes: number = 0;
  /** 选中的格式 */
  fmt: number = ExportFormat.CBZ;
  /**
   * 这次导出属于哪一本（`base:<pathWord>` / `sr:<pathWord>`）。
   * 面板据此判断"上次的结果是不是当前这本的" —— 换一本漫画再打开面板时，
   * 不该还显示上一本的"导出完成"。
   */
  owner: string = '';
}

/** 导出任务里的一章（目录 + 页数；不含任何 UI 状态） */
class ExportChapter {
  name: string = '';
  dir: string = '';
  /** 章节声明的页数（`N.jpg` 的 N 上界） */
  pages: number = 0;
}

/** 一次导出任务的页面来源（一本漫画 / 一本超分版） */
class ExportSource {
  title: string = '';
  /** 文件名主干（已去掉非法字符） */
  base: string = '';
  chapters: Array<ExportChapter> = [];
  /** 声明页数合计（进度分母） */
  pages: number = 0;
  sr: boolean = false;
}

/** 一页可用的图片（PDF 用） */
class ExportImage {
  data: Uint8Array = new Uint8Array(0);
  w: number = 0;
  h: number = 0;
  /** PDF 的 `/ColorSpace`（灰度图必须写 DeviceGray，否则部分阅读器整页偏色） */
  cs: string = '/DeviceRGB';
}

/**
 * 漫画导出（书架 → 下载 → 左滑「导出」）。
 *
 * ## 能力边界（照实写，别假装支持）
 *
 * - **CBZ**：ZIP 内按顺序平铺图片，绝大多数漫画阅读器直接可读；
 * - **PDF**：一页一张图（JPEG `DCTDecode` 原始码流），按图片比例定页面尺寸；
 * - **EPUB**：标准 EPUB 2（mimetype + container + OPF + NCX + 每页 XHTML），
 *   电子书阅读器可读，也能当"带封面的压缩包"用。
 * - **RAR/CBR、7Z/CBZ7、MOBI 不做**：系统没有对应编码能力，写出来自己都读不回去，
 *   在菜单里如实标注"不支持"。（读取侧同样没有对应解码器，属于平台限制。）
 *
 * ## 为什么全部"边读边写"
 *
 * 一本几百话的漫画轻松上 G：先拼内存再落盘必然 OOM。CBZ/EPUB 走 `ZipWriter`
 * 的流式复制，PDF 一页一页写，内存占用只有一个分块缓冲 + 当前页的 JPEG。
 *
 * ## 保存位置只问一次
 *
 * `picker.save({ newFileNames: [...] })` 支持**一次创建多个文件**（同一目录）：
 * 主文件 + 需要时的 `_sr` 另存文件一起交给系统保存框，用户确认一次即可。
 * 万一系统只给了 1 个 URI（部分 ROM 不支持多文件保存），主文件照常导出，
 * 超分文件跳过并在完成文案里说明。
 */
export class Export {
  /** AppStorage 键：进度/阶段一变就 +1，面板据此重绘 */
  static readonly APP_KEY: string = 'exportVersion';

  private static prog: ExportProgress = new ExportProgress();
  private static busyFlag: boolean = false;
  private static cancelFlag: boolean = false;
  private static version: number = 0;
  private static packer: image.ImagePacker | undefined = undefined;
  /** 上一次刷 UI 的时间戳（进度节流用，见 `tick`） */
  private static lastBump: number = 0;

  static progress(): ExportProgress {
    return Export.prog;
  }

  static isBusy(): boolean {
    return Export.busyFlag;
  }

  /** 中止：写盘循环每页自查一次，命中即收尾 */
  static cancel(): void {
    if (!Export.busyFlag) {
      return;
    }
    Export.cancelFlag = true;
    Export.prog.label = '正在取消…';
    Export.bump();
    Logger.i(TAG, '导出已被用户取消');
  }

  /** 把面板拉回"格式列表"（失败/取消后重来；导出进行中不允许重置） */
  static reset(): void {
    if (Export.busyFlag) {
      return;
    }
    Export.prog = new ExportProgress();
    Export.bump();
  }

  /**
   * 开始一次导出。**不 await**：面板只管读进度，
   * 完成/失败都体现在 `ExportProgress.phase` 上。
   */
  static start(ctx: common.UIAbilityContext, group: DownloadGroup, fmt: number): void {
    if (Export.busyFlag) {
      return;
    }
    Export.busyFlag = true;
    Export.cancelFlag = false;
    Export.lastBump = 0;
    Export.prog = new ExportProgress();
    Export.prog.fmt = fmt;
    Export.prog.owner = `${group.isSr ? 'sr' : 'base'}:${group.pathWord}`;
    Export.prog.phase = ExportPhase.ASK;
    Export.bump();
    Export.run(ctx, group, fmt).then(() => {
      Export.busyFlag = false;
      Export.bump();
    }).catch((err: ESObject) => {
      Export.fail(`导出异常：${Logger.errText(err)}`);
      Export.busyFlag = false;
      Export.bump();
    });
  }

  // ---------------------------------------------------------------- 主流程

  private static async run(ctx: common.UIAbilityContext, group: DownloadGroup, fmt: number): Promise<void> {
    try {
      const main: ExportSource | undefined = group.isSr
        ? Export.planSr(group.pathWord, group.comicName, false)
        : Export.planBase(group);
      // 原画本导出时，若这本漫画还有超分产物，额外导出一个 `_sr` 文件
      const extra: ExportSource | undefined = group.isSr
        ? undefined
        : Export.planSr(group.pathWord, group.comicName, true);
      if (main === undefined && extra === undefined) {
        Export.fail('没有已下载完成的章节，先下载再导出。');
        return;
      }
      const ext: string = ExportFormat.extOf(fmt);
      const names: Array<string> = [];
      if (main !== undefined) {
        names.push(`${main.base}.${ext}`);
      }
      if (extra !== undefined) {
        names.push(`${extra.base}.${ext}`);
      }
      Export.prog.chapters = (main !== undefined ? main.chapters.length : 0)
        + (extra !== undefined ? extra.chapters.length : 0);
      Export.prog.total = (main !== undefined ? main.pages : 0)
        + (extra !== undefined ? extra.pages : 0);
      Export.prog.sr = extra !== undefined;
      Export.prog.label = '请选择保存位置…';
      Export.bump();

      const uris: Array<string> = await Export.ask(ctx, names);
      if (uris.length === 0) {
        Export.prog.phase = ExportPhase.CANCEL;
        Export.prog.label = '已取消';
        Export.bump();
        Logger.i(TAG, '保存框被取消');
        return;
      }
      Export.prog.phase = ExportPhase.BUILD;
      Export.prog.label = '准备写入…';
      Export.bump();

      let idx: number = 0;
      const doneFiles: Array<string> = [];
      if (main !== undefined) {
        const rc: number = idx < uris.length
          ? await Export.write(main, fmt, uris[idx])
          : 0;
        if (rc < 0) {
          Export.prog.phase = ExportPhase.CANCEL;
          Export.prog.label = '已取消';
          Export.bump();
          return;
        }
        if (rc === 0) {
          Export.fail(`写入失败：${names[idx]}`);
          return;
        }
        doneFiles.push(names[idx]);
        idx++;
      }
      if (extra !== undefined) {
        if (idx < uris.length) {
          const rc: number = await Export.write(extra, fmt, uris[idx]);
          if (rc < 0) {
            Export.prog.phase = ExportPhase.CANCEL;
            Export.prog.label = '已取消';
            Export.bump();
            return;
          }
          if (rc > 0) {
            doneFiles.push(names[idx]);
          } else {
            Logger.w(TAG, `超分版写入失败，跳过：${names[idx]}`);
          }
        } else {
          Logger.w(TAG, '系统保存框只返回了一个位置，跳过超分版的另存文件');
        }
      }
      Export.prog.phase = ExportPhase.DONE;
      Export.prog.step = Export.prog.total;
      Export.prog.files = doneFiles.join('、');
      Export.prog.label = doneFiles.length > 0 ? '导出完成' : '没有写出文件';
      Export.bump();
      Logger.i(TAG, `导出完成：${doneFiles.join(' | ')}（${Export.prog.bytes} 字节）`);
    } catch (err) {
      Export.fail(`导出失败：${Logger.errText(err)}`);
    }
  }

  /** 叫系统保存框；返回用户选定的 URI 列表（空 = 取消） */
  private static async ask(ctx: common.UIAbilityContext, names: Array<string>): Promise<Array<string>> {
    const vp: picker.DocumentViewPicker = new picker.DocumentViewPicker(ctx);
    const opts: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
    opts.newFileNames = names;
    try {
      const uris: Array<string> = await vp.save(opts);
      Logger.i(TAG, `保存位置：${uris.length} 个（请求 ${names.length} 个）`);
      return uris;
    } catch (err) {
      if (names.length <= 1) {
        throw err as Error;
      }
      // 少数 ROM 的保存框不吃"一次多个文件名"：退化为只保存主文件，
      // 超分版另外再问一次也不过是少见的边角情况，不能因此整个导出失败。
      Logger.w(TAG, `多文件保存失败，退化为单文件：${Logger.errText(err as ESObject)}`);
      const one: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
      one.newFileNames = [names[0]];
      const uris: Array<string> = await vp.save(one);
      Logger.i(TAG, `保存位置（单文件）：${uris.length} 个`);
      return uris;
    }
  }

  /**
   * 写一个文件。
   * @returns 1 = 成功，0 = 失败，-1 = 用户取消
   */
  private static async write(src: ExportSource, fmt: number, uri: string): Promise<number> {
    let f: fileIo.File | undefined = undefined;
    try {
      f = fileIo.openSync(uri,
        fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    } catch (err) {
      Logger.w(TAG, `打开目标失败 ${uri}：${Logger.errText(err as ESObject)}`);
      return 0;
    }
    try {
      if (fmt === ExportFormat.PDF) {
        return await Export.writePdf(src, f.fd);
      }
      if (fmt === ExportFormat.EPUB) {
        return Export.writeEpub(src, f.fd);
      }
      return Export.writeCbz(src, f.fd);
    } catch (err) {
      Logger.w(TAG, `写文件异常：${Logger.errText(err as ESObject)}`);
      return 0;
    } finally {
      try {
        fileIo.closeSync(f);
      } catch (e) {
        // 忽略
      }
    }
  }

  // ---------------------------------------------------------------- CBZ

  private static writeCbz(src: ExportSource, fd: number): number {
    const zw: ZipWriter = new ZipWriter(fd);
    let n: number = 0;
    for (let c = 0; c < src.chapters.length; c++) {
      const ch: ExportChapter = src.chapters[c];
      for (let i = 0; i < ch.pages; i++) {
        if (Export.cancelFlag) {
          return -1;
        }
        const p: string = `${ch.dir}/${i}.jpg`;
        if (Export.readable(p)) {
          n++;
          const ext: string = ImageSniff.kindOf(p);
          if (!zw.addFile(`${Export.pad4(n)}.${ext}`, p)) {
            return 0;
          }
        }
        Export.tick(`${ch.name} · 第 ${i + 1}/${ch.pages} 页`);
      }
    }
    if (n === 0) {
      Logger.w(TAG, 'CBZ：一页可用图片都没有');
      return 0;
    }
    const ok: boolean = zw.finish();
    Export.prog.bytes += zw.bytesWritten();
    return ok ? 1 : 0;
  }

  // ---------------------------------------------------------------- EPUB

  private static writeEpub(src: ExportSource, fd: number): number {
    const paths: Array<string> = [];
    const exts: Array<string> = [];
    const chapterAt: Array<number> = [];
    for (let c = 0; c < src.chapters.length; c++) {
      const ch: ExportChapter = src.chapters[c];
      chapterAt.push(paths.length);
      for (let i = 0; i < ch.pages; i++) {
        const p: string = `${ch.dir}/${i}.jpg`;
        if (Export.readable(p)) {
          paths.push(p);
          exts.push(ImageSniff.kindOf(p));
        }
      }
    }
    if (paths.length === 0) {
      Logger.w(TAG, 'EPUB：一页可用图片都没有');
      return 0;
    }
    const n: number = paths.length;
    const title: string = Export.xml(src.title);

    const cont: string = '<?xml version="1.0" encoding="UTF-8"?>\n'
      + '<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">\n'
      + '  <rootfiles>\n'
      + '    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>\n'
      + '  </rootfiles>\n</container>\n';

    const man: Array<string> = [];
    man.push('    <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>');
    for (let i = 0; i < n; i++) {
      const k: string = Export.pad4(i + 1);
      man.push(`    <item id="i${k}" href="images/${k}.${exts[i]}" media-type="${ImageSniff.mimeOf(exts[i])}"/>`);
      man.push(`    <item id="p${k}" href="text/p${k}.xhtml" media-type="application/xhtml+xml"/>`);
    }
    const spine: Array<string> = [];
    for (let i = 0; i < n; i++) {
      spine.push(`    <itemref idref="p${Export.pad4(i + 1)}"/>`);
    }
    const opf: string = '<?xml version="1.0" encoding="UTF-8"?>\n'
      + '<package xmlns="http://www.idpf.org/2007/opf" version="2.0" unique-identifier="bookid">\n'
      + '  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">\n'
      + `    <dc:title>${title}</dc:title>\n`
      + '    <dc:language>zh</dc:language>\n'
      + `    <dc:identifier id="bookid">${Export.uid()}</dc:identifier>\n`
      + '  </metadata>\n'
      + '  <manifest>\n'
      + `${man.join('\n')}\n`
      + '  </manifest>\n'
      + '  <spine toc="ncx">\n'
      + `${spine.join('\n')}\n`
      + '  </spine>\n'
      + '</package>\n';

    const nav: Array<string> = [];
    for (let c = 0; c < src.chapters.length; c++) {
      const at: number = chapterAt[c];
      if (at >= n) {
        continue;
      }
      const name: string = Export.xml(src.chapters[c].name);
      nav.push(`    <navPoint id="nav${c + 1}" playOrder="${nav.length + 1}">\n`
        + `      <navLabel><text>${name}</text></navLabel>\n`
        + `      <content src="text/p${Export.pad4(at + 1)}.xhtml"/>\n`
        + '    </navPoint>');
    }
    if (nav.length === 0) {
      nav.push(`    <navPoint id="nav1" playOrder="1">\n`
        + `      <navLabel><text>${title}</text></navLabel>\n`
        + '      <content src="text/p0001.xhtml"/>\n'
        + '    </navPoint>');
    }
    const ncx: string = '<?xml version="1.0" encoding="UTF-8"?>\n'
      + '<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">\n'
      + '  <head>\n'
      + `    <meta name="dtb:uid" content="${Export.uid()}"/>\n`
      + '    <meta name="dtb:depth" content="1"/>\n'
      + '    <meta name="dtb:totalPageCount" content="0"/>\n'
      + '    <meta name="dtb:maxPageNumber" content="0"/>\n'
      + '  </head>\n'
      + `  <docTitle><text>${title}</text></docTitle>\n`
      + '  <navMap>\n'
      + `${nav.join('\n')}\n`
      + '  </navMap>\n</ncx>\n';

    const zw: ZipWriter = new ZipWriter(fd);
    // ★ mimetype 必须是第一个条目（EPUB 规范），本写入器统一 store，天然满足"不压缩"
    if (!zw.addBytes('mimetype', Export.ascii('application/epub+zip'))) {
      return 0;
    }
    if (!zw.addBytes('META-INF/container.xml', Export.utf8(cont))) {
      return 0;
    }
    if (!zw.addBytes('OEBPS/content.opf', Export.utf8(opf))) {
      return 0;
    }
    if (!zw.addBytes('OEBPS/toc.ncx', Export.utf8(ncx))) {
      return 0;
    }
    for (let i = 0; i < n; i++) {
      if (Export.cancelFlag) {
        return -1;
      }
      const k: string = Export.pad4(i + 1);
      const html: string = '<?xml version="1.0" encoding="UTF-8"?>\n'
        + '<!DOCTYPE html>\n'
        + '<html xmlns="http://www.w3.org/1999/xhtml" xml:lang="zh">\n'
        + `<head><meta charset="utf-8"/><title>${Export.xml(src.title)} ${i + 1}</title>\n`
        + '<style type="text/css">@page{margin:0}html,body{margin:0;padding:0;}'
        + 'div{text-align:center;}img{max-width:100%;}</style></head>\n'
        + `<body><div><img src="../images/${k}.${exts[i]}" alt="第 ${i + 1} 页"/></div></body>\n`
        + '</html>\n';
      if (!zw.addBytes(`OEBPS/text/p${k}.xhtml`, Export.utf8(html))) {
        return 0;
      }
      if (!zw.addFile(`OEBPS/images/${k}.${exts[i]}`, paths[i])) {
        return 0;
      }
      Export.tick(`打包第 ${i + 1}/${n} 页`);
    }
    // 缺文件的页也要占进度（否则进度条永远差一截）
    Export.tickBy(src.pages - n);
    const ok: boolean = zw.finish();
    Export.prog.bytes += zw.bytesWritten();
    return ok ? 1 : 0;
  }

  // ---------------------------------------------------------------- PDF

  private static async writePdf(src: ExportSource, fd: number): Promise<number> {
    const paths: Array<string> = [];
    for (let c = 0; c < src.chapters.length; c++) {
      const ch: ExportChapter = src.chapters[c];
      for (let i = 0; i < ch.pages; i++) {
        const p: string = `${ch.dir}/${i}.jpg`;
        if (Export.readable(p)) {
          paths.push(p);
        }
      }
    }
    if (paths.length === 0) {
      Logger.w(TAG, 'PDF：一页可用图片都没有');
      return 0;
    }
    const pw: PdfWriter = new PdfWriter(fd);
    if (!pw.begin(paths.length)) {
      return 0;
    }
    try {
      Export.packer = image.createImagePacker();
    } catch (err) {
      Logger.w(TAG, `创建 ImagePacker 失败：${Logger.errText(err as ESObject)}`);
      Export.packer = undefined;
    }
    try {
      for (let i = 0; i < paths.length; i++) {
        if (Export.cancelFlag) {
          return -1;
        }
        const img: ExportImage | undefined = await Export.jpegOf(paths[i]);
        if (img !== undefined && img.w > 0 && img.h > 0) {
          // 页面尺寸取像素的一半（约 144dpi）：扫描图 1500px 高 → 750pt，
          // 与 A4 观感接近，又不会因为"1px = 1pt"变成一面墙那么大。
          if (!pw.page(i, img.data, img.w, img.h, img.w * 0.5, img.h * 0.5, img.cs)) {
            return 0;
          }
        } else {
          Logger.w(TAG, `第 ${i + 1} 页取不到图片，写成白页：${paths[i]}`);
          if (!pw.page(i, undefined, 0, 0, 595, 842, '/DeviceRGB')) {
            return 0;
          }
        }
        Export.tick(`排版第 ${i + 1}/${paths.length} 页`);
      }
      // 缺文件的页占掉剩余进度
      Export.tickBy(src.pages - paths.length);
      const ok: boolean = pw.finish();
      Export.prog.bytes += pw.bytesWritten();
      return ok ? 1 : 0;
    } finally {
      if (Export.packer !== undefined) {
        Export.packer.release();
        Export.packer = undefined;
      }
    }
  }

  /** 取一页的 JPEG 码流（JPEG 原样用；WebP/PNG 先解码再编码成 JPEG） */
  private static async jpegOf(path: string): Promise<ExportImage | undefined> {
    const kind: string = ImageSniff.kindOf(path);
    if (kind === 'jpg') {
      const data: Uint8Array | undefined = Export.readAll(path);
      if (data === undefined) {
        return undefined;
      }
      const img: ExportImage = new ExportImage();
      img.data = data;
      const meta: JpegMeta | undefined = JpegMeta.parse(data);
      if (meta !== undefined) {
        img.w = meta.w;
        img.h = meta.h;
        img.cs = JpegMeta.colorSpace(meta.components);
        return img;
      }
      const dim: Array<number> | undefined = Export.dims(path);
      if (dim === undefined) {
        return undefined;
      }
      img.w = dim[0];
      img.h = dim[1];
      return img;
    }
    const dim: Array<number> | undefined = Export.dims(path);
    if (dim === undefined) {
      return undefined;
    }
    const packer: image.ImagePacker | undefined = Export.packer;
    if (packer === undefined) {
      return undefined;
    }
    let src: image.ImageSource | undefined = undefined;
    try {
      src = image.createImageSource(path);
      if (src === undefined) {
        return undefined;
      }
      const opt: image.PackingOption = { format: 'image/jpeg', quality: 92 };
      const buf: ArrayBuffer = await packer.packToData(src, opt);
      const img: ExportImage = new ExportImage();
      img.data = new Uint8Array(buf);
      img.w = dim[0];
      img.h = dim[1];
      return img;
    } catch (err) {
      Logger.w(TAG, `转码失败 ${path}：${Logger.errText(err as ESObject)}`);
      return undefined;
    } finally {
      if (src !== undefined) {
        src.release();
      }
    }
  }

  // ---------------------------------------------------------------- 任务规划

  private static planBase(group: DownloadGroup): ExportSource | undefined {
    const ok: Array<DownloadRecord> = [];
    for (let i = 0; i < group.items.length; i++) {
      const r: DownloadRecord = group.items[i];
      if (r.status === Downloads.STATUS_DONE && r.total > 0 && r.done >= r.total) {
        ok.push(r);
      }
    }
    if (ok.length === 0) {
      return undefined;
    }
    const src: ExportSource = new ExportSource();
    src.title = group.comicName.length > 0 ? group.comicName : group.pathWord;
    src.base = Export.safeName(src.title);
    const sorted: Array<DownloadRecord> = Export.sortRecs(ok);
    for (let i = 0; i < sorted.length; i++) {
      const r: DownloadRecord = sorted[i];
      const ch: ExportChapter = new ExportChapter();
      ch.name = r.chapterName.length > 0 ? r.chapterName : `第 ${i + 1} 话`;
      ch.dir = Downloads.dirOfRecord(r);
      ch.pages = r.total;
      src.chapters.push(ch);
      src.pages += ch.pages;
    }
    return src;
  }

  private static planSr(pathWord: string, comicName: string, asExtra: boolean): ExportSource | undefined {
    const items: Array<DownloadRecord> = SrLibrary.itemsOf(pathWord);
    if (items.length === 0) {
      return undefined;
    }
    const src: ExportSource = new ExportSource();
    src.sr = true;
    const name: string = comicName.length > 0 ? comicName : pathWord;
    src.title = asExtra ? `${name}（超分）` : name;
    src.base = Export.safeName(comicName.length > 0 ? comicName : pathWord) + (asExtra ? '_sr' : '');
    const sorted: Array<DownloadRecord> = Export.sortRecs(items);
    for (let i = 0; i < sorted.length; i++) {
      const r: DownloadRecord = sorted[i];
      const ch: ExportChapter = new ExportChapter();
      ch.name = r.chapterName.length > 0 ? r.chapterName : `第 ${i + 1} 话`;
      ch.dir = `${SrLibrary.rootDir()}/${pathWord}/${r.chapterUuid}`;
      ch.pages = r.total;
      if (ch.pages <= 0) {
        continue;
      }
      src.chapters.push(ch);
      src.pages += ch.pages;
    }
    return src.chapters.length > 0 ? src : undefined;
  }

  /**
   * 章节排序。
   *
   * 下载记录里带了 `order`（入队时章节表里的下标）就按它排 —— 这是唯一
   * "与站点章节表一致"的可靠依据；老记录没有 `order`（1.2.1 之前下的）
   * 退化为**章节名的自然序**（`第2话` 排在 `第10话` 前面），总比乱序好。
   */
  private static sortRecs(items: Array<DownloadRecord>): Array<DownloadRecord> {
    const out: Array<DownloadRecord> = items.slice();
    let all: boolean = true;
    for (let i = 0; i < out.length; i++) {
      if (out[i].order < 0) {
        all = false;
        break;
      }
    }
    if (all) {
      out.sort((a: DownloadRecord, b: DownloadRecord) => a.order - b.order);
      return out;
    }
    out.sort((a: DownloadRecord, b: DownloadRecord) => Export.natCmp(a.chapterName, b.chapterName));
    return out;
  }

  /** 自然序比较：数字段按数值比（"第2话" < "第10话"） */
  private static natCmp(a: string, b: string): number {
    let i: number = 0;
    let j: number = 0;
    while (i < a.length && j < b.length) {
      const ca: number = a.charCodeAt(i);
      const cb: number = b.charCodeAt(j);
      const da: boolean = ca >= 48 && ca <= 57;
      const db: boolean = cb >= 48 && cb <= 57;
      if (da && db) {
        let na: number = 0;
        let nb: number = 0;
        while (i < a.length && a.charCodeAt(i) >= 48 && a.charCodeAt(i) <= 57) {
          na = na * 10 + (a.charCodeAt(i) - 48);
          i++;
        }
        while (j < b.length && b.charCodeAt(j) >= 48 && b.charCodeAt(j) <= 57) {
          nb = nb * 10 + (b.charCodeAt(j) - 48);
          j++;
        }
        if (na !== nb) {
          return na - nb;
        }
      } else {
        if (ca !== cb) {
          return ca - cb;
        }
        i++;
        j++;
      }
    }
    return (a.length - i) - (b.length - j);
  }

  // ---------------------------------------------------------------- 小工具

  private static fail(msg: string): void {
    Export.prog.phase = ExportPhase.FAILED;
    Export.prog.err = msg;
    Export.prog.label = msg;
    Export.bump();
    Logger.w(TAG, msg);
  }

  private static tick(label: string): void {
    Export.prog.step++;
    Export.prog.label = label;
    // 节流：一本 2000 页的漫画逐页刷 UI 会把主线程刷满；
    // 120ms 一次既够顺，又不至于把导出本身拖慢（收尾的 DONE 一定会刷一次）。
    const now: number = Date.now();
    if (now - Export.lastBump >= 120) {
      Export.lastBump = now;
      Export.bump();
    }
  }

  /** 一次补 N 格进度（缺文件的页 / 已处理完的收尾） */
  private static tickBy(n: number): void {
    if (n <= 0) {
      return;
    }
    Export.prog.step += n;
    Export.bump();
  }

  private static bump(): void {
    Export.version++;
    AppStorage.setOrCreate<number>(Export.APP_KEY, Export.version);
  }

  private static readable(path: string): boolean {
    try {
      return fileIo.accessSync(path) && fileIo.statSync(path).size > 0;
    } catch (err) {
      return false;
    }
  }

  private static readAll(path: string): Uint8Array | undefined {
    let f: fileIo.File | undefined = undefined;
    try {
      const size: number = fileIo.statSync(path).size;
      if (size <= 0) {
        return undefined;
      }
      f = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
      const buf: ArrayBuffer = new ArrayBuffer(size);
      // 缓冲就是按文件大小开的：一次读完即可（不改 offset，避免踩到
      // `fileIo.ReadOptions` 在部分 SDK 版本上不导出导致的编译错误）
      const n: number = fileIo.readSync(f.fd, buf);
      if (n <= 0) {
        return undefined;
      }
      return new Uint8Array(n === size ? buf : buf.slice(0, n));
    } catch (err) {
      Logger.w(TAG, `读文件失败 ${path}：${Logger.errText(err as ESObject)}`);
      return undefined;
    } finally {
      if (f !== undefined) {
        try {
          fileIo.closeSync(f);
        } catch (e) {
          // 忽略
        }
      }
    }
  }

  /** 只取尺寸（不解码整图） */
  private static dims(path: string): Array<number> | undefined {
    let src: image.ImageSource | undefined = undefined;
    try {
      src = image.createImageSource(path);
      if (src === undefined) {
        return undefined;
      }
      const info: image.ImageInfo = src.getImageInfoSync();
      const out: Array<number> = [info.size.width, info.size.height];
      return out[0] > 0 && out[1] > 0 ? out : undefined;
    } catch (err) {
      return undefined;
    } finally {
      if (src !== undefined) {
        src.release();
      }
    }
  }

  private static pad4(n: number): string {
    let s: string = `${n}`;
    while (s.length < 4) {
      s = `0${s}`;
    }
    return s;
  }

  /** 文件名主干：去掉路径分隔符与 Windows/HarmonyOS 都不接受的控制字符 */
  private static safeName(s: string): string {
    let out: string = '';
    for (let i = 0; i < s.length && i < 60; i++) {
      const c: string = s.charAt(i);
      const code: number = s.charCodeAt(i);
      if (code < 32 || c === '\\' || c === '/' || c === ':' || c === '*'
        || c === '?' || c === '"' || c === '<' || c === '>' || c === '|') {
        out += '_';
      } else {
        out += c;
      }
    }
    out = out.trim();
    return out.length > 0 ? out : 'comic';
  }

  private static xml(s: string): string {
    let out: string = '';
    for (let i = 0; i < s.length; i++) {
      const c: string = s.charAt(i);
      if (c === '&') {
        out += '&amp;';
      } else if (c === '<') {
        out += '&lt;';
      } else if (c === '>') {
        out += '&gt;';
      } else if (c === '"') {
        out += '&quot;';
      } else if (c === '\'') {
        out += '&apos;';
      } else {
        out += c;
      }
    }
    return out;
  }

  private static ascii(s: string): Uint8Array {
    const out: Uint8Array = new Uint8Array(s.length);
    for (let i = 0; i < s.length; i++) {
      out[i] = s.charCodeAt(i) & 0xFF;
    }
    return out;
  }

  private static utf8(s: string): Uint8Array {
    const buf: Array<number> = [];
    for (let i = 0; i < s.length; i++) {
      const c: number = s.charCodeAt(i);
      if (c < 0x80) {
        buf.push(c);
      } else if (c < 0x800) {
        buf.push(0xC0 | (c >> 6));
        buf.push(0x80 | (c & 0x3F));
      } else {
        buf.push(0xE0 | (c >> 12));
        buf.push(0x80 | ((c >> 6) & 0x3F));
        buf.push(0x80 | (c & 0x3F));
      }
    }
    const out: Uint8Array = new Uint8Array(buf.length);
    for (let i = 0; i < buf.length; i++) {
      out[i] = buf[i];
    }
    return out;
  }

  /** EPUB 的书籍标识（只在一次导出内唯一即可） */
  private static uid(): string {
    const t: number = Date.now();
    return `urn:uuid:cmh-${t}-${Export.version}`;
  }
}
