import { deviceInfo } from '@kit.BasicServicesKit';
import { bundleManager } from '@kit.AbilityKit';
import { display } from '@kit.ArkUI';
import { Logger } from './Logger';
import { SystemMaterial } from './SystemMaterial';
import { AppSettings, LocalLibrary } from '../state/Store';
import { Downloads } from '../state/Downloads';
import { ContentFilter } from '../logic/ContentFilter';

/**
 * 诊断信息的收集与组装（设置页「导出诊断日志」）。
 *
 * ## 为什么要它
 *
 * 用户反馈里最贵的是**偶发问题的现场**："图片加载出来但转圈还在"这类只在特定
 * 时序下出现的问题，没有现场数据就只能靠猜。应用读不回 hilog（只有写接口），
 * 所以这里把四类信息在**导出时**当场打包：
 *
 * 1. 设备 / 系统 / 应用版本（判断环境差异）；
 * 2. 当前生效的设置（主题 / 阅读模式 / 图片间距 / 代理 / 过滤级别…）；
 * 3. **阅读页的实时状态快照**（各页 done / failed / ratio / try / loading ——
 *    "转圈"问题的第一现场；由 ReaderPage 通过 `setReaderProbe` 注册提供）；
 * 4. `Logger` 的内存环形缓冲（最近 1500 条应用日志，覆盖各模块）。
 *
 * ★ 整个 build 过程**不允许抛异常**：任何一段取不到就写"读取失败"，诊断功能自己
 *   崩掉比缺信息糟糕得多。
 */
export class Diagnostics {
  /** 阅读页注册的状态快照函数（导出时调用；离开阅读页时置回 undefined） */
  private static readerProbe: (() => string) | undefined = undefined;
  /**
   * 最后一次阅读页快照。
   * ★ 用户在阅读页看到"转圈残留"后，要退出阅读页 → 才能进设置页导出 ——
   *   如果关闭阅读页就把快照抹掉，导出的报告永远只有"（当前未打开阅读页）"。
   *   所以阅读页销毁前会把最后一份快照**交存**到这里，导出时优先用实时 probe、
   *   没有就用这份（标注时间戳供判断新鲜度）。
   */
  private static lastReader: string = '';
  private static lastReaderAt: string = '';

  static setReaderProbe(f: (() => string) | undefined): void {
    Diagnostics.readerProbe = f;
  }

  /** 阅读页销毁前交存最后一份快照（见 `lastReader` 的说明） */
  static keepReaderSnapshot(snap: string): void {
    Diagnostics.lastReader = snap;
    const d: Date = new Date();
    const hh: string = d.getHours() < 10 ? `0${d.getHours()}` : `${d.getHours()}`;
    const mm: string = d.getMinutes() < 10 ? `0${d.getMinutes()}` : `${d.getMinutes()}`;
    const ss: string = d.getSeconds() < 10 ? `0${d.getSeconds()}` : `${d.getSeconds()}`;
    Diagnostics.lastReaderAt = `${hh}:${mm}:${ss}`;
  }

  /** 组装完整诊断报告（纯文本） */
  static build(): string {
    const lines: Array<string> = [];
    const d: Date = new Date();
    lines.push('===== 拷贝homo 诊断日志 =====');
    lines.push(`导出时间: ${Diagnostics.stamp(d)}`);
    lines.push('');

    lines.push('----- 应用 / 设备 -----');
    Diagnostics.pushAppInfo(lines);
    Diagnostics.pushEnvInfo(lines);
    lines.push('');

    lines.push('----- 设置状态 -----');
    Diagnostics.pushSettings(lines);
    lines.push('');

    lines.push('----- 数据规模 -----');
    Diagnostics.pushData(lines);
    lines.push('');

    // 阅读页快照（打开着才有的第一现场数据；已关闭则用最后交存的那份）
    lines.push('----- 阅读页图片状态 -----');
    if (Diagnostics.readerProbe !== undefined) {
      try {
        lines.push(Diagnostics.readerProbe());
      } catch (err) {
        lines.push(`快照读取失败：${Logger.errText(err as ESObject)}`);
      }
    } else if (Diagnostics.lastReader.length > 0) {
      lines.push(`（阅读页已关闭，以下为最后一次快照，时间 ${Diagnostics.lastReaderAt}）`);
      lines.push(Diagnostics.lastReader);
    } else {
      lines.push('（当前未打开阅读页，本会话也没有打开过）');
    }
    lines.push('');

    lines.push(`----- 应用日志（最近 ${Logger.ringCount()} 条）-----`);
    lines.push(`日志文件: ${Logger.fileState()}`);
    const ring: Array<string> = Logger.snapshot();
    for (let i = 0; i < ring.length; i++) {
      lines.push(ring[i]);
    }
    lines.push('');
    lines.push('===== 日志结束 =====');
    return lines.join('\n');
  }

