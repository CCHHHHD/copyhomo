import { fileIo } from '@kit.CoreFileKit';
import { Logger } from '../common/Logger';

const TAG: string = 'Archive';
/** 分块读写的块大小（导出大文件时内存只占这一块） */
const CHUNK: number = 128 * 1024;

/**
 * 导出用的底层装箱工具：ZIP（CBZ / EPUB）与 PDF。
 *
 * ## 为什么自己写，而不是找系统能力
 *
 * - **ZIP**：`@ohos.zlib.compressFile()` 只吃"一个文件/一个目录"，且目录会带一层
 *   根目录进去 —— CBZ/EPUB 都要求图片在包内按顺序平铺，`mimetype` 还必须是
 *   **第一个且不压缩**的条目（EPUB 规范硬要求），现成接口做不到。
 * - **PDF**：本机 SDK（API 26）里没有 `@kit.PDFKit`，没有可用的 PDF 生成能力。
 *   漫画 PDF 的页面结构极简（一页一张 JPEG），直接写对象表比引依赖更可控。
 *
 * 两者都是**流式写**：边读边写，内存占用只有一个分块缓冲；不把整本漫画读进内存
 * （几百页的漫画轻松上 G，全读进内存必然 OOM）。
 */

// ---------------------------------------------------------------- 字节工具

export class Bin {
  static put16(b: Uint8Array, off: number, v: number): void {
    b[off] = v & 0xFF;
    b[off + 1] = (v >> 8) & 0xFF;
  }

  static put32(b: Uint8Array, off: number, v: number): void {
    b[off] = v & 0xFF;
    b[off + 1] = (v >> 8) & 0xFF;
    b[off + 2] = (v >> 16) & 0xFF;
    b[off + 3] = (v >>> 24) & 0xFF;
  }

  static ascii(s: string): Uint8Array {
    const out: Uint8Array = new Uint8Array(s.length);
    for (let i = 0; i < s.length; i++) {
      out[i] = s.charCodeAt(i) & 0xFF;
    }
    return out;
  }

