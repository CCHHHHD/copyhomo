import { image } from '@kit.ImageKit';
import { fileIo } from '@kit.CoreFileKit';
import { imageSuperResolution, visionBase } from '@kit.CoreVisionKit';
import { AI_MAX_SIDE, AI_ATTEMPTS, AI_VERIFY_MAX_BYTES, WVerdict, areaDownscale, judge, errText, errFull
} from './SrAiCheck';

/**
 * 一页 4x 超分的**完整 AI 任务**：在 TaskPool 工作线程里跑（提交方见 `SrEngine` 的 4x 分支）。
 *
 * ★ 为什么搬进 TaskPool（用户要求 + 开发者社区材料点名）：
 *   真机看门狗显示"一次 AI 尝试 = 一次主线程冻结 0.6~1.4s"（推理的同步段 + 115MB 回读 +
 *   缩放自检），整批 20 次卡顿累计 ~20s；社区材料（《一行代码…》《相册应用…》）都点名
 *   "超分是计算密集型任务，在主线程执行会阻塞 UI ⇒ 用 TaskPool 放后台线程"。
 *   搬进来之后主线程只等结果，推理/回读/自检/编码全部不冻结界面。
 *
 * ★ 入口约束（编译器强制，见 SrAiCheck 的文件头）：@Concurrent 只能用局部变量 / 入参 /
 *   import 的东西 —— 所以判据与常量都在 `SrAiCheck.ets` 里；日志不能直接写（Logger 在主线程），
 *   改为把日志行拼成字符串返回、由主线程原样回放（导出日志保持连续、格式不变）。
 *
 * ★ 输入就是**原图**（原尺寸、不预缩放、不补边、不裁切）；产物按**实测**尺寸使用。
 *
 * 返回协议（多行字符串，主线程按首行分支）：
 *   OK            → 产物已发布；其后每行是日志（"i|" / "w|" 前缀）
 *   FAIL          → 自检没过（第 2 行 = 最后一条 detail）；其后是日志 —— 主线程照常记一次"连续失败"
 *   ENV           → 本线程环境不可用（创建分析器失败，第 2 行 = 原因）—— 主线程改走旧路径兜底
 *   BROKEN        → AI 服务异常（process 抛错，第 2 行 = 原因）—— 主线程停用 AI
 *   ERR           → 本页任务异常（解码/编码/落盘等，第 2 行 = 原因）—— 主线程本页走 GPU、不动闸门
 */
