import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { notificationManager } from '@kit.NotificationKit';
import { common, wantAgent, WantAgent, Want } from '@kit.AbilityKit';
import { Logger } from '../common/Logger';

const TAG: string = 'SrNotify';

/**
 * 超分期间：申请**长时任务**（切后台不被冻结/杀掉）+ 在**通知栏显示进度**。
 *
 * 为什么是 dataTransfer：长时任务里只有它同时给"保活 + 通知栏进度条"
 * （taskKeeping 只对 2in1 开放；MODE_SPECIAL_SCENARIO_PROCESSING 要 ACL 受限权限、
 * 且只能配纯文本通知没有进度条）。模块里已声明
 * `backgroundModes: ["dataTransfer"]` 与 `ohos.permission.KEEP_BACKGROUND_RUNNING`
 * （system_grant + normal ⇒ 装机即授予，不弹窗、不需要 ACL/审批）。
 *
 * 进度条怎么来（官方 dataTransfer 示例的做法）：
 * `startBackgroundRunning` 成功后系统会挂一条 dataTransfer 常驻通知，返回的
 * `ContinuousTaskNotification.notificationId` **就是用来更新进度的那个 id**
 * （官方注释逐字："对于上传下载类的长时任务，应用可以使用 res 中返回的
 * notificationId 来更新通知，比如发送带进度条的模板通知"）。三方应用不能**创建**
 * 实况窗，但可以**更新系统代理创建的那条**，所以顺序必须先是长时任务、再 publish：
 *   content.notificationContentType = NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW
 *   content.systemLiveView = { typeCode: 8, title, text }
 *   notificationSlotType = SlotType.LIVE_VIEW
 *   template = { name: 'downloadTemplate', data: { title, fileName, progressValue } }
 * 进度环由 `downloadTemplate` 渲染，**不需要 AGC 实况窗权益**。
 * ⚠️ `progressValue` 官方口径 0–100，**≥100 进度环直接消失**（表示完成）⇒
 * 运行中一律钳在 1..99，收尾单独发一条"完成"通知。
 *
 * 兜底（真实设备上 publish 可能报 1600004 通知被禁用 / 1600020 / 202 等）：
 * 一切失败都只记日志并退回"自建纯文本通知"（同 id 反复 publish 即更新效果），
 * **绝不影响超分本身**。
 *
 * ⚠️ 不要用 `updateBackgroundRunning` 保活：d.ts 明写"若要更新的长时任务或指定类型
 * 包含数据传输类型，则返回失败"。10 分钟不更新进度会被系统取消，所以这里改用
 * "每 5 分钟即使进度没变也重发一次进度通知"当心跳。
 *
 * ⚠️ 用户划掉通知栏里那条消息 = 系统自动停止长时任务（`on('continuousTaskCancel')`，
 * API 15+）。这里注册回调：还在超分就尝试重新申请一次，并记日志。
 */
export class SrNotify {
  /** 自建兜底通知的 ID（与系统那条 dataTransfer 通知不是同一条） */
  private static readonly NOTIFY_ID: number = 4213671;
  /** 实况窗模板名（三方通知模板只支持这一个） */
  private static readonly TPL_NAME: string = 'downloadTemplate';
  /** 实况窗模板号：官方 dataTransfer 示例用的是 8 */
  private static readonly TPL_TYPE_CODE: number = 8;
  private static readonly CTX_KEY: string = 'cmhAbilityContext';
  /** 通知更新最小间隔（毫秒） */
  private static readonly MIN_GAP: number = 700;
  /** 保活心跳：10 分钟不更新会被系统取消，留一倍余量 */
  private static readonly KEEP_GAP: number = 300000;

  private static taskId: number = -1;
  private static sysId: number = -1;
  private static active: boolean = false;
  /** 实况窗进度可用（一旦失败就永久回退自建通知） */
  private static tplOk: boolean = false;
  private static useOwn: boolean = false;
  private static lastPub: number = 0;
  private static lastKeep: number = 0;
  /** 当前任务的展示文案（心跳重发时用） */
  private static label: string = '';
  private static total: number = 0;
  private static done: number = 0;
  /** 后台被系统唤醒重申请：只试一次，避免和用户拔河 */
  private static retried: boolean = false;
  private static cancelCb: ((info: backgroundTaskManager.ContinuousTaskCancelInfo) => void) | undefined = undefined;

