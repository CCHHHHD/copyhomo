import { BusinessError } from '@kit.BasicServicesKit';

/**
 * 超分自检的「纯函数 + 常量」模块：**专供 TaskPool 并发函数 import**。
 *
 * ★ 为什么必须是单独的文件：@Concurrent 函数内只能用「局部变量 / 入参 / import 进来的东西」，
 *   不允许调用同文件的其他函数、也不允许引用同文件的顶层变量（编译器会报
 *   "Only imported variables and local variables can be used in @Concurrent decorated functions"）。
 *   所以判据原语和全部阈值常量都放在这里，由 `SrAiWorker.srAiPageTask` import 使用。
 *
 * 口径 = 第一版（v1）判据 + v11 加回的「细网格最差格」门：
 *   ① 整页 r ≥ 0.995；② 16 条横带、16 条竖带各取最差（空白带跳过），横向/竖向最差值 ≥ 0.96；
 *   ③ 平均差 ≤ 12；④ 细网格 16×16 逐格（零位移）最差格 ≥ 0.85 —— 专抓 v1 分带看不见的
 *   页内小块错乱（页宽 3% 的错块整页 r 仍有 0.998，分带也几乎不动，只有这一层抓得到）。
 *
 * 本文件**不要** import 任何业务模块（Logger / SrEngine / NAPI），保证在 TaskPool 工作线程里
 * 可以安全加载；对应地，主线程侧的兜底路径（`SrEngine`）保留一份同口径实现。
 */

/** AI（CoreVisionKit）输入边长上限（文档口径：输入原图最大 2048×2048；worker 内二次检查） */
export const AI_MAX_SIDE: number = 2048;
/** 同一页最多试几次 AI（= 首次 + 2 次重试）：真机上 AI 错乱是随机的，重试能救回一部分 */
export const AI_ATTEMPTS: number = 3;
/** 自检低通块边长（源图像素）与分带数 */
export const CHECK_GRID: number = 8;
export const CHECK_BANDS: number = 16;
/** 第一版阈值：整页 r ≥ 0.995、16 条横/竖带取最差 r ≥ 0.96、平均差 ≤ 12（真机产物对校准） */
export const AI_R_ALL: number = 0.995;
export const AI_R_BAND: number = 0.96;
export const AI_MEAN_ABS: number = 12;
/** 细网格边长（16×16 = 256 格）与最差格下限：干净产物 ≈0.9985、页宽 3% 的错位块中位 0.811 ⇒ 取 0.85 */
export const CHECK_CELLS: number = 16;
export const AI_CELL_MIN: number = 0.85;
/** 自检"内存化"的体积上限：超过就退回"编码+解码"自检（工作线程里慢一点无妨） */
export const AI_VERIFY_MAX_BYTES: number = 256 * 1024 * 1024;

/** 自检结论（worker 内使用；主线程侧 `SrEngine` 有自己的一份 AiVerdict） */
export class WVerdict {
  ok: boolean = false;
  rAll: number = 0;
  rH: number = 0;
  rV: number = 0;
  meanAbs: number = 0;
  /** 细网格最差格及其坐标、低于阈值格数 */
  cellMin: number = 1;
  cellX: number = -1;
  cellY: number = -1;
  cellBad: number = 0;
  checkMs: number = 0;
  detail: string = '';
}

/** 从任意异常对象里安全取出一条可读文本（Worker 里不方便依赖 Logger，复制一份小工具） */
export function errText(err: ESObject): string {
  if (err === undefined || err === null) {
    return 'unknown';
  }
  const e: Error = err as Error;
  if (e !== undefined && e.message !== undefined) {
    return e.message;
  }
  return String(err);
}

/**
 * 从异常里取"code + message"——BusinessError 的 code 是排查"超时 / 服务异常 / 内存类错误"的关键，
 * 之前只记 message 把 code 丢了（社区材料第 2 条坑的排查方法点名要看 code）。
 */
