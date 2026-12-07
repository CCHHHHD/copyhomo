import { AbilityConstant, ConfigurationConstant, Configuration, UIAbility, Want, common } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { Logger } from '../common/Logger';
import { Prefs } from '../common/Prefs';
import { ImmersiveWindow } from '../common/ImmersiveWindow';
import { SystemMaterial } from '../common/SystemMaterial';
import { HostPool } from '../api/HostPool';
import { Credentials } from '../api/Headers';
import { AppSettings, SearchHistory, LocalLibrary, SrProgress } from '../state/Store';
import { Downloads } from '../state/Downloads';
import { Follow } from '../state/Follow';
import { Bookmarks } from '../state/Bookmarks';
import { SrEngine } from '../common/SrEngine';
import { RotateHintController } from '../components/RotateHint';

const TAG: string = 'EntryAbility';

export default class EntryAbility extends UIAbility {
  private dark: boolean = false;

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    // ★ 顺序不能乱：所有 init 必须在 windowStage.loadContent 之前完成。
    //   否则首帧会先按默认档（默认主题 / 默认材质档位）渲染一次，
    //   表现是"进页面闪一下再变成用户设置的样子"。
    Prefs.init(this.context);
    // 日志：先登记落盘路径；是否真正开启由用户的「日志记录」开关决定（默认关、零采集）
    Logger.initPersist(this.context);
    AppSettings.init();
    Logger.setEnabled(AppSettings.logEnabled());
    // ★ 主题必须在这里落一次：`setColorMode` 只作用于当前进程，不是持久化设置。
    //   漏掉这一步，用户选了"深色"、重启后又变回浅色，而 Prefs 里明明存着 2，
    //   现象很像"设置没保存"。必须早于 `this.isDark()`，让系统栏前景色一次就取对。
    try {
      AppSettings.applyThemeColorMode(this.context.getApplicationContext());
    } catch (err) {
      Logger.w(TAG, `主题恢复失败：${Logger.errText(err as ESObject)}`);
    }
    SystemMaterial.init();
    Credentials.load();
    HostPool.init();
    SearchHistory.init();
    LocalLibrary.init();
    // 超分版的阅读进度（独立表，见 `SrProgress`）
    SrProgress.init();
    // 追更（订阅上的"更新了几话"）与书签（经典场景标记），都是纯本地表
    Follow.init();
    Bookmarks.init();
    // 下载库（需要 filesDir 建沙箱目录；阅读页/书架页都会用到）
    Downloads.init(this.context);
    // ★ 把 UIAbilityContext 存进 AppStorage：超分队列（纯静态类、拿不到组件上下文）
    //   要靠它申请长时任务 / 发通知（见 `state/SrNotify.ets`）。
    try {
      AppStorage.setOrCreate<common.UIAbilityContext>('cmhAbilityContext', this.context);
    } catch (err) {
      Logger.w(TAG, `上下文寄存失败（超分将无法申请长时任务）：${Logger.errText(err as ESObject)}`);
    }
    this.dark = this.isDark();
    Logger.i(TAG, `启动完成 dark=${this.dark} 主机=${HostPool.list().length} 台`);
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    try {
      const win: window.Window = windowStage.getMainWindowSync();
      ImmersiveWindow.init(win);
      ImmersiveWindow.setTransparentBars();
      ImmersiveWindow.applyBarContentColor(this.dark);
    } catch (err) {
      // 拿不到主窗口就跳过沉浸式，但**仍然要 loadContent** —— 不能因此白屏
      Logger.e(TAG, `沉浸窗口初始化失败，跳过沉浸式：${Logger.errText(err as ESObject)}`);
    }

    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        // 1003 = 找不到页面，通常是 module.json5 的 "pages": "$profile:main_pages" 没配好
        Logger.e(TAG, `loadContent 失败 code=${err.code} msg=${err.message}`);
        return;
      }
      Logger.i(TAG, 'loadContent 成功');
      // 网络空闲时再刷新主机列表：不阻塞首帧
      HostPool.refresh().then((ok: boolean) => {
        Logger.i(TAG, `主机列表刷新 ${ok ? '成功' : '失败（保留原列表）'}，共 ${HostPool.list().length} 台`);
      });
    });
  }

  onConfigurationUpdate(newConfig: Configuration): void {
    try {
      const dark: boolean = newConfig.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
      this.dark = dark;
      ImmersiveWindow.applyBarContentColor(dark);
      // ★ 这里只同步系统栏前景色，**不要**调 setColorMode —— 会在配置回调里递归触发
    } catch (err) {
      Logger.w(TAG, `主题变更处理失败：${Logger.errText(err as ESObject)}`);
    }
  }

  onWindowStageDestroy(): void {
    Logger.i(TAG, '窗口销毁');
  }

  onForeground(): void {
    // ★ 手动旋转按钮：回前台才注册重力采样，切后台必注销（文档 §1 硬要求）。
    //   应用级启停而非页面级 —— 阅读页没有可靠的 onHidden，且两个页面各建一套
    //   会同时跑两份传感器、互相抢方向（见 components/RotateHint.ets）。
    RotateHintController.start();
    // ★ v9.1：前后台要能在日志里分开 —— 后台 CPU 会被系统限流，超分的"卡"与"慢"会明显放大
    SrEngine.setForeground(true);
    // 把"回到前台"这个消息传给阅读页：切后台/回前台时图片框架会重建渲染节点，
    // 真机上出现过"图重新画出来了、`onComplete` 不再回调"（转圈不消失、横排还缩不了）。
    // 阅读页自己没有 onPageShow 之类的重入点，只能靠这个令牌触发本地页自查
    // （见 `screens/ReaderPage.ets` 的 `onFgTick` / `verifyLocal`）。
    try {
      AppStorage.setOrCreate<number>('cmhFgTick', Date.now());
    } catch (err) {
      Logger.w(TAG, `前台令牌写入失败：${Logger.errText(err as ESObject)}`);
    }
  }

  onBackground(): void {
    // 应用进后台：注销重力监听 + 收起按钮，不持续采样耗电。
    RotateHintController.stop();
    // preferences 每次 put 都已 flushSync，这里没有额外要落盘的东西
    // ★ v9.1：只登记"已经到后台"，超分照跑（长时任务保证不被杀），但速度会被系统压下来
    SrEngine.setForeground(false);
  }

  onDestroy(): void {
  }

  private isDark(): boolean {
    try {
      return this.context.config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    } catch (err) {
      return false;
    }
  }
}