import { common } from '@kit.AbilityKit';
import { fileIo, fileUri } from '@kit.CoreFileKit';
import { image } from '@kit.ImageKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { Http, HttpResult } from '../common/Http';
import { Logger } from '../common/Logger';

const TAG: string = 'Album';

/** 保存结果（面相用户的文案 + 是否成功） */
export class AlbumResult {
  ok: boolean = false;
  /** 用户取消保存时也是 false，但文案不同 */
  cancelled: boolean = false;
  text: string = '';
}

/**
 * 保存漫画页到系统相册。
 *
 * ## 为什么不用"写媒体库"那条路
 *
 * `MediaAssetChangeRequest` + `createAsset` 需要 `ohos.permission.WRITE_IMAGEVIDEO`，
 * 那是 **system_grant / 受限权限**，普通应用申请不到。可用的正道是
 * `showAssetsCreationDialog`：由系统弹一次"是否允许保存"的确认框，
 * 用户同意后返回一个**已授权的目标 uri**，应用再往里写字节 —— 不申请任何权限。
 *
 * ## 源文件从哪来
 *
 * - 离线阅读：页面地址本来就是 `file://…`，直接用沙箱路径；
 * - 在线阅读：`Image` 是系统加载器直接取 URL 显示的，本地并没有文件 ——
 *   这里用 `Http.download` 落到缓存目录（与下载队列同一套代理/超时配置）。
 *
 * ## 双页合并
 *
 * 两页按像素横向拼起来（高度取两者的较大值，较矮的一页垂直居中、底色白）。
 * 解码统一用 `RGBA_8888`，直接按行拷像素 —— 不走 Canvas，省一个渲染上下文，
 * 也不会因为设备不支持离屏画布而失败。
 */
export class Album {
  /** 单次拷贝的块大小 */
  private static readonly CHUNK: number = 64 * 1024;

  /**
   * 保存。
   *
   * @param urls 要保存的页面地址（`file://` 或 http(s)），双页合并时取前两个
   * @param baseName 相册里的文件名（不含扩展名）
   * @param merge true = 把前两页横向合并成一张
   */
  static async save(ctx: common.UIAbilityContext, urls: Array<string>,
    baseName: string, merge: boolean): Promise<AlbumResult> {
    const out: AlbumResult = new AlbumResult();
    if (urls.length === 0) {
      out.text = '没有可保存的页面';
      return out;
    }
    const dir: string = `${ctx.cacheDir}/album`;
    Album.ensureDir(dir);
    const made: Array<string> = [];
    try {
      // 1) 取本地文件
      const locals: Array<string> = [];
      const want: number = merge && urls.length >= 2 ? 2 : 1;
      for (let i = 0; i < want; i++) {
        const p: string | undefined = await Album.localOf(urls[i], `${dir}/src_${i}.jpg`, made);
        if (p === undefined) {
          out.text = '页面还没下载好，等图显示出来再保存';
          return out;
        }
        locals.push(p);
      }

      // 记一笔源图规格：用户反馈"存下来比原图糊"时，靠它判断到底是**抓的是低清版**
      // 还是**保存环节降质**（单页保存是字节级拷贝，理论上零损失）。
      if (Logger.isEnabled()) {
        Album.logSpec(locals[0]);
      }

      // 2) 合并（可选）
      let target: string = locals[0];
      if (merge && locals.length >= 2) {        const merged: string = `${dir}/merged.jpg`;
        const ok: boolean = await Album.compose(locals[0], locals[1], merged);
        if (!ok) {
          out.text = '两页合并失败，可以试试只保存单页';
          return out;
        }
        made.push(merged);
        target = merged;
      }

      // 3) 走系统确认框 + 写目标 uri
      const saved: boolean = await Album.writeToAlbum(ctx, target, baseName, Album.extOf(target));
      if (!saved) {
        out.cancelled = true;
        out.text = '已取消保存';
        return out;
      }
      out.ok = true;
      out.text = merge ? '两页已合并保存到相册' : '已保存到相册';
      Logger.i(TAG, `保存成功：${baseName}（合并=${merge}）`);
      return out;
    } catch (err) {
      Logger.w(TAG, `保存失败：${Logger.errText(err as ESObject)}`);
      out.text = '保存失败，请稍后再试';
      return out;
    } finally {
      for (let i = 0; i < made.length; i++) {
        Album.unlink(made[i]);
      }
    }
  }

  // ---------------------------------------------------------------- 源文件

  /** 拿到页面的本地绝对路径（在线地址先下载到缓存） */
  private static async localOf(url: string, cachePath: string,
    made: Array<string>): Promise<string | undefined> {
    if (url.length === 0) {
      return undefined;
    }
    if (url.startsWith('file://')) {
      const p: string = url.substring(7);
      try {
        if (fileIo.accessSync(p) && fileIo.statSync(p).size > 0) {
          return p;
        }
      } catch (err) {
        return undefined;
      }
      return undefined;
    }
    const r: HttpResult = await Http.download(url, cachePath);
    if (!r.ok) {
      Logger.w(TAG, `页面下载失败：${r.err}`);
      return undefined;
    }
    made.push(cachePath);
    return cachePath;
  }

