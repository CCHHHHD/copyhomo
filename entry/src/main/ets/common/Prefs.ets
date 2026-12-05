import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { Logger } from './Logger';

const TAG: string = 'Prefs';
/** 存储文件名（落在应用沙箱 `haps/entry/preferences/copy_settings`） */
const STORE: string = 'copy_settings';

/**
 * 本地键值持久化（`@kit.ArkData` 的 preferences，**同步**接口）。
 *
 * ## ★ 为什么不用 `PersistentStorage`
 *
 * 同一台模拟器上实测过：`PersistentStorage` **写能落盘、冷启动读不回来** ——
 * 开机时 `persistProp(KEY, 默认值)` 会把**默认值覆盖写回磁盘**，于是主题/材质档位/
 * 图片清晰度这些设置全都是"改了记不住"。
 * 所以这里直接用 preferences 的 `getSync` / `putSync` / `flushSync`，
 * 响应式仍然交给 AppStorage：Prefs 只管"落盘那一层"。
 *
 * ## 用法
 *
 * `Prefs.init(context)` 必须在任何读写之前调用一次（`EntryAbility.onCreate`，
 * 早于 `loadContent`），之后各模块在 `init()` 里读、在 setter 里写。
 */
export class Prefs {
  private static store: preferences.Preferences | undefined = undefined;

  /** 必须在任何读写之前调用（EntryAbility.onCreate，早于 loadContent） */
  static init(ctx: common.UIAbilityContext): void {
    if (Prefs.store !== undefined) {
      return;
    }
    try {
      Prefs.store = preferences.getPreferencesSync(ctx, { name: STORE } as preferences.Options);
      Logger.i(TAG, '本地键值库就绪');
    } catch (err) {
      Prefs.store = undefined;
      Logger.w(TAG, `打开失败，之后读写按"无持久化"处理：${Logger.errText(err as ESObject)}`);
    }
  }

  static isReady(): boolean {
    return Prefs.store !== undefined;
  }

  // ---------------------------------------------------------------- 读

  static getNumber(key: string, def: number): number {
    const v: preferences.ValueType = Prefs.raw(key, def);
    return typeof v === 'number' ? v as number : def;
  }

  static getBool(key: string, def: boolean): boolean {
    const v: preferences.ValueType = Prefs.raw(key, def);
    return typeof v === 'boolean' ? v as boolean : def;
  }

  static getString(key: string, def: string): string {
    const v: preferences.ValueType = Prefs.raw(key, def);
    return typeof v === 'string' ? v as string : def;
  }

  private static raw(key: string, def: preferences.ValueType): preferences.ValueType {
    const s: preferences.Preferences | undefined = Prefs.store;
    if (s === undefined) {
      return def;
    }
    try {
      return s.getSync(key, def);
    } catch (err) {
      Logger.w(TAG, `读 ${key} 失败，用默认值：${Logger.errText(err as ESObject)}`);
      return def;
    }
  }

  // ---------------------------------------------------------------- 写

  static putNumber(key: string, v: number): void {
    Prefs.put(key, v);
  }

  static putBool(key: string, v: boolean): void {
    Prefs.put(key, v);
  }

  static putString(key: string, v: string): void {
    Prefs.put(key, v);
  }

  private static put(key: string, v: preferences.ValueType): void {
    const s: preferences.Preferences | undefined = Prefs.store;
    if (s === undefined) {
      Logger.w(TAG, `${key} 未落盘（键值库未就绪）`);
      return;
    }
    try {
      s.putSync(key, v);
      s.flushSync();
    } catch (err) {
      Logger.w(TAG, `写 ${key} 失败：${Logger.errText(err as ESObject)}`);
    }
  }
}