import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { notificationManager } from '@kit.NotificationKit';
import { common, wantAgent, WantAgent, Want } from '@kit.AbilityKit';
import { Logger } from '../common/Logger';
import { SrNotify } from './SrNotify';

const TAG: string = 'DlNotify';

/**
 * 下载期间：申请**长时任务**（切后台不被冻结/杀掉）+ 在通知栏显示进度。
 *
 * ## 为什么必须有它
 *
 * 鸿蒙 App 退到后台后，若没有长时任务，系统会挂起（suspend）进程：
 * 所有 JS 线程冻结、`setTimeout` / `Promise` 不再推进 —— 下载队列里的
 * `await Http.download(...)` 和 `waitTurn()` 的定时器全部停摆，表现就是
 * "切到后台下载就不动了，回到前台才继续"。这不是代码 bug，是系统策略，
 * 唯一的正规解法是申请 dataTransfer 类型的长时任务（与超分 `SrNotify` 同一套）。
 *
 * ## 与超分的互斥（关键）
 *
 * 一个 UIAbility 同一时刻**只能有一个**长时任务（老接口；新接口虽支持多个，
 * 但需要更高的 API 与额外配置）。超分 `SrNotify` 已占用一个 dataTransfer 任务，
 * 若下载再申请就会并发冲突（`16000007`）。所以：
 *
 * - `begin()` 时若 `SrNotify.isActive()`（超分长时任务在跑）→ **搭便车**：
 *   整个进程已被它保活，下载跟着跑就行，不再重复申请；
 * - 否则自己申请一份，`end()` 时只有非搭便车才真正释放。
 *
 * 现实中超分与下载同时跑的概率极低（超分针对的是已下载的章节），
 * 这条互斥只是把边缘情况兜住。
 *
 * ## 进度通知
 *
 * 与 `SrNotify` 同款：dataTransfer 长时任务申请成功后系统挂一条常驻通知，
 * 用返回的 `notificationId` 发 `downloadTemplate` 实况窗模板更新进度环；
 * 失败退回自建纯文本通知。运行中进度钳在 1..99（≥100 进度环会消失），
 * 收尾单独发一条"完成"通知。所有通知失败都只记日志，绝不影响下载本身。
 *
 * ⚠️ dataTransfer 长时任务要求"持续有进度更新"，10 分钟不更新会被系统取消：
 *   下载每页都会调 `progress()`，内部再做 5 分钟心跳兜底。
 */
export class DlNotify {
  /** 自建兜底通知的 ID（与系统那条 dataTransfer 通知不是同一条） */
  private static readonly NOTIFY_ID: number = 9137001;
  /** 实况窗模板名（三方通知模板只支持下载这个） */
  private static readonly TPL_NAME: string = 'downloadTemplate';
  private static readonly TPL_TYPE_CODE: number = 8;
  /** 通知更新最小间隔（毫秒） */
  private static readonly MIN_GAP: number = 700;
  /** 保活心跳：10 分钟不更新会被系统取消，留一倍余量 */
  private static readonly KEEP_GAP: number = 300000;

  private static active: boolean = false;
  /** true = 搭超分长时任务的便车，end() 时不释放（超分自己会释放） */
  private static borrowed: boolean = false;
  private static taskId: number = -1;
  private static sysId: number = -1;
  private static useOwn: boolean = false;
  private static lastPub: number = 0;
  private static lastKeep: number = 0;
  private static label: string = '';
  private static total: number = 0;
  private static done: number = 0;
  /** 被系统取消后只重申请一次，避免和用户拔河 */
  private static retried: boolean = false;
  private static cancelCb: ((info: backgroundTaskManager.ContinuousTaskCancelInfo) => void) | undefined = undefined;

  static isActive(): boolean {
    return DlNotify.active;
  }

  private static context(): common.UIAbilityContext | undefined {
    try {
      return AppStorage.get<common.UIAbilityContext>('cmhAbilityContext');
    } catch (err) {
      return undefined;
    }
  }

  /** 开始一批下载：申请长时任务（或搭便车）+ 发第一条进度通知 */
  static async begin(label: string, total: number): Promise<void> {
    // 幂等：队列从空转有时调一次即可，重复调用不重复申请
    if (DlNotify.active) {
      return;
    }
    DlNotify.label = label;
    DlNotify.total = total;
    DlNotify.done = 0;
    DlNotify.retried = false;
    DlNotify.useOwn = false;
    DlNotify.lastPub = 0;
    DlNotify.lastKeep = Date.now();
    const ctx: common.UIAbilityContext | undefined = DlNotify.context();
    if (ctx === undefined) {
      Logger.w(TAG, '拿不到 UIAbilityContext，下载切后台可能被冻结');
      DlNotify.active = true;
      return;
    }
    if (SrNotify.isActive()) {
      // 超分的长时任务已经让整个进程保活 —— 下载搭便车，不重复申请
      DlNotify.borrowed = true;
      DlNotify.active = true;
      Logger.i(TAG, '超分长时任务在跑，下载搭便车（不重复申请）');
    } else {
      DlNotify.borrowed = false;
      await DlNotify.ensureEnabled(ctx);
      await DlNotify.requestTask(ctx);
      DlNotify.active = true;
    }
    await DlNotify.publishProgress(true);
  }

