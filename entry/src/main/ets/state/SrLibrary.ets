import { fileIo } from '@kit.CoreFileKit';
import { DownloadGroup, DownloadRecord, Downloads } from './Downloads';
import { Logger } from '../common/Logger';
import { str, field, parse, int } from '../common/Json';

const TAG: string = 'SrLib';

/** 超分章节的展示元数据（随产物写入 `meta.json`，让超分栏目与原始下载记录解耦） */
export class SrMeta {
  pathWord: string = '';
  comicName: string = '';
  cover: string = '';
  chapterName: string = '';
  scale: number = 0;
  pages: number = 0;
  /** 章节在站点章节表里的下标（导出整本时按它排序；老产物为 -1） */
  order: number = -1;
}

/**
 * 超分库 —— 下载页里的"（作品名）-超分"独立栏目。
 *
 * **文件系统即真相**：扫描 `<files>/sr/<pathWord>/<chapterUuid>/`（含 `meta.json`）生成组。
 * ★ 与原始下载记录**完全解耦**：元数据三级兜底（meta.json → 老产物的原始记录 → 目录序号），
 *   原版下载被删除后，超分栏目依然完整存在（此前依赖原记录匹配，原版一删栏目就跟着消失——已修）。
 *
 * 隔离原则：超分版与原版**共享 pathWord**，靠 `DownloadGroup.isSr` / `ReaderParam.sr` 区分；
 * 在线阅读、原版下载阅读、超分阅读三条链路互不干预。
 */
export class SrLibrary {
  static rootDir(): string {
    return `${Downloads.filesRoot()}/sr`;
  }

  /** 某漫画"已超分的章节记录"（目录序；元数据三级兜底） */
  static itemsOf(pathWord: string): Array<DownloadRecord> {
    const out: Array<DownloadRecord> = [];
    const root: string = `${SrLibrary.rootDir()}/${pathWord}`;
    let dirs: Array<string> = [];
    try {
      if (!fileIo.accessSync(root)) {
        return out;
      }
      dirs = fileIo.listFileSync(root);
    } catch (err) {
      return out;
    }
    for (let i = 0; i < dirs.length; i++) {
      const uuid: string = dirs[i];
      const pages: number = SrLibrary.pageCount(pathWord, uuid);
      if (pages === 0) {
        continue; // 空目录/还没出图的章不算
      }
      const r: DownloadRecord = new DownloadRecord();
      r.pathWord = pathWord;
      r.chapterUuid = uuid;
      r.total = pages;
      r.done = pages;
      r.status = Downloads.STATUS_DONE;
      const meta: SrMeta | undefined = SrLibrary.readMeta(pathWord, uuid);
      if (meta !== undefined && meta.comicName.length > 0) {
        r.comicName = meta.comicName;
        r.cover = meta.cover;
        r.chapterName = meta.chapterName.length > 0 ? meta.chapterName : uuid;
        r.order = meta.order;
      } else {
        // 老产物（升级前超分的）：原始下载记录还在就借名字，否则用序号
        const src: DownloadRecord | undefined = SrLibrary.matchRec(pathWord, uuid);
        if (src !== undefined) {
          r.comicName = src.comicName;
          r.cover = src.cover;
          r.chapterName = src.chapterName;
          r.order = src.order;
        } else {
          r.comicName = pathWord;
          r.cover = '';
          r.chapterName = `第 ${out.length + 1} 话`;
        }
      }
      // meta 里没有 order（老产物）时，仍可借原始下载记录的下标 —— 导出顺序才正确
      if (r.order < 0) {
        const src2: DownloadRecord | undefined = SrLibrary.matchRec(pathWord, uuid);
        if (src2 !== undefined) {
          r.order = src2.order;
        }
      }
      out.push(r);
    }
    return out;
  }

