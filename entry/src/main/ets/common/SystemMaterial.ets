import { hdsMaterial, SystemMaterialParams } from '@kit.UIDesignKit';
import { uiMaterial } from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';
import { Logger } from './Logger';

const TAG: string = 'Material';

/** HDS 组件的系统能力标识；用 `canIUse` 判断，不要用版本号比大小 */
const HDS_SYSCAP: string = 'SystemCapability.UIDesign.HDSComponent.Core';

/**
 * 材质档位。用户可调，也是"设置页能截图反馈设备能力"的抓手。
 */
export enum MaterialTier {
  AUTO = 0,
  /** 精致：最强、最贵 */
  EXQUISITE = 1,
  /** 柔和 */
  GENTLE = 2,
  /** 顺滑：最省 */
  SMOOTH = 3
}

/**
 * 沉浸光感（API 26 `uiMaterial`）与 HDS 系统材质（API 23+ `hdsMaterial`）的统一门禁 + 工厂。
 *
 * ## 两条分支，缺一不可
 *
 * - **HDS 组件**（`HdsNavigation` / `HdsTabs` / `HdsListItem` 等）吃的是
 *   `SystemMaterialParams`，走 `.systemMaterialEffect()` 槽位。
 * - **普通组件**（自定义 Column/Stack 等）吃的是 `uiMaterial.Material`，
 *   走 `.systemMaterial(material)` 属性。
 *
 * 两者在不同设备上可能只有一边可用，所以这里分别探测、分别给值。
 *
 * ## ★ 判据必须用能力探测，不要用版本号
 *
 * - HDS：`canIUse(HDS_SYSCAP) && hdsMaterial.getSystemMaterialTypes().length > 0`
 *   —— 只看 syscap 不够：能力声明存在但设备策略可能返回**空列表**（= 设备没开材质）。
 * - ArkUI：`uiMaterial.isImmersiveMaterialSupported()`。
 *   **不要用 `deviceInfo.apiAvailable('26.0.0')` 当判据** —— 那是"API 存在"而不是
 *   "这台设备真的给了材质"，在关了材质能力的机器上会返回 true，然后属性被静默忽略。
 *
 * ## 返回 undefined 的语义
 *
 * 工厂返回 `undefined` = "**不要设置这个槽位**"，调用方此时必须走自绘玻璃兜底分支；
 * 只有 `uiMaterial.Material.empty` 才是"显式关闭材质"。
 * 把 `undefined` 当"关闭"去用，会让支持材质的设备也失去效果。
 */
export class SystemMaterial {
  static readonly KEY_TIER: string = 'materialTier';

  // ── 低版本安全：禁止在静态初始化里解引用 uiMaterial（API 26）─────────
  //
  // 数值对着 `@ohos.arkui.uiMaterial.d.ts` 抄。原因：`uiMaterial` 在 API < 26 的
  // 设备上整个 namespace 都不存在，而静态字段初始化发生在**模块加载期**、
  // 没有 try/catch 可接 —— 写成 `= uiMaterial.MaterialLevel.SMOOTH` 会在旧设备
  // 上直接崩在启动路径上，报错点还不在业务代码里（兼容改造 15 条告警里的第 1 条）。
  // 所以这里一律用数字常量占位，真值只在 `probeArkUi()` 探测通过之后才取。
  //
  //   MaterialLevel:  EXQUISITE=0 / GENTLE=1 / SMOOTH=2
  //   ImmersiveStyle: ULTRA_THIN=0 / THIN=1 / REGULAR=2 / THICK=3 / ULTRA_THICK=4
  private static readonly LEVEL_EXQUISITE: number = 0;
  private static readonly LEVEL_GENTLE: number = 1;
  private static readonly LEVEL_SMOOTH: number = 2;
  private static readonly STYLE_THIN: number = 1;
  private static readonly STYLE_REGULAR: number = 2;

  private static hdsOk: boolean = false;
  private static hdsProbed: boolean = false;
  private static arkUiOk: boolean = false;
  private static arkUiProbed: boolean = false;
  /** 随系统档位（`uiMaterial.getGlobalMaterialLevel()` 的返回值；探测前用 SMOOTH 占位） */
  private static systemLevel: number = SystemMaterial.LEVEL_SMOOTH;

  private static hdsCache: SystemMaterialParams | undefined = undefined;
  private static hdsCacheTier: number = -1;

  /** 必须在 EntryAbility.onCreate 里调用（早于 loadContent），否则首帧会闪一下默认档 */
  static init(): void {
    const tier: number = SystemMaterial.tierFromPrefs();
    AppStorage.setOrCreate<number>(SystemMaterial.KEY_TIER, tier);
    SystemMaterial.probeHds();
    SystemMaterial.probeArkUi();
    Logger.i(TAG, SystemMaterial.report());
  }