export function errFull(err: ESObject): string {
  if (err === undefined || err === null) {
    return 'unknown';
  }
  try {
    const be: BusinessError = err as BusinessError;
    if (be !== undefined && be.code !== undefined) {
      return 'code=' + be.code + ' ' + (be.message !== undefined ? be.message : '');
    }
  } catch (e2) {
    // 不是 BusinessError：退回只取 message
  }
  return errText(err);
}

/**
 * 面积平均缩放：src（sw×sh、RGBA 紧排）→ dst（dw×dh、RGBA 紧排）。
 *
 * ★ v13 起**只作回退用**：正常走"框架原生缩放"（工作线程里跑这段纯 ArkTS 逐像素循环慢得
 * 离谱——真机实测单次 3~7 秒；框架缩放是 native 的，几十~几百毫秒）。只有框架缩放不可用时
 * 才退到这里（慢，但不阻塞主线程）。
 */
export function areaDownscale(dst: Uint8Array, dw: number, dh: number, src: Uint8Array, sw: number, sh: number): void {
  const xs: Int32Array = new Int32Array(dw + 1);
  for (let x = 0; x <= dw; x++) {
    xs[x] = Math.floor(x * sw / dw);
  }
  xs[dw] = sw;
  const ys: Int32Array = new Int32Array(dh + 1);
  for (let y = 0; y <= dh; y++) {
    ys[y] = Math.floor(y * sh / dh);
  }
  ys[dh] = sh;
  for (let dy = 0; dy < dh; dy++) {
    const sy0: number = ys[dy];
    const sy1: number = Math.max(sy0 + 1, ys[dy + 1]);
    for (let dx = 0; dx < dw; dx++) {
      const sx0: number = xs[dx];
      const sx1: number = Math.max(sx0 + 1, xs[dx + 1]);
      let r: number = 0;
      let g: number = 0;
      let b: number = 0;
      let cnt: number = 0;
      for (let sy = sy0; sy < sy1; sy++) {
        let o: number = (sy * sw + sx0) * 4;
        for (let sx = sx0; sx < sx1; sx++) {
          r += src[o];
          g += src[o + 1];
          b += src[o + 2];
          o += 4;
          cnt += 1;
        }
      }
      const di: number = (dy * dw + dx) * 4;
      dst[di] = Math.floor(r / cnt);
      dst[di + 1] = Math.floor(g / cnt);
      dst[di + 2] = Math.floor(b / cnt);
      dst[di + 3] = 255;
    }
  }
}

/**
 * 低通栅格：把两张同尺寸（w×h）RGBA 缓冲各自压成 gw×gh 的亮度栅格（块边长 F，亮度取
 * 0.299R+0.587G+0.114B 的块平均）。返回"逐格亮度差的绝对平均"（= 平均差指标）。
 */
export function fillGrids(srcBuf: ArrayBuffer, outBuf: ArrayBuffer, w: number, h: number,
  gw: number, gh: number, F: number, gs: Float64Array, go: Float64Array): number {
  const s: Uint8Array = new Uint8Array(srcBuf);
  const o: Uint8Array = new Uint8Array(outBuf);
  let sumAbs: number = 0;
  const n: number = F * F;
  for (let gy = 0; gy < gh; gy++) {
    for (let gx = 0; gx < gw; gx++) {
      let ss: number = 0;
      let so: number = 0;
      for (let y = gy * F; y < gy * F + F; y++) {
        const row: number = (y * w + gx * F) * 4;
        for (let x = 0; x < F; x++) {
          const i: number = row + x * 4;
          ss += 0.299 * s[i] + 0.587 * s[i + 1] + 0.114 * s[i + 2];
          so += 0.299 * o[i] + 0.587 * o[i + 1] + 0.114 * o[i + 2];
        }
      }
      const vs: number = ss / n;
      const vo: number = so / n;
      const k: number = gy * gw + gx;
      gs[k] = vs;
      go[k] = vo;
      sumAbs += Math.abs(vs - vo);
    }
  }
  return sumAbs / (gw * gh);
}