  static isActive(): boolean {
    return SrNotify.active;
  }

  private static context(): common.UIAbilityContext | undefined {
    try {
      return AppStorage.get<common.UIAbilityContext>(SrNotify.CTX_KEY);
    } catch (err) {
      return undefined;
    }
  }

  /** 开始一批超分：申请长时任务 + 发第一条进度通知 */
  static async begin(label: string, total: number): Promise<void> {
    const ctx: common.UIAbilityContext | undefined = SrNotify.context();
    if (ctx === undefined) {
      Logger.w(TAG, '拿不到 UIAbilityContext，跳过长时任务与通知（切后台可能被冻结）');
      return;
    }
    SrNotify.label = label;
    SrNotify.total = total;
    SrNotify.done = 0;
    SrNotify.retried = false;
    SrNotify.tplOk = false;
    SrNotify.useOwn = false;
    SrNotify.lastPub = 0;
    SrNotify.lastKeep = Date.now();
    await SrNotify.ensureEnabled(ctx);
    await SrNotify.requestTask(ctx);
    await SrNotify.publishProgress(true);
  }

  /** 申请长时任务（含失败日志与取消回调注册） */
  private static async requestTask(ctx: common.UIAbilityContext): Promise<void> {
    try {
      const wa: WantAgent | undefined = await SrNotify.buildWantAgent(ctx);
      if (wa === undefined) {
        return;
      }
      const modes: string[] = ['dataTransfer'];
      const ctn: backgroundTaskManager.ContinuousTaskNotification =
        await backgroundTaskManager.startBackgroundRunning(ctx, modes, wa);
      SrNotify.taskId = ctn.continuousTaskId ?? -1;
      SrNotify.sysId = ctn.notificationId;
      SrNotify.active = true;
      Logger.i(TAG, `长时任务已申请：任务 id=${SrNotify.taskId}，进度通知 id=${SrNotify.sysId}`
        + `（槽 ${ctn.slotType}，类型 ${ctn.contentType}）`);
      SrNotify.registerCancel(ctx);
    } catch (err) {
      Logger.w(TAG, `长时任务申请失败（超分照跑，但切后台可能被杀）：${Logger.errText(err as ESObject)}`);
    }
  }

  /** 用户划掉通知 = 任务被系统取消：还在超分就补申请一次 */
  private static registerCancel(ctx: common.UIAbilityContext): void {
    if (SrNotify.cancelCb !== undefined) {
      return;
    }
    SrNotify.cancelCb = (info: backgroundTaskManager.ContinuousTaskCancelInfo): void => {
      Logger.w(TAG, `长时任务被取消（原因 ${info.reason}，任务 id ${info.id}）`
        + (SrNotify.active ? '：超分仍在跑，尝试重新申请' : ''));
      SrNotify.active = false;
      SrNotify.sysId = -1;
      if (SrNotify.retried) {
        SrNotify.useOwn = true;
        return;
      }
      SrNotify.retried = true;
      SrNotify.requestTask(ctx).then((): void => {
        SrNotify.publishProgress(true);
      });
    };
    try {
      backgroundTaskManager.on('continuousTaskCancel', SrNotify.cancelCb);
    } catch (err) {
      Logger.w(TAG, `取消回调注册失败（真机 API 15 才有；不影响超分）：${Logger.errText(err as ESObject)}`);
    }
  }

  /** 进度更新（调用方每页调一次即可，内部节流 + 心跳） */
  static async progress(done: number, total: number, label: string): Promise<void> {
    if (!SrNotify.active && !SrNotify.useOwn) {
      return;
    }
    SrNotify.done = done;
    SrNotify.total = total;
    SrNotify.label = label;
    const now: number = Date.now();
    const stale: boolean = now - SrNotify.lastKeep >= SrNotify.KEEP_GAP;
    if (now - SrNotify.lastPub >= SrNotify.MIN_GAP || stale) {
      await SrNotify.publishProgress(stale);
    }
  }