  /** 申请长时任务（含失败日志与取消回调注册） */
  private static async requestTask(ctx: common.UIAbilityContext): Promise<void> {
    try {
      const wa: WantAgent | undefined = await DlNotify.buildWantAgent(ctx);
      if (wa === undefined) {
        return;
      }
      const modes: string[] = ['dataTransfer'];
      const ctn: backgroundTaskManager.ContinuousTaskNotification =
        await backgroundTaskManager.startBackgroundRunning(ctx, modes, wa);
      DlNotify.taskId = ctn.continuousTaskId ?? -1;
      DlNotify.sysId = ctn.notificationId;
      Logger.i(TAG, `下载长时任务已申请：任务 id=${DlNotify.taskId}，进度通知 id=${DlNotify.sysId}`);
      DlNotify.registerCancel(ctx);
    } catch (err) {
      // 并发冲突（16000007）等：下载仍在前台照跑，只是切后台可能被冻结
      Logger.w(TAG, `下载长时任务申请失败（切后台可能被冻结）：${Logger.errText(err as ESObject)}`);
    }
  }

  /** 用户划掉通知 = 任务被系统取消：还在下载就补申请一次 */
  private static registerCancel(ctx: common.UIAbilityContext): void {
    if (DlNotify.cancelCb !== undefined) {
      return;
    }
    DlNotify.cancelCb = (info: backgroundTaskManager.ContinuousTaskCancelInfo): void => {
      Logger.w(TAG, `下载长时任务被取消（原因 ${info.reason}，任务 id ${info.id}）`
        + (DlNotify.active ? '：下载仍在跑，尝试重新申请' : ''));
      DlNotify.sysId = -1;
      if (!DlNotify.active || DlNotify.retried || DlNotify.borrowed) {
        DlNotify.useOwn = true;
        return;
      }
      DlNotify.retried = true;
      DlNotify.requestTask(ctx).then((): void => {
        DlNotify.publishProgress(true);
      });
    };
    try {
      backgroundTaskManager.on('continuousTaskCancel', DlNotify.cancelCb);
    } catch (err) {
      Logger.w(TAG, `取消回调注册失败（真机 API 15 才有；不影响下载）：${Logger.errText(err as ESObject)}`);
    }
  }

  /** 进度更新（下载每页调一次即可，内部节流 + 心跳） */
  static async progress(done: number, total: number, label: string): Promise<void> {
    if (!DlNotify.active) {
      return;
    }
    // 防御性钳制：即使上层计数口径一时对不齐，也不让通知出现「第 23158/360 页」
    // 这种越界文案；百分比在 publishProgress 里再钳一次。
    DlNotify.total = total > 0 ? total : 0;
    DlNotify.done = Math.max(0, Math.min(done, DlNotify.total));
    if (label.length > 0) {
      DlNotify.label = label;
    }
    const now: number = Date.now();
    const stale: boolean = now - DlNotify.lastKeep >= DlNotify.KEEP_GAP;
    if (now - DlNotify.lastPub >= DlNotify.MIN_GAP || stale) {
      await DlNotify.publishProgress(stale);
    }
  }

  /** 发一条进度通知：优先实况窗模板，失败退回自建纯文本 */
  private static async publishProgress(force: boolean): Promise<void> {
    if (!DlNotify.active) {
      return;
    }
    const now: number = Date.now();
    if (!force && now - DlNotify.lastPub < DlNotify.MIN_GAP) {
      return;
    }
    DlNotify.lastPub = now;
    DlNotify.lastKeep = now;
    const total: number = DlNotify.total;
    const done: number = DlNotify.done;
    // 双保险：通知文案与百分比都夹在 0..100（章节页数尚未到位时 total 可能偏小）
    const pctText: number = total > 0
      ? Math.max(0, Math.min(100, Math.round(done * 100 / total)))
      : 0;
    // 进度环用 1..99（≥100 环会消失）
    const ring: number = Math.min(99, Math.max(1, pctText));
    if (!DlNotify.borrowed && DlNotify.sysId >= 0 && !DlNotify.useOwn) {
      const ok: boolean = await DlNotify.publishTemplate(DlNotify.sysId, ring, pctText);
      if (ok) {
        return;
      }
      DlNotify.useOwn = true;
      Logger.w(TAG, '实况窗进度不可用，改用自建通知显示进度');
    }
    await DlNotify.publishOwn(pctText);
  }