/** 全网格皮尔逊相关（整页几乎无结构——空白页——按 1 处理，不构成"错乱"证据） */
export function pearsonAll(a: Float64Array, b: Float64Array): number {
  const n: number = a.length;
  let sa: number = 0;
  let sb: number = 0;
  for (let i = 0; i < n; i++) {
    sa += a[i];
    sb += b[i];
  }
  const ma: number = sa / n;
  const mb: number = sb / n;
  let va: number = 0;
  let vb: number = 0;
  let cov: number = 0;
  for (let i = 0; i < n; i++) {
    const da: number = a[i] - ma;
    const db: number = b[i] - mb;
    va += da * da;
    vb += db * db;
    cov += da * db;
  }
  if (va / n < 4 || vb / n < 4) {
    return 1;
  }
  return cov / Math.sqrt(va * vb);
}

/** 分带相关系数取最差（第一版口径）：横带按行分组、竖带按列分组，各 CHECK_BANDS 条；空白/低结构带跳过 */
export function pearsonBands(gs: Float64Array, go: Float64Array, gw: number, gh: number,
  horizontal: boolean): number {
  const nb: number = CHECK_BANDS;
  let worst: number = 1;
  for (let k = 0; k < nb; k++) {
    let n: number = 0;
    let sa: number = 0;
    let sb: number = 0;
    let saa: number = 0;
    let sbb: number = 0;
    let sab: number = 0;
    const a0: number = Math.floor(k * (horizontal ? gh : gw) / nb);
    const a1: number = Math.floor((k + 1) * (horizontal ? gh : gw) / nb);
    for (let i = a0; i < a1; i++) {
      for (let j = 0; j < (horizontal ? gw : gh); j++) {
        const idx: number = horizontal ? i * gw + j : j * gw + i;
        const va: number = gs[idx];
        const vb: number = go[idx];
        n += 1;
        sa += va;
        sb += vb;
        saa += va * va;
        sbb += vb * vb;
        sab += va * vb;
      }
    }
    if (n < 8) {
      continue;
    }
    const ma: number = sa / n;
    const mb: number = sb / n;
    const varA: number = saa / n - ma * ma;
    const varB: number = sbb / n - mb * mb;
    if (varA < 4 || varB < 4) {
      continue;
    }
    const r: number = (sab / n - ma * mb) / Math.sqrt(varA * varB);
    if (r < worst) {
      worst = r;
    }
  }
  return worst;
}

/** 低通栅格上矩形区域的零位移皮尔逊相关；结构太少（样本 < 8 或任一边方差 < 4）返回 -9（哨兵） */
export function rectCorr(gs: Float64Array, go: Float64Array, gw: number, gh: number,
  x0: number, x1: number, y0: number, y1: number): number {
  let n: number = 0;
  let sa: number = 0;
  let sb: number = 0;
  let saa: number = 0;
  let sbb: number = 0;
  let sab: number = 0;
  for (let y = y0; y < y1; y++) {
    const row: number = y * gw;
    for (let x = x0; x < x1; x++) {
      const va: number = gs[row + x];
      const vb: number = go[row + x];
      n += 1;
      sa += va;
      sb += vb;
      saa += va * va;
      sbb += vb * vb;
      sab += va * vb;
    }
  }
  if (n < 8) {
    return -9;
  }
  const ma: number = sa / n;
  const mb: number = sb / n;
  const varA: number = saa / n - ma * ma;
  const varB: number = sbb / n - mb * mb;
  if (varA < 4 || varB < 4) {
    return -9;
  }
  return (sab / n - ma * mb) / Math.sqrt(varA * varB);
}

/**
 * 细网格 2-D 逐格相关取最差：把低通栅格切成 cells×cells 个格子，逐格算零位移相关，
 * 结果写进 out：out[0]=最差格 r，out[1]=x，out[2]=y，out[3]=低于 AI_CELL_MIN 的格数。
 * 低结构格（rectCorr 返回 -9）跳过；一格都没有时按 1（不构成证据）返回。
 */
