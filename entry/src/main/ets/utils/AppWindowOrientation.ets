import { window } from '@kit.ArkUI';

/**
 * 应用声明的方向策略：转完后「交还系统」时恢复到这里。
 *
 * ★ 必须与 `module.json5` 里 ability 的
 *   `"orientation": "auto_rotation_unspecified"` 保持一致 ——
 *   那意味着「跟随传感器，但受控制中心旋转锁定开关约束」。
 *   资料库模板里折叠屏返回 `AUTO_ROTATION_RESTRICTED`、其余 `FOLLOW_DESKTOP`
 *   是另一个应用的启动策略，照搬会导致转完后行为与系统锁定状态不一致。
 */
export function appWindowOrientation(): window.Orientation {
  return window.Orientation.AUTO_ROTATION_UNSPECIFIED;
}