  /** 全部"（作品名）-超分"组（下载页入口；有超分文件的漫画才会有） */
  static groups(): Array<DownloadGroup> {
    const out: Array<DownloadGroup> = [];
    let pws: Array<string> = [];
    try {
      if (!fileIo.accessSync(SrLibrary.rootDir())) {
        return out;
      }
      pws = fileIo.listFileSync(SrLibrary.rootDir());
    } catch (err) {
      Logger.w(TAG, `超分库扫描失败：${Logger.errText(err as ESObject)}`);
      return out;
    }
    for (let i = 0; i < pws.length; i++) {
      const pw: string = pws[i];
      const items: Array<DownloadRecord> = SrLibrary.itemsOf(pw);
      if (items.length === 0) {
        continue;
      }
      const g: DownloadGroup = new DownloadGroup();
      g.pathWord = pw;
      g.isSr = true;
      const base: string = items[0].comicName.length > 0 ? items[0].comicName : pw;
      g.comicName = `${base}-超分`;
      // 封面用原作品的网络封面（超分产物的 4x 大图当 56vp 小封面会解码失败显示黑块）
      g.cover = items[0].cover;
      g.items = items;
      g.done = items.length;
      g.updatedAt = Date.now();
      out.push(g);
    }
    Logger.i(TAG, `超分库：${out.length} 组`);
    return out;
  }

  /** 删除整本超分产物（**真删本地文件**；不影响原画本与在线版本） */
  static removeGroup(pathWord: string): void {
    const dir: string = `${SrLibrary.rootDir()}/${pathWord}`;
    SrLibrary.deleteDir(dir);
    Logger.i(TAG, `超分整本已删除：${pathWord}`);
  }

  /** 删除某一话的超分产物（多选删除用；原画本与在线版本不受影响） */
  static removeChapter(pathWord: string, chapterUuid: string): void {
    if (pathWord.length === 0 || chapterUuid.length === 0) {
      return;
    }
    SrLibrary.deleteDir(`${SrLibrary.rootDir()}/${pathWord}/${chapterUuid}`);
    Logger.i(TAG, `超分单话已删除：${pathWord} / ${chapterUuid}`);
  }

  /** 递归删除目录（`rmdirSync` 只删空目录，所以手动下钻） */
  private static deleteDir(path: string): void {
    try {
      if (path.length === 0 || !fileIo.accessSync(path)) {
        return;
      }
      const names: Array<string> = fileIo.listFileSync(path);
      for (let i = 0; i < names.length; i++) {
        const child: string = `${path}/${names[i]}`;
        if (fileIo.statSync(child).isDirectory()) {
          SrLibrary.deleteDir(child);
        } else {
          fileIo.unlinkSync(child);
        }
      }
      fileIo.rmdirSync(path);
    } catch (err) {
      Logger.w(TAG, `删除目录失败 ${path}：${Logger.errText(err as ESObject)}`);
    }
  }

  /** 读章节元数据（不存在/解析失败返回 undefined） */
  private static readMeta(pathWord: string, chapterUuid: string): SrMeta | undefined {
    try {
      const p: string = `${SrLibrary.rootDir()}/${pathWord}/${chapterUuid}/meta.json`;
      if (!fileIo.accessSync(p)) {
        return undefined;
      }
      const text: string = fileIo.readTextSync(p);
      const v: ESObject | undefined = parse(text);
      if (v === undefined) {
        return undefined;
      }
      const m: SrMeta = new SrMeta();
      m.pathWord = str(field(v, 'pathWord'));
      m.comicName = str(field(v, 'comicName'));
      m.cover = str(field(v, 'cover'));
      m.chapterName = str(field(v, 'chapterName'));
      m.order = int(field(v, 'order'), -1);
      return m;
    } catch (err) {
      return undefined;
    }
  }

  /** 老产物兜底：在原始下载记录里找同名章节（拿展示名） */
  private static matchRec(pathWord: string, chapterUuid: string): DownloadRecord | undefined {
    const all: Array<DownloadRecord> = Downloads.list();
    for (let i = 0; i < all.length; i++) {
      if (all[i].pathWord === pathWord && all[i].chapterUuid === chapterUuid) {
        return all[i];
      }
    }
    return undefined;
  }

  /** sr 目录里的 jpg 页数（0 = 该章没有超分产物） */
  private static pageCount(pathWord: string, chapterUuid: string): number {
    let n: number = 0;
    try {
      const files: Array<string> = fileIo.listFileSync(
        `${SrLibrary.rootDir()}/${pathWord}/${chapterUuid}`);
      for (let i = 0; i < files.length; i++) {
        if (files[i].endsWith('.jpg')) {
          n++;
        }
      }
    } catch (err) {
      n = 0;
    }
    return n;
  }
}