@Concurrent
export async function srAiPageTask(srcPath: string, dstPath: string): Promise<string> {
  const logs: Array<string> = [];
  const p0: number = Date.now();
  const tmpPath: string = dstPath + '.ai';
  let f: fileIo.File | undefined = undefined;
  let src: image.ImageSource | undefined = undefined;
  let analyzer: imageSuperResolution.ImageSRAnalyzer | undefined = undefined;
  let basePm: image.PixelMap | undefined = undefined;
  try {
    f = fileIo.openSync(srcPath, fileIo.OpenMode.READ_ONLY);
    src = image.createImageSource(f.fd);
    const info: image.ImageInfo = await src.getImageInfo();
    const srcW: number = info.size.width;
    const srcH: number = info.size.height;
    if (srcW <= 0 || srcH <= 0) {
      return ['FAIL', '图片尺寸无效'].concat(logs).join('\n');
    }
    if (srcW > AI_MAX_SIDE || srcH > AI_MAX_SIDE) {
      return ['FAIL', '输入边长超 AI 上限 ' + AI_MAX_SIDE].concat(logs).join('\n');
    }
    basePm = await src.createPixelMap({ desiredPixelFormat: image.PixelMapFormat.RGBA_8888 });
    const pmInfo: image.ImageInfo = await basePm.getImageInfo();
    if (pmInfo.pixelFormat !== image.PixelMapFormat.RGBA_8888) {
      // 社区材料第 3 条坑：输入 PixelMap 格式不对会导致产物异常 —— 实测格式，不对就记下来
      logs.push('w|输入 PixelMap 实测格式 ' + pmInfo.pixelFormat + '（期望 RGBA_8888）——若本页产物异常先怀疑这里');
    }
    const srcBuf: ArrayBuffer = new ArrayBuffer(srcW * srcH * 4);
    await basePm.readPixelsToBuffer(srcBuf);
    const outMb: number = Math.round(srcW * srcH * 16 * 4 / 1048576);
    logs.push('i|AI 输入 源' + srcW + 'x' + srcH + '（原图，不缩放、不补边｜TaskPool，输出预估 ~' + outMb + 'MB）');

    try {
      analyzer = await imageSuperResolution.ImageSRAnalyzer.create();
    } catch (err) {
      analyzer = undefined;
      return ['ENV', errFull(err as ESObject)].concat(logs).join('\n');
    }

    let prevSig: string = '';
    let lastDetail: string = '（无）';
    /** 本页 process() 连续异常次数（社区材料第 2 条：超时/服务异常可能是瞬时的，别一次就放弃） */
    let procErrInPage: number = 0;
    for (let k = 0; k < AI_ATTEMPTS; k++) {
      let pm: image.PixelMap | undefined = undefined;
      try {
        const imageData: visionBase.ImageData = { pixelMap: basePm };
        const request: visionBase.Request = { inputData: imageData };
        const aiT0: number = Date.now();
        let resp: imageSuperResolution.ISPResponse | undefined = undefined;
        try {
          resp = await analyzer.process(request);
        } catch (err) {
          procErrInPage += 1;
          const esc: string = errFull(err as ESObject);
          if (procErrInPage >= 2) {
            return ['BROKEN', 'AI 推理连续失败：' + esc].concat(logs).join('\n');
          }
          // 首次异常不放弃：材料指出"超时后返回未完成数据"是典型坑，重试一次是官方建议的应对
          logs.push('w|AI 推理失败（第 ' + (k + 1) + ' 次尝试）：' + esc + '（可能是瞬时超时，本页再试）');
          continue;
        }
        pm = resp.pixelMap;
        if (pm === undefined) {
          lastDetail = 'AI 服务返回空产物';
          logs.push('w|AI 服务返回空产物（本次尝试跳过）' + (k + 1 < AI_ATTEMPTS ? '→ 重试' : '→ 改走 GPU 管线'));
          if (k + 1 >= AI_ATTEMPTS) {
            break;
          }
          continue;
        }
        const aiMs: number = Date.now() - aiT0;
        const pInfo: image.ImageInfo = await pm.getImageInfo();
        const pw: number = pInfo.size.width;
        const ph: number = pInfo.size.height;
        const expW: number = srcW * 4;
        const expH: number = srcH * 4;
        if (pw !== expW || ph !== expH) {
          logs.push('w|AI 产物尺寸与预期不符：输入 ' + srcW + 'x' + srcH + ' 预期 ' + expW + 'x' + expH +
            '，实测 ' + pw + 'x' + ph + '（按实测使用）');
        }
        const prepMs: number = Date.now() - aiT0;
        const pixels: number = pw * ph * 4;
        const v: WVerdict = new WVerdict();
        if (pixels > 0 && pixels <= AI_VERIFY_MAX_BYTES) {
          // 主路径：读回产物像素 → 缩回原图尺寸 → 低通相关比对（判据第一版 + 细网格门）。
          // ★ v13：缩放改用**框架原生缩放** —— 工作线程里纯 ArkTS 的逐像素面积平均慢得离谱
          //   （v12 真机日志：1127×1600 的产物缩一次 4~7 秒，把整批拖慢 2.5 倍），而框架缩放是
          //   native 的。做法：把刚读回的像素重建成一张临时 PixelMap、scale 到原图尺寸、再读回
          //   小块比对；临时图用完即 release（产物本身 pm 不受影响，编码仍用原图）。
          const vt0: number = Date.now();
          const got: ArrayBuffer = new ArrayBuffer(pixels);
          await pm.readPixelsToBuffer(got);
          const readMs: number = Date.now() - vt0;
          const dt0: number = Date.now();
          const small: ArrayBuffer = new ArrayBuffer(srcW * srcH * 4);
          let scaledBy: string = '框架缩放';
          try {
            const tmpPm: image.PixelMap = await image.createPixelMap(got, {
              size: { width: pw, height: ph },
              srcPixelFormat: image.PixelMapFormat.RGBA_8888,
              pixelFormat: image.PixelMapFormat.RGBA_8888
            });
            try {
              await tmpPm.scale(srcW / pw, srcH / ph);
              await tmpPm.readPixelsToBuffer(small);
            } finally {
              tmpPm.release();
            }
          } catch (eScale) {
            // 极端情况（框架缩放不可用）：退回纯 ArkTS 面积平均（慢，但不阻塞主线程）
            scaledBy = '面积平均回退';
            logs.push('w|框架缩放不可用，退回 ArkTS 面积平均：' + errFull(eScale as ESObject));
            areaDownscale(new Uint8Array(small), srcW, srcH, new Uint8Array(got), pw, ph);
          }
          const dsMs: number = Date.now() - dt0;
          judge(srcBuf, small, srcW, srcH, v);
          v.detail = v.detail + '｜缩放 ' + dsMs + 'ms（' + scaledBy + '）';
          logs.push('i|AI 尝试 ' + srcW + 'x' + srcH + ' → ' + pw + 'x' + ph + '：推理 ' + aiMs +
            'ms（含测量 ' + prepMs + 'ms）／回读 ' + readMs + 'ms／缩放+比对 ' + (Date.now() - vt0 - readMs) + 'ms');
        } else {
          // 极端尺寸兜底：编码落盘 → 解码回来验（工作线程里慢一点无妨）
          const vt0: number = Date.now();
          try {
            fileIo.unlinkSync(tmpPath);
          } catch (e1) {
          }
          const packer0: image.ImagePacker = image.createImagePacker();
          try {
            const enc0: ArrayBuffer = await packer0.packing(pm, { format: 'image/jpeg', quality: 92 });
            const wf0 = fileIo.openSync(tmpPath,
              fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
            fileIo.writeSync(wf0.fd, enc0);
            fileIo.closeSync(wf0);
          } finally {
            packer0.release();
          }
          let dsrc: image.ImageSource | undefined = undefined;
          let smallPm: image.PixelMap | undefined = undefined;
          try {
            dsrc = image.createImageSource(tmpPath);
            smallPm = await dsrc.createPixelMap({
              desiredSize: { width: srcW, height: srcH },
              desiredPixelFormat: image.PixelMapFormat.RGBA_8888
            });
          } catch (e2) {
            if (dsrc !== undefined) {
              dsrc.release();
              dsrc = undefined;
            }
            smallPm = undefined;
          }
          if (smallPm === undefined) {
            v.ok = false;
            v.detail = '自检：产物文件解码失败';
          } else {
            const sb: ArrayBuffer = new ArrayBuffer(srcW * srcH * 4);
            await smallPm.readPixelsToBuffer(sb);
            smallPm.release();
            judge(srcBuf, sb, srcW, srcH, v);
          }
          if (dsrc !== undefined) {
            dsrc.release();
          }
          logs.push('i|AI 尝试 ' + srcW + 'x' + srcH + ' → ' + pw + 'x' + ph + '：推理 ' + aiMs +
            'ms／编码+解码自检 ' + (Date.now() - vt0) + 'ms');
        }
        if (!v.ok) {
          lastDetail = v.detail;
          const sig: string = v.ok + '|' + v.rAll.toFixed(4) + '|' + v.rH.toFixed(3) + '|' +
            v.rV.toFixed(3) + '|' + v.meanAbs.toFixed(1);
          if (k > 0 && sig === prevSig) {
            logs.push('w|AI 未通过自检（' + v.detail + '）→ 与上次结果完全一致（这次的错乱是确定性的），不再重试');
            pm.release();
            break;
          }
          prevSig = sig;
          const nextTag: string = k + 1 < AI_ATTEMPTS ? '→ 重试（第 ' + (k + 2) + ' 次）'
            : '→ 丢弃，改走 GPU 管线';
          logs.push('w|AI 未通过自检（' + v.detail + '）' + nextTag);
          pm.release();
          continue;
        }
        // 通过 → 编码 → 发布后校验（只读文件头）→ 改名发布
        const encT0: number = Date.now();
        try {
          fileIo.unlinkSync(tmpPath);
        } catch (e3) {
        }
        const packer: image.ImagePacker = image.createImagePacker();
        try {
          const enc: ArrayBuffer = await packer.packing(pm, { format: 'image/jpeg', quality: 92 });
          const wf = fileIo.openSync(tmpPath,
            fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
          fileIo.writeSync(wf.fd, enc);
          fileIo.closeSync(wf);
        } finally {
          packer.release();
        }
        const encMs: number = Date.now() - encT0;
        let kb: number = 0;
        let csrc: image.ImageSource | undefined = undefined;
        try {
          csrc = image.createImageSource(tmpPath);
          const ci: image.ImageInfo = await csrc.getImageInfo();
          kb = Math.round(fileIo.statSync(tmpPath).size / 1024);
          if (ci.size.width !== pw || ci.size.height !== ph) {
            logs.push('w|发布后校验：产物 ' + ci.size.width + 'x' + ci.size.height + ' 与预期 ' +
              pw + 'x' + ph + ' 不符（' + kb + 'KB）');
          } else {
            logs.push('i|发布后校验：JPEG ' + kb + 'KB，' + ci.size.width + 'x' + ci.size.height + '（文件可解码）');
          }
        } catch (e4) {
          logs.push('w|发布后校验失败（产物可能有问题）：' + errText(e4 as ESObject));
        } finally {
          if (csrc !== undefined) {
            csrc.release();
          }
        }
        try {
          fileIo.unlinkSync(dstPath);
        } catch (e5) {
        }
        fileIo.renameSync(tmpPath, dstPath);
        pm.release();
        const retryTag: string = k > 0 ? '，第 ' + (k + 1) + ' 次' : '';
        logs.push('i|AI 通过（整页 ' + srcW + 'x' + srcH + ' → ' + pw + 'x' + ph + '，' +
          (Date.now() - p0) + 'ms' + retryTag + '，编码 ' + encMs + 'ms，JPEG ' + kb + 'KB，自检 ' + v.detail + '）');
        return ['OK'].concat(logs).join('\n');
      } catch (err) {
        if (pm !== undefined) {
          try {
            pm.release();
          } catch (e6) {
          }
        }
        return ['ERR', 'TaskPool 任务异常：' + errFull(err as ESObject)].concat(logs).join('\n');
      }
    }
    return ['FAIL', lastDetail].concat(logs).join('\n');
  } catch (err) {
    return ['ERR', errFull(err as ESObject)].concat(logs).join('\n');
  } finally {
    if (analyzer !== undefined) {
      try {
        await analyzer.destroy();
      } catch (e7) {
      }
    }
    if (basePm !== undefined) {
      try {
        basePm.release();
      } catch (e8) {
      }
    }
    if (src !== undefined) {
      try {
        src.release();
      } catch (e9) {
      }
    }
    if (f !== undefined) {
      try {
        fileIo.closeSync(f);
      } catch (e10) {
      }
    }
  }
}
