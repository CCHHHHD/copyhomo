/**
 * GPU 超分原生模块（libentry.so）的 ArkTS 侧类型声明。
 *
 * `upscale` 成功返回超分后的 RGBA8888 ArrayBuffer；失败返回负错误码：
 *  -1 参数非法 / -2 EGL 初始化失败 / -3 尺寸超纹理上限 / -4 shader 失败 / -5 渲染失败。
 *
 * `upscaleAsync` 与 `upscale` 同参同返回，但把 GL 渲染放到 napi 工作线程执行
 * （同步版会把 ArkTS 主线程冻结数秒，整页 4x 实测 8.6s），Promise 里
 * 同样是"成功给 ArrayBuffer、失败给负错误码"，调用方用 `typeof` 判断。
 *
 * `cropRgba` / `padRgba` / `blendRgba` 是分块超分里的纯内存搬运（不碰 GL）：
 * 放在 ArkTS 里逐像素跑会把主线程卡住几秒，这里用 C++ 做。
 */
export const upscale: (src: ArrayBuffer, srcW: number, srcH: number,
  dstW: number, dstH: number, sharpen: number) => ArrayBuffer | number;

export const upscaleAsync: (src: ArrayBuffer, srcW: number, srcH: number,
  dstW: number, dstH: number, sharpen: number) => Promise<ArrayBuffer | number>;

/** 抠块：从 src(srcW×srcH) 的 (x,y) 取 w×h；成功给 w×h 的新缓冲，失败给负错误码 */
export const cropRgba: (src: ArrayBuffer, srcW: number, srcH: number,
  x: number, y: number, w: number, h: number) => ArrayBuffer | number;

/** 补边到 cw×ch（复制最外圈像素，不缩放）：成功给 cw×ch 的新缓冲，失败给负错误码 */
export const padRgba: (src: ArrayBuffer, w: number, h: number,
  cw: number, ch: number, padX: number, padY: number) => ArrayBuffer | number;

/**
 * 分块合成：把一块的产物羽化写进整页 `dst`（原地修改，零拷贝）。
 * `sw/sh` 产物实测尺寸、`tw/th` 落位尺寸；返回 0 成功、负数失败。
 */
export const blendRgba: (dst: ArrayBuffer, dstW: number, dstH: number,
  tile: ArrayBuffer, sw: number, sh: number, tw: number, th: number,
  ox: number, oy: number, leftBand: number, topBand: number) => number;

/**
 * 面积平均缩放（原地写 `dst`，零拷贝）：把 `src`(srcW×srcH) 缩到 `dst`(dstW×dstH)。
 * AI 自检用它把产物缩回原图尺寸比低通相关，替代"编码成 JPEG 再解码回来验"那条路。
 * 返回 0 成功、负数失败。
 */
export const downscaleRgba: (dst: ArrayBuffer, dstW: number, dstH: number,
  src: ArrayBuffer, srcW: number, srcH: number) => number;

/**
 * 最近一次 GPU 超分实际走的路径：0 未知/还没跑、1 XEngine 空域超分、
 * 2 XEngine 渲染出错→回退自研 shader、3 仅自研 shader（XEngine 不可用）、4 失败（未产出）。
 */
export const gpuPath: () => number;

/** native 侧最近日志（EGL/GL/XEngine 关键行，最多 80 条、每条一行），批次结束时回放进应用日志 */
export const nativeLogs: () => string;

export const info: () => string;