  /** UTF-8 编码（ZIP 条目名 / XHTML 正文都要用；中文书名不能按 latin-1 写） */
  static utf8(s: string): Uint8Array {
    const buf: Array<number> = [];
    for (let i = 0; i < s.length; i++) {
      const c: number = s.charCodeAt(i);
      if (c < 0x80) {
        buf.push(c);
      } else if (c < 0x800) {
        buf.push(0xC0 | (c >> 6));
        buf.push(0x80 | (c & 0x3F));
      } else if (c >= 0xD800 && c <= 0xDBFF && i + 1 < s.length) {
        const c2: number = s.charCodeAt(i + 1);
        if (c2 >= 0xDC00 && c2 <= 0xDFFF) {
          const cp: number = 0x10000 + ((c - 0xD800) << 10) + (c2 - 0xDC00);
          buf.push(0xF0 | (cp >> 18));
          buf.push(0x80 | ((cp >> 12) & 0x3F));
          buf.push(0x80 | ((cp >> 6) & 0x3F));
          buf.push(0x80 | (cp & 0x3F));
          i++;
        } else {
          buf.push(0xEF);
          buf.push(0xBF);
          buf.push(0xBD);
        }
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

  static concat(a: Uint8Array, b: Uint8Array): Uint8Array {
    const out: Uint8Array = new Uint8Array(a.length + b.length);
    out.set(a, 0);
    out.set(b, a.length);
    return out;
  }
}

// ---------------------------------------------------------------- CRC32

class Crc {
  private static table: Array<number> = [];

  private static ensure(): void {
    if (Crc.table.length === 256) {
      return;
    }
    const t: Array<number> = [];
    for (let i = 0; i < 256; i++) {
      let c: number = i;
      for (let k = 0; k < 8; k++) {
        c = (c & 1) !== 0 ? (0xEDB88320 ^ (c >>> 1)) : (c >>> 1);
      }
      t.push(c >>> 0);
    }
    Crc.table = t;
  }

  /** 累进式 CRC（初值传 0xFFFFFFFF，结束时再取反） */
  static update(crc: number, data: Uint8Array, len: number): number {
    Crc.ensure();
    const t: Array<number> = Crc.table;
    let c: number = crc;
    for (let i = 0; i < len; i++) {
      c = t[(c ^ data[i]) & 0xFF] ^ (c >>> 8);
    }
    return c >>> 0;
  }

  static of(data: Uint8Array): number {
    return (Crc.update(0xFFFFFFFF, data, data.length) ^ 0xFFFFFFFF) >>> 0;
  }
}

// ---------------------------------------------------------------- ZIP

class ZipEntry {
  name: string = '';
  nameBytes: Uint8Array = new Uint8Array(0);
  crc: number = 0;
  size: number = 0;
  offset: number = 0;
}

/**
 * 最小可用的 ZIP 写入器（**只做 store，不做 deflate**）。
 *
 * 漫画图片（JPEG/WebP）本身已经是压缩格式，再 deflate 一遍既慢又几乎不减小体积；
 * 而 EPUB 规范恰好要求 `mimetype` 条目**不得压缩**。所以整包统一 store：
 * 结构简单、写入快、兼容性由中央目录（真实 CRC 与尺寸）保证。
 *
 * ★ CRC 必须算对：先**预读一遍**算 CRC、再写头 + 流式复制内容。
 *   不能靠 "先写头再回填" —— `fileIo.writeSync` 的 `offset` 是相对当前
 *   文件指针的，而 SDK 没有 `lseekSync`，回填会写错位置。
 *   预读的代价只是一次顺序读（图片都很小），换来的是任何解压器都能校验通过。
 */
export class ZipWriter {
  private fd: number = -1;
  private pos: number = 0;
  private time: number = 0;
  private date: number = 0;
  private entries: Array<ZipEntry> = [];
  private broken: boolean = false;

  constructor(fd: number) {
    this.fd = fd;
    this.stamp(new Date());
  }

  /** 写失败后所有调用都直接返回 false（不抛异常：导出失败的出口只有一个） */
  ok(): boolean {
    return !this.broken;
  }

  bytesWritten(): number {
    return this.pos;
  }

  addBytes(name: string, data: Uint8Array): boolean {
    if (this.broken) {
      return false;
    }
    const e: ZipEntry = new ZipEntry();
    e.name = name;
    e.nameBytes = Bin.utf8(name);
    e.crc = Crc.of(data);
    e.size = data.length;
    e.offset = this.pos;
    if (!this.writeHeader(e)) {
      return false;
    }
    if (!this.write(data)) {
      return false;
    }
    this.entries.push(e);
    return true;
  }

  /** 把一个本地文件原样塞进包里（流式；返回是否成功） */
  addFile(name: string, path: string): boolean {
    if (this.broken) {
      return false;
    }
    const e: ZipEntry = new ZipEntry();
    e.name = name;
    e.nameBytes = Bin.utf8(name);
    try {
      e.size = fileIo.statSync(path).size;
    } catch (err) {
      Logger.w(TAG, `读大小失败 ${path}：${Logger.errText(err as ESObject)}`);
      return false;
    }
    if (e.size <= 0) {
      return false;
    }
    e.crc = ZipWriter.crcOfFile(path, e.size);
    if (e.crc < 0) {
      return false;
    }
    e.offset = this.pos;
    if (!this.writeHeader(e)) {
      return false;
    }
    if (!this.copyFile(path)) {
      return false;
    }
    this.entries.push(e);
    return true;
  }

  /** 写中央目录 + EOCD（结束后这个 fd 就是完整的 zip） */
  finish(): boolean {
    if (this.broken) {
      return false;
    }
    const cdStart: number = this.pos;
    for (let i = 0; i < this.entries.length; i++) {
      const e: ZipEntry = this.entries[i];
      const n: number = e.nameBytes.length;
      const h: Uint8Array = new Uint8Array(46 + n);
      Bin.put32(h, 0, 0x02014B50);
      Bin.put16(h, 4, 20);
      Bin.put16(h, 6, 20);
      Bin.put16(h, 8, 0x0800);
      Bin.put16(h, 10, 0);
      Bin.put16(h, 12, this.time);
      Bin.put16(h, 14, this.date);
      Bin.put32(h, 16, e.crc);
      Bin.put32(h, 20, e.size);
      Bin.put32(h, 24, e.size);
      Bin.put16(h, 28, n);
      Bin.put16(h, 30, 0);
      Bin.put16(h, 32, 0);
      Bin.put16(h, 34, 0);
      Bin.put16(h, 36, 0);
      Bin.put32(h, 38, 0);
      Bin.put32(h, 42, e.offset);
      h.set(e.nameBytes, 46);
      if (!this.write(h)) {
        return false;
      }
    }
    const cdSize: number = this.pos - cdStart;
    const end: Uint8Array = new Uint8Array(22);
    Bin.put32(end, 0, 0x06054B50);
    Bin.put16(end, 4, 0);
    Bin.put16(end, 6, 0);
    Bin.put16(end, 8, this.entries.length);
    Bin.put16(end, 10, this.entries.length);
    Bin.put32(end, 12, cdSize);
    Bin.put32(end, 16, cdStart);
    Bin.put16(end, 20, 0);
    return this.write(end);
  }

  // ------------------------------------------------------------ 内部

  private writeHeader(e: ZipEntry): boolean {
    const n: number = e.nameBytes.length;
    const h: Uint8Array = new Uint8Array(30 + n);
    Bin.put32(h, 0, 0x04034B50);
    Bin.put16(h, 4, 20);
    Bin.put16(h, 6, 0x0800); // bit 11：文件名为 UTF-8
    Bin.put16(h, 8, 0); // store
    Bin.put16(h, 10, this.time);
    Bin.put16(h, 12, this.date);
    Bin.put32(h, 14, e.crc);
    Bin.put32(h, 18, e.size);
    Bin.put32(h, 22, e.size);
    Bin.put16(h, 26, n);
    Bin.put16(h, 28, 0);
    h.set(e.nameBytes, 30);
    return this.write(h);
  }

  private write(b: Uint8Array): boolean {
    if (this.broken) {
      return false;
    }
    try {
      fileIo.writeSync(this.fd, b.buffer as ArrayBuffer);
      this.pos += b.length;
      return true;
    } catch (err) {
      this.broken = true;
      Logger.w(TAG, `写失败（已写 ${this.pos} 字节）：${Logger.errText(err as ESObject)}`);
      return false;
    }
  }

  /** 流式复制：一次只读 CHUNK 字节 */
  private copyFile(path: string): boolean {
    let src: fileIo.File | undefined = undefined;
    let copied: number = 0;
    try {
      src = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
      const buf: ArrayBuffer = new ArrayBuffer(CHUNK);
      while (true) {
        const n: number = fileIo.readSync(src.fd, buf);
        if (n <= 0) {
          break;
        }
        const chunk: ArrayBuffer = n === CHUNK ? buf : buf.slice(0, n);
        fileIo.writeSync(this.fd, chunk);
        this.pos += n;
        copied += n;
      }
      return copied > 0;
    } catch (err) {
      this.broken = true;
      Logger.w(TAG, `复制失败 ${path}：${Logger.errText(err as ESObject)}`);
      return false;
    } finally {
      if (src !== undefined) {
        try {
          fileIo.closeSync(src);
        } catch (e) {
          // 忽略
        }
      }
    }
  }

  /** 预读算 CRC；失败返回 -1 */
  private static crcOfFile(path: string, size: number): number {
    let src: fileIo.File | undefined = undefined;
    try {
      src = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
      const buf: ArrayBuffer = new ArrayBuffer(CHUNK);
      const view: Uint8Array = new Uint8Array(buf);
      let crc: number = 0xFFFFFFFF;
      let read: number = 0;
      while (read < size) {
        const n: number = fileIo.readSync(src.fd, buf);
        if (n <= 0) {
          break;
        }
        crc = Crc.update(crc, view, n);
        read += n;
      }
      return (crc ^ 0xFFFFFFFF) >>> 0;
    } catch (err) {
      Logger.w(TAG, `算 CRC 失败 ${path}：${Logger.errText(err as ESObject)}`);
      return -1;
    } finally {
      if (src !== undefined) {
        try {
          fileIo.closeSync(src);
        } catch (e) {
          // 忽略
        }
      }
    }
  }

  private stamp(d: Date): void {
    const y: number = d.getFullYear();
    this.time = (d.getHours() << 11) | (d.getMinutes() << 5) | (Math.floor(d.getSeconds() / 2));
    this.date = ((y < 1980 ? 1980 : y) - 1980) << 9 | ((d.getMonth() + 1) << 5) | d.getDate();
  }
}

// ---------------------------------------------------------------- PDF

/**
 * 单页一张图的 PDF 写入器（PDF 1.4）。
 *
 * 对象编号按"列"分配（N = 页数）：
 * - `3 + i`        第 i 页的 Page
 * - `3 + N + i`    第 i 页的 Contents
 * - `3 + 2N + i`   第 i 页的 Image XObject
 *
 * ★ 为什么要先定死编号：`/Pages /Kids` 必须一次性列全所有 page 对象，
 *   所以**开局就得知道页数**；而某页图片读不出来时（文件损坏）那一页就不写
 *   Image 对象 —— 此时 xref 里对应条目写成**空闲条目**（类型 f），引用关系仍然自洽，
 *   阅读器只会把这一页当空白页，不会报"对象偏移非法"。
 *   图像一律以 `DCTDecode`（JPEG 原始码流）嵌入，不重新编码。
 */
export class PdfWriter {
  private fd: number = -1;
  private pos: number = 0;
  private offsets: Array<number> = [];
  private pages: number = 0;
  private broken: boolean = false;

  constructor(fd: number) {
    this.fd = fd;
  }

  ok(): boolean {
    return !this.broken;
  }

  bytesWritten(): number {
    return this.pos;
  }

  /** 写文件头并占好 Catalog / Pages 两个对象（Kids 需要预先知道页数） */
  begin(pageCount: number): boolean {
    this.pages = pageCount;
    this.offsets = [];
    const head: string = '%PDF-1.4\n%\u00E2\u00E3\u00CF\u00D3\n';
    if (!this.writeStr(head)) {
      return false;
    }
    this.startObj(1);
    if (!this.writeStr('<< /Type /Catalog /Pages 2 0 R >>\nendobj\n')) {
      return false;
    }
    this.startObj(2);
    const kids: Array<string> = [];
    for (let i = 0; i < pageCount; i++) {
      kids.push(`${3 + i} 0 R`);
    }
    const pages: string = `<< /Type /Pages /Count ${pageCount} /Kids [${kids.join(' ')}] >>\nendobj\n`;
    return this.writeStr(pages);
  }

  /**
   * 写一页。
   *
   * @param jpeg 已编码好的 JPEG 码流；undefined = 这一页读不出图，写成白页
   * @param pxW/pxH 图像像素尺寸
   * @param ptW/ptH 页面尺寸（pt）
   * @param colorSpace `/DeviceGray` | `/DeviceRGB` | `/DeviceCMYK`
   */
  page(index: number, jpeg: Uint8Array | undefined, pxW: number, pxH: number,
    ptW: number, ptH: number, colorSpace: string): boolean {
    if (this.broken) {
      return false;
    }
    const pageObj: number = 3 + index;
    const contObj: number = 3 + this.pages + index;
    const imgObj: number = 3 + this.pages * 2 + index;
    const w: string = PdfWriter.fmt(ptW);
    const h: string = PdfWriter.fmt(ptH);
    const hasImg: boolean = jpeg !== undefined && jpeg.length > 0;

    const res: string = hasImg ? ` /Resources << /XObject << /Im0 ${imgObj} 0 R >> >>` : '';
    this.startObj(pageObj);
    if (!this.writeStr(`<< /Type /Page /Parent 2 0 R /MediaBox [0 0 ${w} ${h}]`
      + `${res} /Contents ${contObj} 0 R >>\nendobj\n`)) {
      return false;
    }

    const content: string = hasImg
      ? `q\n${w} 0 0 ${h} 0 0 cm\n/Im0 Do\nQ\n`
      : `q\n1 1 1 rg\n0 0 ${w} ${h} re\nf\nQ\n`;
    const cb: Uint8Array = Bin.ascii(content);
    this.startObj(contObj);
    if (!this.writeStr(`<< /Length ${cb.length} >>\nstream\n`)) {
      return false;
    }
    if (!this.write(cb)) {
      return false;
    }
    if (!this.writeStr('\nendstream\nendobj\n')) {
      return false;
    }

    if (!hasImg) {
      return true;
    }
    const data: Uint8Array = jpeg as Uint8Array;
    this.startObj(imgObj);
    if (!this.writeStr(`<< /Type /XObject /Subtype /Image /Width ${pxW} /Height ${pxH}`
      + ` /ColorSpace ${colorSpace} /BitsPerComponent 8 /Filter /DCTDecode /Length ${data.length} >>\nstream\n`)) {
      return false;
    }
    if (!this.write(data)) {
      return false;
    }
    return this.writeStr('\nendstream\nendobj\n');
  }

  /** 写 xref + trailer（没写过的对象编号按空闲条目记） */
  finish(): boolean {
    if (this.broken) {
      return false;
    }
    const total: number = this.pages * 3 + 2;
    const xrefPos: number = this.pos;
    let out: string = `xref\n0 ${total + 1}\n0000000000 65535 f \n`;
    for (let i = 1; i <= total; i++) {
      const off: number = i < this.offsets.length ? this.offsets[i] : 0;
      out += off > 0 ? `${PdfWriter.pad10(off)} 00000 n \n` : '0000000000 65535 f \n';
    }
    out += `trailer\n<< /Size ${total + 1} /Root 1 0 R >>\nstartxref\n${xrefPos}\n%%EOF\n`;
    return this.writeStr(out);
  }

  // ------------------------------------------------------------ 内部

  private startObj(num: number): void {
    while (this.offsets.length <= num) {
      this.offsets.push(0);
    }
    this.offsets[num] = this.pos;
    this.writeStr(`${num} 0 obj\n`);
  }

  private writeStr(s: string): boolean {
    return this.write(Bin.utf8(s));
  }

  private write(b: Uint8Array): boolean {
    if (this.broken) {
      return false;
    }
    try {
      fileIo.writeSync(this.fd, b.buffer as ArrayBuffer);
      this.pos += b.length;
      return true;
    } catch (err) {
      this.broken = true;
      Logger.w(TAG, `PDF 写失败（已写 ${this.pos} 字节）：${Logger.errText(err as ESObject)}`);
      return false;
    }
  }

  private static pad10(n: number): string {
    let s: string = `${n}`;
    while (s.length < 10) {
      s = `0${s}`;
    }
    return s;
  }

  private static fmt(n: number): string {
    return `${Math.round(n * 100) / 100}`;
  }
}

// ---------------------------------------------------------------- 图片嗅探

/**
 * 按文件头判断图片类型 —— 下载目录里的文件**统统叫 `N.jpg`**，
 * 而站点实际给的常常是 WebP（`…jpg.h1500x.webp`）。名字不可信，只能看魔数。
 */
export class ImageSniff {
  static kindOf(path: string): string {
    let f: fileIo.File | undefined = undefined;
    try {
      f = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
      const buf: ArrayBuffer = new ArrayBuffer(16);
      const n: number = fileIo.readSync(f.fd, buf);
      const b: Uint8Array = new Uint8Array(buf);
      if (n >= 3 && b[0] === 0xFF && b[1] === 0xD8 && b[2] === 0xFF) {
        return 'jpg';
      }
      if (n >= 8 && b[0] === 0x89 && b[1] === 0x50 && b[2] === 0x4E && b[3] === 0x47) {
        return 'png';
      }
      if (n >= 12 && b[0] === 0x52 && b[1] === 0x49 && b[2] === 0x46 && b[3] === 0x46
        && b[8] === 0x57 && b[9] === 0x45 && b[10] === 0x42 && b[11] === 0x50) {
        return 'webp';
      }
      if (n >= 6 && b[0] === 0x47 && b[1] === 0x49 && b[2] === 0x46) {
        return 'gif';
      }
      if (n >= 2 && b[0] === 0x42 && b[1] === 0x4D) {
        return 'bmp';
      }
      if (n >= 12 && b[4] === 0x66 && b[5] === 0x74 && b[6] === 0x79 && b[7] === 0x70) {
        return 'heic';
      }
      return 'jpg';
    } catch (err) {
      return 'jpg';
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

  static mimeOf(kind: string): string {
    if (kind === 'png') {
      return 'image/png';
    }
    if (kind === 'webp') {
      return 'image/webp';
    }
    if (kind === 'gif') {
      return 'image/gif';
    }
    if (kind === 'bmp') {
      return 'image/bmp';
    }
    if (kind === 'heic') {
      return 'image/heic';
    }
    return 'image/jpeg';
  }
}

/**
 * JPEG 头信息解析（尺寸 + 通道数）。
 *
 * 从 SOF 段里取宽高与分量数：PDF 里 `ColorSpace` 必须和码流一致 ——
 * 灰度图写 `DeviceGray`、彩色写 `DeviceRGB`，写错会在部分阅读器上整页变色。
 * 比走 `ImageSource.getImageInfoSync()` 快得多（不解码，只看几十个字节）。
 */
export class JpegMeta {
  w: number = 0;
  h: number = 0;
  components: number = 3;

  static parse(b: Uint8Array): JpegMeta | undefined {
    if (b.length < 4 || b[0] !== 0xFF || b[1] !== 0xD8) {
      return undefined;
    }
    let i: number = 2;
    while (i + 3 < b.length) {
      if (b[i] !== 0xFF) {
        i++;
        continue;
      }
      const m: number = b[i + 1];
      if (m === 0xD8 || m === 0x01 || (m >= 0xD0 && m <= 0xD7)) {
        i += 2;
        continue;
      }
      if (m === 0xD9 || m === 0xDA) {
        return undefined; // 到 SOS 还没见到 SOF：不是可用的基线/渐进流
      }
      const len: number = (b[i + 2] << 8) | b[i + 3];
      if (len < 2) {
        return undefined;
      }
      const isSof: boolean = (m >= 0xC0 && m <= 0xCF) && m !== 0xC4 && m !== 0xC8 && m !== 0xCC;
      if (isSof && i + 9 < b.length) {
        const meta: JpegMeta = new JpegMeta();
        meta.h = (b[i + 5] << 8) | b[i + 6];
        meta.w = (b[i + 7] << 8) | b[i + 8];
        meta.components = b[i + 9];
        return meta.w > 0 && meta.h > 0 ? meta : undefined;
      }
      i += 2 + len;
    }
    return undefined;
  }

  static colorSpace(components: number): string {
    if (components === 1) {
      return '/DeviceGray';
    }
    if (components === 4) {
      return '/DeviceCMYK';
    }
    return '/DeviceRGB';
  }
}