  /** 用户改了档位：更新 AppStorage 并让缓存失效 */
  static setTier(tier: number): void {
    AppStorage.setOrCreate<number>(SystemMaterial.KEY_TIER, tier);
    SystemMaterial.hdsCacheTier = -1;
    SystemMaterial.hdsCache = undefined;
  }

  private static tierFromPrefs(): number {
    // 避免与 Prefs 循环依赖，这里直接读 AppStorage 之外的落地值由调用方（Settings）负责；
    // 冷启动时的默认值由 Prefs 灌入 AppStorage 后再由这里读取。
    const v: number | undefined = AppStorage.get<number>(SystemMaterial.KEY_TIER);
    return v ?? MaterialTier.AUTO;
  }

  // ------------------------------------------------------------ 探测

  private static probeHds(): void {
    if (SystemMaterial.hdsProbed) {
      return;
    }
    SystemMaterial.hdsProbed = true;
    try {
      if (!canIUse(HDS_SYSCAP)) {
        SystemMaterial.hdsOk = false;
        return;
      }
      const types: Array<hdsMaterial.MaterialType> = hdsMaterial.getSystemMaterialTypes();
      SystemMaterial.hdsOk = types !== undefined && types.length > 0;
    } catch (err) {
      SystemMaterial.hdsOk = false;
      Logger.w(TAG, `HDS 材质探测失败：${Logger.errText(err as ESObject)}`);
    }
  }

  private static probeArkUi(): void {
    if (SystemMaterial.arkUiProbed) {
      return;
    }
    SystemMaterial.arkUiProbed = true;
    try {
      SystemMaterial.arkUiOk = uiMaterial.isImmersiveMaterialSupported();
      if (SystemMaterial.arkUiOk) {
        SystemMaterial.systemLevel = uiMaterial.getGlobalMaterialLevel();
      }
    } catch (err) {
      SystemMaterial.arkUiOk = false;
      Logger.w(TAG, `uiMaterial 探测失败：${Logger.errText(err as ESObject)}`);
    }
  }

  static isHdsSupported(): boolean {
    SystemMaterial.probeHds();
    return SystemMaterial.hdsOk;
  }

  static isArkUiMaterialSupported(): boolean {
    SystemMaterial.probeArkUi();
    return SystemMaterial.arkUiOk;
  }

  // ------------------------------------------------------------ HDS 分支

  private static levelFor(tier: number): hdsMaterial.MaterialLevel {
    if (tier === MaterialTier.EXQUISITE) {
      return hdsMaterial.MaterialLevel.EXQUISITE;
    }
    if (tier === MaterialTier.GENTLE) {
      return hdsMaterial.MaterialLevel.GENTLE;
    }
    if (tier === MaterialTier.SMOOTH) {
      return hdsMaterial.MaterialLevel.SMOOTH;
    }
    return hdsMaterial.MaterialLevel.ADAPTIVE;
  }

  /**
   * 给 HDS 组件的 `.systemMaterialEffect()` 槽位。
   * 返回 `undefined` → 调用方走经典模糊兜底。
   */
  static hdsEffect(tier: number): SystemMaterialParams | undefined {
    if (!SystemMaterial.isHdsSupported()) {
      return undefined;
    }
    if (SystemMaterial.hdsCache !== undefined && SystemMaterial.hdsCacheTier === tier) {
      return SystemMaterial.hdsCache;
    }
    try {
      const p: SystemMaterialParams = {
        materialType: hdsMaterial.MaterialType.ADAPTIVE,
        materialLevel: SystemMaterial.levelFor(tier)
      } as SystemMaterialParams;
      SystemMaterial.hdsCache = p;
      SystemMaterial.hdsCacheTier = tier;
      return p;
    } catch (err) {
      // 构造本身也可能抛（能力声明与实际实现不一致）→ 探测结果就地改判，走兜底
      SystemMaterial.hdsOk = false;
      Logger.w(TAG, `构造 SystemMaterialParams 失败，HDS 材质关闭：${Logger.errText(err as ESObject)}`);
      return undefined;
    }
  }

  // ------------------------------------------------------------ ArkUI 分支