  /** 发一条进度通知：优先实况窗模板，失败退回自建纯文本 */
  private static async publishProgress(force: boolean): Promise<void> {
    if (!SrNotify.active && !SrNotify.useOwn) {
      return;
    }
    const now: number = Date.now();
    if (!force && now - SrNotify.lastPub < SrNotify.MIN_GAP) {
      return;
    }
    SrNotify.lastPub = now;
    SrNotify.lastKeep = now;
    const total: number = SrNotify.total;
    const done: number = SrNotify.done;
    const pctText: number = total > 0 ? Math.round(done * 100 / total) : 0;
    // 进度环用 1..99（≥100 环会消失）；纯文本兜底用真实百分比
    const ring: number = Math.min(99, Math.max(1, pctText));
    if (SrNotify.active && SrNotify.sysId >= 0 && !SrNotify.useOwn) {
      const ok: boolean = await SrNotify.publishTemplate(SrNotify.sysId, ring, pctText);
      if (ok) {
        SrNotify.tplOk = true;
        return;
      }
      SrNotify.tplOk = false;
      SrNotify.useOwn = true;
      Logger.w(TAG, '实况窗进度不可用，改用自建通知显示进度');
    }
    await SrNotify.publishOwn(pctText);
  }

  /** 用系统那条 dataTransfer 通知的 id 发实况窗模板（带进度环） */
  private static async publishTemplate(id: number, ring: number, pctText: number): Promise<boolean> {
    try {
      const tplData: Record<string, Object> = {
        'title': `超分中：${SrNotify.label}`,
        'fileName': `第 ${SrNotify.done}/${SrNotify.total} 页 · ${pctText}%`,
        'progressValue': ring
      };
      const tpl: notificationManager.NotificationTemplate = {
        name: SrNotify.TPL_NAME,
        data: tplData
      };
      const content: notificationManager.NotificationContent = {
        notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW,
        systemLiveView: {
          typeCode: SrNotify.TPL_TYPE_CODE,
          title: `超分中：${SrNotify.label}`,
          text: `第 ${SrNotify.done}/${SrNotify.total} 页 · ${pctText}%`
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
          title: `超分中：${SrNotify.label}`,
          text: `第 ${SrNotify.done}/${SrNotify.total} 页 · ${pctText}%`,
          additionalText: '保持后台运行，完成后会自动通知'
        }
      };
      const req: notificationManager.NotificationRequest = {
        id: SrNotify.NOTIFY_ID,
        content: content,
        notificationSlotType: notificationManager.SlotType.SERVICE_INFORMATION
      };
      await notificationManager.publish(req);
    } catch (err) {
      Logger.w(TAG, `进度通知发送失败（不影响超分）：${Logger.errText(err as ESObject)}`);
    }
  }

  /** 一批超分结束：发结果通知 + 释放长时任务（不释放会被系统强杀） */
  static async end(ok: boolean, text: string): Promise<void> {
    SrNotify.active = false;
    try {
      const content: notificationManager.NotificationContent = {
        notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
        normal: {
          title: ok ? '超分完成' : '超分结束',
          text: text
        }
      };
      const req: notificationManager.NotificationRequest = {
        id: SrNotify.NOTIFY_ID,
        content: content,
        notificationSlotType: notificationManager.SlotType.SERVICE_INFORMATION
      };
      await notificationManager.publish(req);
    } catch (err) {
      Logger.w(TAG, `结束通知发送失败：${Logger.errText(err as ESObject)}`);
    }
    if (SrNotify.cancelCb !== undefined) {
      try {
        backgroundTaskManager.off('continuousTaskCancel', SrNotify.cancelCb);
      } catch (err) {
        Logger.w(TAG, `取消回调注销失败：${Logger.errText(err as ESObject)}`);
      }
      SrNotify.cancelCb = undefined;
    }
    const ctx: common.UIAbilityContext | undefined = SrNotify.context();
    if (ctx !== undefined) {
      try {
        await backgroundTaskManager.stopBackgroundRunning(ctx);
        Logger.i(TAG, `长时任务已释放（任务 id=${SrNotify.taskId}）`);
      } catch (err) {
        Logger.w(TAG, `长时任务释放失败：${Logger.errText(err as ESObject)}`);
      }
    }
    SrNotify.taskId = -1;
    SrNotify.sysId = -1;
    SrNotify.useOwn = false;
    SrNotify.tplOk = false;
    SrNotify.lastPub = 0;
  }

  /** 通知没开就先申请（用户拒绝也不影响超分；拒绝过之后系统不会再弹） */
  private static async ensureEnabled(ctx: common.UIAbilityContext): Promise<void> {
    try {
      const on: boolean = await notificationManager.isNotificationEnabled();
      if (!on) {
        Logger.i(TAG, '通知未开启，弹一次申请（不同意也照样超分，只是看不到进度）');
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