  // ---------------------------------------------------------------- 合并

  /** 日志用：源图分辨率 + 体积 + 真实格式（判断"糊"是抓的时候就糊，还是保存时降的） */
  private static logSpec(path: string): void {
    let src: image.ImageSource | undefined = undefined;
    try {
      const size: number = fileIo.statSync(path).size;
      src = image.createImageSource(path);
      if (src === undefined) {
        Logger.i(TAG, `保存源图：${size} 字节（读不出分辨率）`);
        return;
      }
      const info: image.ImageInfo = src.getImageInfoSync();
      Logger.i(TAG, `保存源图：${info.size.width}x${info.size.height}`
        + ` ${size} 字节 ${Album.extOf(path)}`);
    } catch (err) {
      Logger.w(TAG, `读源图规格失败：${Logger.errText(err as ESObject)}`);
    } finally {
      if (src !== undefined) {
        src.release();
      }
    }
  }

  /**
   * 横向合并两张图 → 写到一个 JPEG 文件。
   *
   * 行跨距（`getBytesNumberPerRow`）可能与 `宽 × 4` 不等（解码器对齐），
   * 所以**按行拷贝**而不是整块 copy；目标缓冲区的跨距固定写成 `W × 4`。
   */
  private static async compose(aPath: string, bPath: string, outPath: string): Promise<boolean> {
    let ia: image.ImageSource | undefined = undefined;
    let ib: image.ImageSource | undefined = undefined;
    let pa: image.PixelMap | undefined = undefined;
    let pb: image.PixelMap | undefined = undefined;
    let outPm: image.PixelMap | undefined = undefined;
    let packer: image.ImagePacker | undefined = undefined;
    try {
      ia = image.createImageSource(aPath);
      ib = image.createImageSource(bPath);
      if (ia === undefined || ib === undefined) {
        return false;
      }
      const opt: image.DecodingOptions = {
        desiredPixelFormat: image.PixelMapFormat.RGBA_8888
      } as image.DecodingOptions;
      pa = await ia.createPixelMap(opt);
      pb = await ib.createPixelMap(opt);
      const infoA: image.ImageInfo = await pa.getImageInfo();
      const infoB: image.ImageInfo = await pb.getImageInfo();
      const rowA: number = pa.getBytesNumberPerRow();
      const rowB: number = pb.getBytesNumberPerRow();
      const wA: number = infoA.size.width;
      const wB: number = infoB.size.width;
      const hA: number = infoA.size.height;
      const hB: number = infoB.size.height;
      if (wA <= 0 || wB <= 0 || hA <= 0 || hB <= 0) {
        return false;
      }
      const W: number = wA + wB;
      const H: number = hA > hB ? hA : hB;

      const bufA: ArrayBuffer = new ArrayBuffer(pa.getPixelBytesNumber());
      await pa.readPixelsToBuffer(bufA);
      const bufB: ArrayBuffer = new ArrayBuffer(pb.getPixelBytesNumber());
      await pb.readPixelsToBuffer(bufB);
      const srcA: Uint8Array = new Uint8Array(bufA);
      const srcB: Uint8Array = new Uint8Array(bufB);

      const dstBuf: ArrayBuffer = new ArrayBuffer(W * H * 4);
      const dst: Uint8Array = new Uint8Array(dstBuf);
      // 底色白：两页高度不等时，短的上下留白是纸白而不是黑边
      dst.fill(255);

      Album.blit(srcA, rowA, hA, dst, W * 4, 0, Math.floor((H - hA) / 2));
      Album.blit(srcB, rowB, hB, dst, W * 4, wA, Math.floor((H - hB) / 2));

      const initOpt: image.InitializationOptions = {
        size: { width: W, height: H },
        srcPixelFormat: image.PixelMapFormat.RGBA_8888,
        pixelFormat: image.PixelMapFormat.RGBA_8888,
        editable: false,
        alphaType: image.AlphaType.OPAQUE
      } as image.InitializationOptions;
      outPm = await image.createPixelMap(dstBuf, initOpt);

      packer = image.createImagePacker();
      const pOpt: image.PackingOption = { format: 'image/jpeg', quality: 96 } as image.PackingOption;
      const jpg: ArrayBuffer = await packer.packToData(outPm, pOpt);
      const f: fileIo.File = await fileIo.open(outPath,
        fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      try {
        await fileIo.write(f.fd, jpg);
      } finally {
        await fileIo.close(f);
      }
      Logger.i(TAG, `双页合并：${wA}x${hA} + ${wB}x${hB} → ${W}x${H}`);
      return true;
    } catch (err) {
      Logger.w(TAG, `合并两页失败：${Logger.errText(err as ESObject)}`);
      return false;
    } finally {
      if (packer !== undefined) {
        packer.release();
      }
      if (outPm !== undefined) {
        await outPm.release();
      }
      if (pa !== undefined) {
        await pa.release();
      }
      if (pb !== undefined) {
        await pb.release();
      }
      if (ia !== undefined) {
        await ia.release();
      }
      if (ib !== undefined) {
        await ib.release();
      }
    }
  }

  /** 把 src 的 h 行按行拷到 dst 的 (x0, y0) 位置 */
  private static blit(src: Uint8Array, srcRow: number, h: number,
    dst: Uint8Array, dstRow: number, x0: number, y0: number): void {
    const copy: number = srcRow < dstRow - x0 * 4 ? srcRow : dstRow - x0 * 4;
    for (let y = 0; y < h; y++) {
      const s: number = y * srcRow;
      const d: number = (y0 + y) * dstRow + x0 * 4;
      if (d < 0 || d + copy > dst.length || s + copy > src.length) {
        continue;
      }
      dst.set(src.subarray(s, s + copy), d);
    }
  }

  // ---------------------------------------------------------------- 相册

  /**
   * 按文件头判断真实格式。
   *
   * ★ 为什么不能按 URL 后缀：站点在"清晰度"档位下会把 jpg 换成 `.webp`，
   *   而下载队列统一存成 `N.jpg`（扩展名不可信）。相册里扩展名与内容不符时
   *   缩略图会裂，所以这里读前 12 字节嗅探一次。
   */
  private static extOf(path: string): string {
    let f: fileIo.File | undefined = undefined;
    try {
      f = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
      const buf: ArrayBuffer = new ArrayBuffer(12);
      const n: number = fileIo.readSync(f.fd, buf);
      if (n < 12) {
        return 'jpg';
      }
      const b: Uint8Array = new Uint8Array(buf);
      if (b[0] === 0x89 && b[1] === 0x50 && b[2] === 0x4E && b[3] === 0x47) {
        return 'png';
      }
      if (b[0] === 0x52 && b[1] === 0x49 && b[2] === 0x46 && b[3] === 0x46
        && b[8] === 0x57 && b[9] === 0x45 && b[10] === 0x42 && b[11] === 0x50) {
        return 'webp';
      }
      if (b[0] === 0x47 && b[1] === 0x49 && b[2] === 0x46) {
        return 'gif';
      }
      if (b[0] === 0x42 && b[1] === 0x4D) {
        return 'bmp';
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

  /** 系统确认框 + 写目标 uri；返回是否真的写入了 */
  private static async writeToAlbum(ctx: common.UIAbilityContext,
    path: string, baseName: string, ext: string): Promise<boolean> {
    const helper: photoAccessHelper.PhotoAccessHelper = photoAccessHelper.getPhotoAccessHelper(ctx);
    const cfg: photoAccessHelper.PhotoCreationConfig = {
      title: Album.safeName(baseName),
      fileNameExtension: ext,
      photoType: photoAccessHelper.PhotoType.IMAGE,
      subtype: photoAccessHelper.PhotoSubtype.DEFAULT
    } as photoAccessHelper.PhotoCreationConfig;
    const src: string = fileUri.getUriFromPath(path);
    const dests: Array<string> = await helper.showAssetsCreationDialog([src], [cfg]);
    if (dests === undefined || dests.length === 0) {
      Logger.i(TAG, '用户在保存确认框里取消了');
      return false;
    }
    const dest: string = dests[0];
    Album.copyTo(path, dest);
    return true;
  }

  /** 字节级拷贝（源是沙箱路径，目标是相册返回的 uri） */
  private static copyTo(srcPath: string, destUri: string): void {
    const src = fileIo.openSync(srcPath, fileIo.OpenMode.READ_ONLY);
    try {
      const dst = fileIo.openSync(destUri, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.TRUNC);
      try {
        // 不传 `ReadOptions`：部分 SDK 版本不导出这个类型（Export.ets 里踩过同一个坑），
        // 不带 options 时 readSync 从当前偏移读、并自动推进，正好是顺序拷贝的语义。
        const buf: ArrayBuffer = new ArrayBuffer(Album.CHUNK);
        while (true) {
          const got: number = fileIo.readSync(src.fd, buf);
          if (got <= 0) {
            break;
          }
          fileIo.writeSync(dst.fd, got === Album.CHUNK ? buf : buf.slice(0, got));
        }
      } finally {
        fileIo.closeSync(dst);
      }
    } finally {
      fileIo.closeSync(src);
    }
  }

  private static safeName(raw: string): string {
    let s: string = raw;
    const bad: Array<string> = ['/', '\\', ':', '*', '?', '"', '<', '>', '|'];
    for (let i = 0; i < bad.length; i++) {
      s = s.split(bad[i]).join('_');
    }
    if (s.length > 60) {
      s = s.substring(0, 60);
    }
    return s.length > 0 ? s : 'comic_page';
  }

  private static ensureDir(dir: string): void {
    try {
      if (!fileIo.accessSync(dir)) {
        fileIo.mkdirSync(dir, true);
      }
    } catch (err) {
      Logger.w(TAG, `建缓存目录失败：${Logger.errText(err as ESObject)}`);
    }
  }

  private static unlink(path: string): void {
    try {
      if (fileIo.accessSync(path)) {
        fileIo.unlinkSync(path);
      }
    } catch (err) {
      // 缓存清理失败不影响主流程
    }
  }
}