  /**
   * 给普通组件的 `.systemMaterial(material)` 属性。
   * 返回 `undefined` → 调用方走自绘玻璃兜底。
   *
   * ★ `style` 形参用 `number`（值位置不引用新枚举）—— 调用方一律走 `STYLE_*`
   *   数字常量；这里在对象字面量里做**唯一一次**类型断言（类型位置，编译期擦除）。
   */
  static uiMaterialFor(style: number, interactive: boolean): uiMaterial.Material | undefined {
    if (!SystemMaterial.isArkUiMaterialSupported()) {
      return undefined;
    }
    try {
      const opts: uiMaterial.ImmersiveOptions = {
        style: style as uiMaterial.ImmersiveStyle,
        interactive: interactive,
        applyShadow: true,
        colorInvert: false,
        // color 传 undefined = 沿用系统默认（Color.White），不要传 null
        lightEffect: { color: undefined } as uiMaterial.LightEffectOptions
      } as uiMaterial.ImmersiveOptions;
      return new uiMaterial.ImmersiveMaterial(opts);
    } catch (err) {
      SystemMaterial.arkUiOk = false;
      Logger.w(TAG, `构造 ImmersiveMaterial 失败：${Logger.errText(err as ESObject)}`);
      return undefined;
    }
  }

  /** 悬浮元素（页签条/播放条）用 THIN，卡片用 REGULAR */
  static uiMaterialThin(interactive: boolean): uiMaterial.Material | undefined {
    return SystemMaterial.uiMaterialFor(SystemMaterial.STYLE_THIN, interactive);
  }

  static uiMaterialRegular(interactive: boolean): uiMaterial.Material | undefined {
    return SystemMaterial.uiMaterialFor(SystemMaterial.STYLE_REGULAR, interactive);
  }

  // ------------------------------------------------------------ 诊断

  /**
   * 一行设备能力摘要。设置页直接展示这个字符串 ——
   * 用户截图就能让我们知道"这台机器到底给不给材质"，比远程猜有用得多。
   */
  static report(): string {
    SystemMaterial.probeHds();
    SystemMaterial.probeArkUi();
    const tier: number = AppStorage.get<number>(SystemMaterial.KEY_TIER) ?? MaterialTier.AUTO;
    return `材质诊断 档位=${SystemMaterial.tierName(tier)}`
      + ` HDS=${SystemMaterial.hdsOk ? '可用' : '不可用'}`
      + ` HDS档=${SystemMaterial.hdsTypesText()}`
      + ` uiMaterial=${SystemMaterial.arkUiOk ? '可用' : '不可用'}`
      + ` uiMaterial档=${SystemMaterial.systemLevelName()}`
      + ` 设备=${SystemMaterial.deviceTypeSafe()}`;
  }

  /**
   * HDS 实际给出的材质类型。
   *
   * ★ 这一项和 `uiMaterial` 那一项**必须分开看**：两条分支的可用性互相独立。
   *   本机实测就是这样一种组合 —— HDS 报了材质类型（HDS 组件的顶栏/页签条能吃系统材质），
   *   但 `uiMaterial.isImmersiveMaterialSupported()` 为 false
   *   （官方注释写明它 "is defined by the device and cannot be modified"）。
   *   只打一个"材质可用/不可用"的汇总会让人误以为整个材质链路都废了。
   */
  private static hdsTypesText(): string {
    try {
      if (!canIUse(HDS_SYSCAP)) {
        return '-';
      }
      const types: Array<hdsMaterial.MaterialType> = hdsMaterial.getSystemMaterialTypes();
      if (types === undefined || types.length === 0) {
        return '空';
      }
      const names: Array<string> = [];
      for (let i = 0; i < types.length; i++) {
        names.push(SystemMaterial.hdsTypeName(types[i]));
      }
      return names.join('/');
    } catch (err) {
      return '异常';
    }
  }

  private static hdsTypeName(t: hdsMaterial.MaterialType): string {
    if (t === hdsMaterial.MaterialType.ADAPTIVE) {
      return '自适应';
    }
    if (t === hdsMaterial.MaterialType.IMMERSIVE) {
      return '沉浸';
    }
    if (t === hdsMaterial.MaterialType.NONE) {
      return '无';
    }
    return `${t}`;
  }

  static tierName(tier: number): string {
    if (tier === MaterialTier.EXQUISITE) {
      return '精致';
    }
    if (tier === MaterialTier.GENTLE) {
      return '柔和';
    }
    if (tier === MaterialTier.SMOOTH) {
      return '顺滑';
    }
    return '随系统';
  }

  private static systemLevelName(): string {
    if (!SystemMaterial.arkUiOk) {
      return '-';
    }
    // 数字常量比较（值位置不引用新枚举）；`arkUiOk` 为真说明探测已过、真值已取
    const v: number = SystemMaterial.systemLevel;
    if (v === SystemMaterial.LEVEL_EXQUISITE) {
      return '精致';
    }
    if (v === SystemMaterial.LEVEL_GENTLE) {
      return '柔和';
    }
    return '顺滑';
  }

  private static deviceTypeSafe(): string {
    try {
      return deviceInfo.deviceType;
    } catch (err) {
      return 'unknown';
    }
  }
}