  private static pushAppInfo(lines: Array<string>): void {
    try {
      const info: bundleManager.BundleInfo = bundleManager.getBundleInfoForSelfSync(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
      lines.push(`应用版本: ${info.versionName} (code ${info.versionCode})`);
      lines.push(`包名: ${info.name}`);
    } catch (err) {
      lines.push(`应用版本: 读取失败 ${Logger.errText(err as ESObject)}`);
    }
  }

  private static pushEnvInfo(lines: Array<string>): void {
    try {
      lines.push(`设备: ${deviceInfo.marketName} / ${deviceInfo.productModel}（${deviceInfo.deviceType}）`);
      lines.push(`系统: ${deviceInfo.osFullName} / API ${deviceInfo.sdkApiVersion}`);
    } catch (err) {
      lines.push(`设备信息: 读取失败 ${Logger.errText(err as ESObject)}`);
    }
    try {
      const disp: display.Display = display.getDefaultDisplaySync();
      lines.push(`屏幕: ${disp.width}x${disp.height} 密度 ${disp.densityPixels}`);
    } catch (err) {
      lines.push(`屏幕信息: 读取失败 ${Logger.errText(err as ESObject)}`);
    }
    try {
      lines.push(`材质诊断: ${SystemMaterial.report()}`);
    } catch (err) {
      lines.push(`材质诊断: 读取失败 ${Logger.errText(err as ESObject)}`);
    }
  }

  private static pushSettings(lines: Array<string>): void {
    try {
      lines.push(`主题: ${AppSettings.theme()}`);
      lines.push(`阅读模式: ${AppSettings.readerMode()}（0 竖排 / 1 左滑 / 2 右滑）`);
    } catch (err) {
      lines.push(`部分设置: 读取失败 ${Logger.errText(err as ESObject)}`);
    }
    try {
      lines.push(`图片质量档: ${AppSettings.quality()}`);
      lines.push(`图片间距档: ${AppSettings.readerGap()}`);
      lines.push(`过滤级别: ${AppSettings.filterLevel()}`);
      lines.push(`应用内代理: ${AppSettings.proxy().length > 0 ? AppSettings.proxy() : '（未设置，跟随系统）'}`);
      lines.push(`当前生效代理: ${AppSettings.effectiveProxyText()}`);
    } catch (err) {
      lines.push(`部分设置: 读取失败 ${Logger.errText(err as ESObject)}`);
    }
  }

  private static pushData(lines: Array<string>): void {
    try {
      lines.push(`本地历史: ${LocalLibrary.historyList().length} 条`);
      lines.push(`本地订阅: ${LocalLibrary.collectList().length} 条`);
      lines.push(`下载记录: ${Downloads.list().length} 条；分组 ${Downloads.grouped().length} 本`);
    } catch (err) {
      lines.push(`数据规模: 读取失败 ${Logger.errText(err as ESObject)}`);
    }
    try {
      lines.push(`已屏蔽记录: ${ContentFilter.blockedCount()} 条`);
      lines.push(`核验结论: ${ContentFilter.verdictCount()} 条`);
    } catch (err) {
      lines.push(`过滤统计: 读取失败 ${Logger.errText(err as ESObject)}`);
    }
  }

  private static stamp(d: Date): string {
    const p2: string = d.getMonth() + 1 < 10 ? `0${d.getMonth() + 1}` : `${d.getMonth() + 1}`;
    const p3: string = d.getDate() < 10 ? `0${d.getDate()}` : `${d.getDate()}`;
    const hh: string = d.getHours() < 10 ? `0${d.getHours()}` : `${d.getHours()}`;
    const mm: string = d.getMinutes() < 10 ? `0${d.getMinutes()}` : `${d.getMinutes()}`;
    return `${d.getFullYear()}-${p2}-${p3} ${hh}:${mm}`;
  }
}