  /** 用系统那条 dataTransfer 通知的 id 发实况窗模板（带进度环） */
  private static async publishTemplate(id: number, ring: number, pctText: number): Promise<boolean> {
    try {
      const tplData: Record<string, Object> = {
        'title': `下载中：${DlNotify.label}`,
        'fileName': `第 ${DlNotify.done}/${DlNotify.total} 页 · ${pctText}%`,
        'progressValue': ring
      };
      const tpl: notificationManager.NotificationTemplate = {
        name: DlNotify.TPL_NAME,
        data: tplData
      };
      const content: notificationManager.NotificationContent = {
        notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW,
        systemLiveView: {
          typeCode: DlNotify.TPL_TYPE_CODE,
          title: `下载中：${DlNotify.label}`,
          text: `第 ${DlNotify.done}/${DlNotify.total} 页 · ${pctText}%`
        }
      };
      const req: notificationManager.NotificationRequest = {
        id: id,
        content: content,
        notificationSlotType: notificationManager.SlotType.LIVE_VIEW,
        template: tpl
      };
      await notificationManager.publish(req);
      return true;
    } catch (err) {
      Logger.w(TAG, `实况窗进度发布失败：${Logger.errText(err as ESObject)}`);
      return false;
    }
  }

  /** 自建纯文本通知（同 id 反复 publish 即"更新"） */
  private static async publishOwn(pctText: number): Promise<void> {
    try {
      const content: notificationManager.NotificationContent = {
        notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
        normal: {
          title: `下载中：${DlNotify.label}`,
          text: `第 ${DlNotify.done}/${DlNotify.total} 页 · ${pctText}%`,
          additionalText: '保持后台运行，完成后会自动通知'
        }
      };
      const req: notificationManager.NotificationRequest = {
        id: DlNotify.NOTIFY_ID,
        content: content,
        notificationSlotType: notificationManager.SlotType.SERVICE_INFORMATION
      };
      await notificationManager.publish(req);
    } catch (err) {
      Logger.w(TAG, `进度通知发送失败（不影响下载）：${Logger.errText(err as ESObject)}`);
    }
  }

  /**
   * 一批下载结束：发结果通知 + 释放长时任务（搭便车时不释放，由超分自己释放）。
   * 不释放会被系统强杀。
   */
  static async end(ok: boolean, text: string): Promise<void> {
    if (!DlNotify.active) {
      return;
    }
    DlNotify.active = false;
    try {
      const content: notificationManager.NotificationContent = {
        notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
        normal: {
          title: ok ? '下载完成' : '下载结束',
          text: text
        }
      };
      const req: notificationManager.NotificationRequest = {
        id: DlNotify.NOTIFY_ID,
        content: content,
        notificationSlotType: notificationManager.SlotType.SERVICE_INFORMATION
      };
      await notificationManager.publish(req);
    } catch (err) {
      Logger.w(TAG, `结束通知发送失败：${Logger.errText(err as ESObject)}`);
    }
    if (DlNotify.cancelCb !== undefined) {
      try {
        backgroundTaskManager.off('continuousTaskCancel', DlNotify.cancelCb);
      } catch (err) {
        Logger.w(TAG, `取消回调注销失败：${Logger.errText(err as ESObject)}`);
      }
      DlNotify.cancelCb = undefined;
    }
    const ctx: common.UIAbilityContext | undefined = DlNotify.context();
    if (ctx !== undefined && !DlNotify.borrowed) {
      try {
        await backgroundTaskManager.stopBackgroundRunning(ctx);
        Logger.i(TAG, `下载长时任务已释放（任务 id=${DlNotify.taskId}）`);
      } catch (err) {
        Logger.w(TAG, `下载长时任务释放失败：${Logger.errText(err as ESObject)}`);
      }
    }
    DlNotify.taskId = -1;
    DlNotify.sysId = -1;
    DlNotify.borrowed = false;
    DlNotify.useOwn = false;
    DlNotify.lastPub = 0;
  }

  /** 通知没开就先申请（用户拒绝也不影响下载；拒绝过之后系统不会再弹） */
  private static async ensureEnabled(ctx: common.UIAbilityContext): Promise<void> {
    try {
      const on: boolean = await notificationManager.isNotificationEnabled();
      if (!on) {
        Logger.i(TAG, '通知未开启，弹一次申请（不同意也照样下载，只是看不到进度）');
        await notificationManager.requestEnableNotification(ctx);
      }
    } catch (err) {
      Logger.w(TAG, `通知开关检查/申请失败：${Logger.errText(err as ESObject)}`);
    }
  }

  /** 点通知回到应用 */
  private static async buildWantAgent(ctx: common.UIAbilityContext): Promise<WantAgent | undefined> {
    try {
      const want: Want = {
        bundleName: ctx.abilityInfo.bundleName,
        abilityName: ctx.abilityInfo.name
      };
      const info: wantAgent.WantAgentInfo = {
        wants: [want],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: 0,
        actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
      };
      return await wantAgent.getWantAgent(info);
    } catch (err) {
      Logger.w(TAG, `WantAgent 构造失败（长时任务申请不了）：${Logger.errText(err as ESObject)}`);
      return undefined;
    }
  }
}
