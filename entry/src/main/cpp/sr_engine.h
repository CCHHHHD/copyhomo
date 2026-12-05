#include <cstdint>
#include <string>

/**
 * GPU 超分核心（离屏 GLES 管线）。
 *
 * 单张 RGBA8888 输入 → 目标尺寸 RGBA8888 输出：
 *   bicubic（Catmull-Rom 4x4）重采样 + 边缘加权锐化（unsharp）。
 * 全程离屏（EGL pbuffer + FBO），不上屏；EGL 上下文/程序全局复用。
 *
 * 返回码：0 成功；-1 参数非法；-2 EGL 初始化失败；-3 尺寸超纹理上限；
 *        -4 shader 编译/链接失败；-5 渲染/回读失败。
 */
int32_t SrUpscale(const uint8_t* src, int32_t srcW, int32_t srcH,
                  uint8_t* dst, int32_t dstW, int32_t dstH,
                  float sharpen);

/**
 * ★ v12 诊断接口：native 侧（EGL/GL/XEngine）的关键行之前只写 hilog，应用导出的诊断日志
 *   里看不到 —— 结果"异步失败的原因""XEngine 到底有没有被用上"都成了黑盒。这里把最近
 *   一条条日志留在内存环里，由 ArkTS 在批次结束时回放进应用日志。
 */
std::string SrNativeLogDump();

/**
 * 最近一次 SrUpscale 实际走的路径：0 未知/还没跑、1 XEngine 空域超分、
 * 2 XEngine 渲染出错→回退自研 shader、3 仅自研 shader（XEngine 不可用）、4 失败（未产出）。
 */
int32_t SrGpuLastPath();

/**
 * 纯内存搬运/合成（不碰 GL，可在任意线程调用）——分块超分里最吃 CPU 的三步，
 * 放在 ArkTS 里跑会逐像素解释执行、把主线程卡住几秒，这里用 C++ 做。
 *
 * 统一约定：RGBA_8888、行主序、紧排（每行 w*4 字节），缓冲区由调用方保证够大。
 * 返回：0 成功；-1 参数非法（含越界）。
 */

/** 抠块：从 src(srcW×srcH) 的 (x,y) 取 w×h 到 dst(w×h) */
int32_t SrCropRgba(const uint8_t* src, int32_t srcW, int32_t srcH,
                   int32_t x, int32_t y, int32_t w, int32_t h, uint8_t* dst);

/** 补边到 cw×ch（不缩放、不裁内容）：内容放在 (padX,padY)，补边复制最外圈像素 */
int32_t SrPadRgba(const uint8_t* src, int32_t w, int32_t h,
                  int32_t cw, int32_t ch, int32_t padX, int32_t padY, uint8_t* dst);

/**
 * ★ 面积平均缩放（v9 新增）：把 src(srcW×srcH) 缩到 dst(dstW×dstH)，**原地写 dst**。
 *
 * 用途：AI 自检要用"缩回原图尺寸的产物"跟原图比低通相关。旧做法是"把产物编码成 JPEG、
 * 再解码回来（顺手缩到原图尺寸）"——真机日志里这一步单次 232ms~1.4s、整页最大 6.4s，
 * 是超分期间冻结主线程的两个大头之一。这里改成直接从内存里的产物像素做面积平均：
 * 每个目标像素取它在源图上覆盖区域的加权平均（重叠面积当权重），一次几十毫秒。
 * 面积平均也是最不会产生混叠的缩小方式，比"解码器顺手缩"更适合当判据基准。
 */
int32_t SrDownscaleRgba(const uint8_t* src, int32_t srcW, int32_t srcH,
                        uint8_t* dst, int32_t dstW, int32_t dstH);

/**
 * 分块合成：把一块的 4x 产物写进整页 dst（原地写）。
 * 只有左侧 `leftBand` / 上侧 `topBand` 像素做线性羽化（那里已有前一块的内容），
 * 其余按权重 1 直写；`sw/sh`（产物实测尺寸）与 `tw/th`（落位尺寸）不等时按最近邻缩。
 */
int32_t SrBlendRgba(uint8_t* dst, int32_t dstW, int32_t dstH,
                    const uint8_t* tile, int32_t sw, int32_t sh,
                    int32_t tw, int32_t th, int32_t ox, int32_t oy,
                    int32_t leftBand, int32_t topBand);
