#include <node_api.h>
#include <hilog/log.h>

#include <cstring>
#include <string>

#include "sr_engine.h"

#define LOG_TAG "Copy.Sr"
#define LOGI(...) OH_LOG_Print(LOG_APP, LOG_INFO, 0x1A12, LOG_TAG, __VA_ARGS__)
#define LOGE(...) OH_LOG_Print(LOG_APP, LOG_ERROR, 0x1A12, LOG_TAG, __VA_ARGS__)

namespace {

napi_value MakeInt(napi_env env, int32_t v) {
  napi_value out;
  napi_create_int32(env, v, &out);
  return out;
}

/**
 * srUpscale(src: ArrayBuffer, srcW, srcH, dstW, dstH, sharpen): ArrayBuffer | number
 *
 * 成功返回超分后的 RGBA ArrayBuffer；失败返回负的错误码（见 sr_engine.h）。
 * 缓冲区通过 napi_get_arraybuffer_info 零拷贝取指针，不做中间拷贝。
 */
napi_value SrUpscaleNapi(napi_env env, napi_callback_info info) {
  size_t argc = 6;
  napi_value args[6] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  if (argc < 6) {
    return MakeInt(env, -1);
  }

  void* srcData = nullptr;
  size_t srcLen = 0;
  napi_status s1 = napi_get_arraybuffer_info(env, args[0], &srcData, &srcLen);

  int32_t srcW = 0;
  int32_t srcH = 0;
  int32_t dstW = 0;
  int32_t dstH = 0;
  napi_get_value_int32(env, args[1], &srcW);
  napi_get_value_int32(env, args[2], &srcH);
  napi_get_value_int32(env, args[3], &dstW);
  napi_get_value_int32(env, args[4], &dstH);
  double sharpen = 0.0;
  napi_get_value_double(env, args[5], &sharpen);

  if (s1 != napi_ok || srcData == nullptr) {
    return MakeInt(env, -1);
  }
  size_t need = static_cast<size_t>(srcW) * static_cast<size_t>(srcH) * 4;
  if (srcLen < need) {
    LOGE("输入缓冲不足：%{public}zu < %{public}zu", srcLen, need);
    return MakeInt(env, -1);
  }

  size_t outSize = static_cast<size_t>(dstW) * static_cast<size_t>(dstH) * 4;
  void* outData = nullptr;
  napi_value outBuf;
  napi_status s2 = napi_create_arraybuffer(env, outSize, &outData, &outBuf);
  if (s2 != napi_ok || outData == nullptr) {
    return MakeInt(env, -5);
  }

  int32_t r = SrUpscale(static_cast<const uint8_t*>(srcData), srcW, srcH,
                        static_cast<uint8_t*>(outData), dstW, dstH,
                        static_cast<float>(sharpen));
  if (r != 0) {
    return MakeInt(env, r);
  }
  return outBuf;
}

/** srInfo(): string —— 设备 GL 信息 + 纹理上限（按钮/日志里展示用） */
napi_value SrInfoNapi(napi_env env, napi_callback_info info) {
  napi_value out;
  // 简单返回一句状态串；真实上限由超分内部校验（超限返回 -3）
  napi_create_string_utf8(env, "gpu-sr v1 (bicubic+sharpen)", NAPI_AUTO_LENGTH, &out);
  return out;
}

/**
 * srGpuPath(): number —— 最近一次 GPU 超分实际走的路径
 * （0 未知/失败前、1 XEngine、2 XEngine 出错回退 shader、3 仅自研 shader、4 失败）。
 * "到底走没走 XEngine"以前只写在 hilog 里，挪到应用日志可见。
 */
napi_value SrGpuPathNapi(napi_env env, napi_callback_info info) {
  return MakeInt(env, SrGpuLastPath());
}

/** srNativeLogs(): string —— native 侧最近日志（EGL/GL/XEngine 关键行），批次结束时回放进应用日志 */
napi_value SrNativeLogsNapi(napi_env env, napi_callback_info info) {
  napi_value out;
  const std::string s = SrNativeLogDump();
  napi_create_string_utf8(env, s.c_str(), s.size(), &out);
  return out;
}

/** 取 ArrayBuffer 指针（零拷贝） */
bool GetBuf(napi_env env, napi_value v, void** data, size_t* len) {
  *data = nullptr;
  *len = 0;
  if (napi_get_arraybuffer_info(env, v, data, len) != napi_ok || *data == nullptr) {
    return false;
  }
  return true;
}

/** 新建一块 ArrayBuffer 并交出指针 */
bool NewBuf(napi_env env, size_t bytes, void** data, napi_value* out) {
  *data = nullptr;
  if (napi_create_arraybuffer(env, bytes, data, out) != napi_ok || *data == nullptr) {
    return false;
  }
  return true;
}

/**
 * srCropRgba(src, srcW, srcH, x, y, w, h): ArrayBuffer | number
 * 抠块（行主序 RGBA_8888 紧排），失败返回负错误码。
 */
napi_value SrCropNapi(napi_env env, napi_callback_info info) {
  size_t argc = 7;
  napi_value args[7] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  if (argc < 7) {
    return MakeInt(env, -1);
  }
  void* srcData = nullptr;
  size_t srcLen = 0;
  if (!GetBuf(env, args[0], &srcData, &srcLen)) {
    return MakeInt(env, -1);
  }
  int32_t srcW = 0, srcH = 0, x = 0, y = 0, w = 0, h = 0;
  napi_get_value_int32(env, args[1], &srcW);
  napi_get_value_int32(env, args[2], &srcH);
  napi_get_value_int32(env, args[3], &x);
  napi_get_value_int32(env, args[4], &y);
  napi_get_value_int32(env, args[5], &w);
  napi_get_value_int32(env, args[6], &h);
  if (srcW <= 0 || srcH <= 0 || w <= 0 || h <= 0) {
    return MakeInt(env, -1);
  }
  if (srcLen < static_cast<size_t>(srcW) * srcH * 4) {
    return MakeInt(env, -1);
  }
  void* outData = nullptr;
  napi_value outBuf;
  if (!NewBuf(env, static_cast<size_t>(w) * h * 4, &outData, &outBuf)) {
    return MakeInt(env, -5);
  }
  const int32_t r = SrCropRgba(static_cast<const uint8_t*>(srcData), srcW, srcH, x, y, w, h,
                               static_cast<uint8_t*>(outData));
  if (r != 0) {
    return MakeInt(env, r);
  }
  return outBuf;
}

/**
 * srPadRgba(src, w, h, cw, ch, padX, padY): ArrayBuffer | number
 * 补边到 cw×ch（复制最外圈像素），失败返回负错误码。
 */
napi_value SrPadNapi(napi_env env, napi_callback_info info) {
  size_t argc = 7;
  napi_value args[7] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  if (argc < 7) {
    return MakeInt(env, -1);
  }
  void* srcData = nullptr;
  size_t srcLen = 0;
  if (!GetBuf(env, args[0], &srcData, &srcLen)) {
    return MakeInt(env, -1);
  }
  int32_t w = 0, h = 0, cw = 0, ch = 0, padX = 0, padY = 0;
  napi_get_value_int32(env, args[1], &w);
  napi_get_value_int32(env, args[2], &h);
  napi_get_value_int32(env, args[3], &cw);
  napi_get_value_int32(env, args[4], &ch);
  napi_get_value_int32(env, args[5], &padX);
  napi_get_value_int32(env, args[6], &padY);
  if (w <= 0 || h <= 0 || cw <= 0 || ch <= 0) {
    return MakeInt(env, -1);
  }
  if (srcLen < static_cast<size_t>(w) * h * 4) {
    return MakeInt(env, -1);
  }
  void* outData = nullptr;
  napi_value outBuf;
  if (!NewBuf(env, static_cast<size_t>(cw) * ch * 4, &outData, &outBuf)) {
    return MakeInt(env, -5);
  }
  const int32_t r = SrPadRgba(static_cast<const uint8_t*>(srcData), w, h, cw, ch, padX, padY,
                              static_cast<uint8_t*>(outData));
  if (r != 0) {
    return MakeInt(env, r);
  }
  return outBuf;
}

/**
 * srBlendRgba(dst, dstW, dstH, tile, sw, sh, tw, th, ox, oy, leftBand, topBand): number
 * 把一块产物羽化写进整页缓冲（`dst` 原地修改，零拷贝），返回 0 / 负错误码。
 */
napi_value SrBlendNapi(napi_env env, napi_callback_info info) {
  size_t argc = 12;
  napi_value args[12] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  if (argc < 12) {
    return MakeInt(env, -1);
  }
  void* dstData = nullptr;
  size_t dstLen = 0;
  void* tileData = nullptr;
  size_t tileLen = 0;
  if (!GetBuf(env, args[0], &dstData, &dstLen) || !GetBuf(env, args[3], &tileData, &tileLen)) {
    return MakeInt(env, -1);
  }
  int32_t dstW = 0, dstH = 0, sw = 0, sh = 0, tw = 0, th = 0, ox = 0, oy = 0, leftBand = 0, topBand = 0;
  napi_get_value_int32(env, args[1], &dstW);
  napi_get_value_int32(env, args[2], &dstH);
  napi_get_value_int32(env, args[4], &sw);
  napi_get_value_int32(env, args[5], &sh);
  napi_get_value_int32(env, args[6], &tw);
  napi_get_value_int32(env, args[7], &th);
  napi_get_value_int32(env, args[8], &ox);
  napi_get_value_int32(env, args[9], &oy);
  napi_get_value_int32(env, args[10], &leftBand);
  napi_get_value_int32(env, args[11], &topBand);
  if (dstW <= 0 || dstH <= 0 || sw <= 0 || sh <= 0 || tw <= 0 || th <= 0) {
    return MakeInt(env, -1);
  }
  if (dstLen < static_cast<size_t>(dstW) * dstH * 4 || tileLen < static_cast<size_t>(sw) * sh * 4) {
    return MakeInt(env, -1);
  }
  const int32_t r = SrBlendRgba(static_cast<uint8_t*>(dstData), dstW, dstH,
                                static_cast<const uint8_t*>(tileData), sw, sh, tw, th, ox, oy,
                                leftBand, topBand);
  return MakeInt(env, r);
}

/** 一次异步超分任务：输入/输出缓冲都在主线程取好指针，工作线程只做纯计算 */
struct UpscaleWork {
  napi_deferred deferred = nullptr;
  napi_ref srcRef = nullptr;
  napi_ref outRef = nullptr;
  napi_async_work work = nullptr;
  const uint8_t* src = nullptr;
  uint8_t* out = nullptr;
  int32_t srcW = 0;
  int32_t srcH = 0;
  int32_t dstW = 0;
  int32_t dstH = 0;
  float sharpen = 0.0f;
  int32_t ret = 0;
};

void UpscaleExecute(napi_env env, void* data) {
  UpscaleWork* w = static_cast<UpscaleWork*>(data);
  w->ret = SrUpscale(w->src, w->srcW, w->srcH, w->out, w->dstW, w->dstH, w->sharpen);
}

void UpscaleComplete(napi_env env, napi_status status, void* data) {
  UpscaleWork* w = static_cast<UpscaleWork*>(data);
  if (status == napi_ok && w->ret == 0) {
    napi_value outBuf = nullptr;
    if (napi_get_reference_value(env, w->outRef, &outBuf) == napi_ok && outBuf != nullptr) {
      napi_resolve_deferred(env, w->deferred, outBuf);
    } else {
      napi_value errNum = MakeInt(env, -5);
      napi_resolve_deferred(env, w->deferred, errNum);
    }
  } else {
    napi_value errNum = MakeInt(env, status == napi_ok ? w->ret : -5);
    napi_resolve_deferred(env, w->deferred, errNum);
  }
  if (w->srcRef != nullptr) {
    napi_delete_reference(env, w->srcRef);
  }
  if (w->outRef != nullptr) {
    napi_delete_reference(env, w->outRef);
  }
  if (w->work != nullptr) {
    napi_delete_async_work(env, w->work);
  }
  delete w;
}

/**
 * srUpscaleAsync(src, srcW, srcH, dstW, dstH, sharpen): Promise<ArrayBuffer | number>
 *
 * 与 `upscale` 同样的输入输出，但把 GL 渲染放到 napi 的工作线程上执行 ——
 * 之前同步调用会把 ArkTS 主线程冻结 8 秒以上（整页 4x 时实测 8.6s）。
 * 失败同样 resolve 一个负错误码（不 reject），调用方用 `typeof` 判断。
 */
napi_value SrUpscaleAsyncNapi(napi_env env, napi_callback_info info) {
  size_t argc = 6;
  napi_value args[6] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  napi_value promise = nullptr;
  napi_deferred deferred = nullptr;
  if (napi_create_promise(env, &deferred, &promise) != napi_ok) {
    return MakeInt(env, -1);
  }
  if (argc < 6) {
    napi_value errNum = MakeInt(env, -1);
    napi_resolve_deferred(env, deferred, errNum);
    return promise;
  }
  void* srcData = nullptr;
  size_t srcLen = 0;
  if (!GetBuf(env, args[0], &srcData, &srcLen)) {
    napi_value errNum = MakeInt(env, -1);
    napi_resolve_deferred(env, deferred, errNum);
    return promise;
  }
  int32_t srcW = 0, srcH = 0, dstW = 0, dstH = 0;
  napi_get_value_int32(env, args[1], &srcW);
  napi_get_value_int32(env, args[2], &srcH);
  napi_get_value_int32(env, args[3], &dstW);
  napi_get_value_int32(env, args[4], &dstH);
  double sharpen = 0.0;
  napi_get_value_double(env, args[5], &sharpen);
  if (srcW <= 0 || srcH <= 0 || dstW <= 0 || dstH <= 0 ||
      srcLen < static_cast<size_t>(srcW) * srcH * 4) {
    napi_value errNum = MakeInt(env, -1);
    napi_resolve_deferred(env, deferred, errNum);
    return promise;
  }
  const size_t outSize = static_cast<size_t>(dstW) * dstH * 4;
  void* outData = nullptr;
  napi_value outBuf;
  if (!NewBuf(env, outSize, &outData, &outBuf)) {
    napi_value errNum = MakeInt(env, -5);
    napi_resolve_deferred(env, deferred, errNum);
    return promise;
  }
  UpscaleWork* w = new UpscaleWork();
  w->deferred = deferred;
  w->src = static_cast<const uint8_t*>(srcData);
  w->out = static_cast<uint8_t*>(outData);
  w->srcW = srcW;
  w->srcH = srcH;
  w->dstW = dstW;
  w->dstH = dstH;
  w->sharpen = static_cast<float>(sharpen);
  napi_create_reference(env, args[0], 1, &w->srcRef);
  napi_create_reference(env, outBuf, 1, &w->outRef);

  napi_async_work work = nullptr;
  if (napi_create_async_work(env, nullptr, nullptr, UpscaleExecute, UpscaleComplete, w, &work) != napi_ok) {
    if (w->srcRef != nullptr) {
      napi_delete_reference(env, w->srcRef);
    }
    if (w->outRef != nullptr) {
      napi_delete_reference(env, w->outRef);
    }
    delete w;
    napi_value errNum = MakeInt(env, -5);
    napi_resolve_deferred(env, deferred, errNum);
    return promise;
  }
  w->work = work;
  if (napi_queue_async_work(env, work) != napi_ok) {
    if (w->srcRef != nullptr) {
      napi_delete_reference(env, w->srcRef);
    }
    if (w->outRef != nullptr) {
      napi_delete_reference(env, w->outRef);
    }
    napi_delete_async_work(env, work);
    delete w;
    napi_value errNum = MakeInt(env, -5);
    napi_resolve_deferred(env, deferred, errNum);
    return promise;
  }
  return promise;
}

/**
 * srDownscaleRgba(dst, dstW, dstH, src, srcW, srcH): number
 * 面积平均缩放（原地写 dst，零拷贝）——AI 自检用来把产物缩回原图尺寸比低通相关。
 */
napi_value SrDownscaleNapi(napi_env env, napi_callback_info info) {
  size_t argc = 6;
  napi_value args[6] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  if (argc < 6) {
    return MakeInt(env, -1);
  }
  void* dstData = nullptr;
  size_t dstLen = 0;
  void* srcData = nullptr;
  size_t srcLen = 0;
  if (!GetBuf(env, args[0], &dstData, &dstLen) || !GetBuf(env, args[3], &srcData, &srcLen)) {
    return MakeInt(env, -1);
  }
  int32_t dstW = 0, dstH = 0, srcW = 0, srcH = 0;
  napi_get_value_int32(env, args[1], &dstW);
  napi_get_value_int32(env, args[2], &dstH);
  napi_get_value_int32(env, args[4], &srcW);
  napi_get_value_int32(env, args[5], &srcH);
  if (dstW <= 0 || dstH <= 0 || srcW <= 0 || srcH <= 0) {
    return MakeInt(env, -1);
  }
  if (dstLen < static_cast<size_t>(dstW) * dstH * 4 || srcLen < static_cast<size_t>(srcW) * srcH * 4) {
    return MakeInt(env, -1);
  }
  return MakeInt(env, SrDownscaleRgba(static_cast<const uint8_t*>(srcData), srcW, srcH,
                                      static_cast<uint8_t*>(dstData), dstW, dstH));
}

napi_value Init(napi_env env, napi_value exports) {
  napi_property_descriptor desc[] = {
    {"upscale", nullptr, SrUpscaleNapi, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"upscaleAsync", nullptr, SrUpscaleAsyncNapi, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"cropRgba", nullptr, SrCropNapi, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"padRgba", nullptr, SrPadNapi, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"blendRgba", nullptr, SrBlendNapi, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"downscaleRgba", nullptr, SrDownscaleNapi, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"gpuPath", nullptr, SrGpuPathNapi, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"nativeLogs", nullptr, SrNativeLogsNapi, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"info", nullptr, SrInfoNapi, nullptr, nullptr, nullptr, napi_default, nullptr},
  };
  napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
  LOGI("sr 模块注册完成");
  return exports;
}

} // namespace

static napi_module srModule = {
  1,            // nm_version
  0,            // nm_flags
  nullptr,      // nm_filename
  Init,         // nm_register_func
  "entry",      // nm_modname
  nullptr,      // nm_priv
  {0},          // reserved
};

extern "C" __attribute__((constructor)) void RegisterSrModule(void) {
  napi_module_register(&srModule);
}