export function cellScan(gs: Float64Array, go: Float64Array, gw: number, gh: number,
  cells: number, out: Float64Array): void {
  const C: number = cells;
  let minR: number = 1;
  let minX: number = -1;
  let minY: number = -1;
  let bad: number = 0;
  let n: number = 0;
  for (let cy = 0; cy < C; cy++) {
    const y0: number = Math.floor(cy * gh / C);
    const y1: number = Math.floor((cy + 1) * gh / C);
    if (y1 - y0 < 3) {
      continue;
    }
    for (let cx = 0; cx < C; cx++) {
      const x0: number = Math.floor(cx * gw / C);
      const x1: number = Math.floor((cx + 1) * gw / C);
      if (x1 - x0 < 3) {
        continue;
      }
      const r: number = rectCorr(gs, go, gw, gh, x0, x1, y0, y1);
      if (r <= -8.999) {
        continue;
      }
      n += 1;
      if (r < AI_CELL_MIN) {
        bad += 1;
      }
      if (r < minR) {
        minR = r;
        minX = cx;
        minY = cy;
      }
    }
  }
  if (n === 0) {
    out[0] = 1;
    out[1] = -1;
    out[2] = -1;
    out[3] = 0;
    return;
  }
  out[0] = minR;
  out[1] = minX;
  out[2] = minY;
  out[3] = bad;
}

/**
 * 完整判据（结论写进 v）：整页 r + 16 条横带/竖带取最差 + 平均差（第一版三条）+ 细网格最差格。
 * `srcBuf` / `outBuf` 是两张**同尺寸**（w×h）RGBA 缓冲：原图 与 产物缩回原尺寸后的像素。
 */
export function judge(srcBuf: ArrayBuffer, outBuf: ArrayBuffer, w: number, h: number, v: WVerdict): void {
  const t0: number = Date.now();
  const F: number = CHECK_GRID;
  const gw: number = Math.floor(w / F);
  const gh: number = Math.floor(h / F);
  if (gw < 8 || gh < 8) {
    v.ok = true; // 小图（缩略页）不给结论，按通过处理
    v.detail = '页面过小，跳过自检';
    v.checkMs = 0;
    return;
  }
  const gs: Float64Array = new Float64Array(gw * gh);
  const go: Float64Array = new Float64Array(gw * gh);
  v.meanAbs = fillGrids(srcBuf, outBuf, w, h, gw, gh, F, gs, go);
  v.rAll = pearsonAll(gs, go);
  v.rH = pearsonBands(gs, go, gw, gh, true);
  v.rV = pearsonBands(gs, go, gw, gh, false);
  const worst: number = v.rH < v.rV ? v.rH : v.rV;
  const cellOut: Float64Array = new Float64Array(4);
  cellScan(gs, go, gw, gh, CHECK_CELLS, cellOut);
  v.cellMin = cellOut[0];
  v.cellX = cellOut[1];
  v.cellY = cellOut[2];
  v.cellBad = cellOut[3];
  let why: string = '';
  if (v.rAll < AI_R_ALL) {
    why = `整页 r=${v.rAll.toFixed(4)} < ${AI_R_ALL}`;
  } else if (worst < AI_R_BAND) {
    why = `${v.rH <= v.rV ? '横带' : '竖带'}最差 r=${worst.toFixed(3)} < ${AI_R_BAND}`;
  } else if (v.meanAbs > AI_MEAN_ABS) {
    why = `平均差=${v.meanAbs.toFixed(1)} > ${AI_MEAN_ABS}`;
  } else if (v.cellMin < AI_CELL_MIN) {
    why = `细网格最差格 r=${v.cellMin.toFixed(3)}@(${v.cellX},${v.cellY}) < ${AI_CELL_MIN}` +
      `（低于阈值的格 ${v.cellBad}/${CHECK_CELLS * CHECK_CELLS}）`;
  }
  v.ok = why === '';
  v.checkMs = Date.now() - t0;
  v.detail = `整页 r=${v.rAll.toFixed(4)} 横带 r=${v.rH.toFixed(3)} 竖带 r=${v.rV.toFixed(3)}` +
    ` 最差格 ${v.cellMin.toFixed(3)}@(${v.cellX},${v.cellY}) 平均差=${v.meanAbs.toFixed(1)} 自检 ${v.checkMs}ms`;
  v.detail += v.ok ? ' 通过' : ` 不过：${why}`;
}
