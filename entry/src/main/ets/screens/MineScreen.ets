import { bundleManager } from '@kit.AbilityKit';
import { promptAction } from '@kit.ArkUI';
import { Credentials } from '../api/Headers';
import { Api, ApiResult } from '../api/CopyApi';
import { LocalLibrary, LocalRecord } from '../state/Store';
import { Ui } from '../common/Ui';
import { Logger } from '../common/Logger';
import { ImmersiveWindow } from '../common/ImmersiveWindow';
import { Routes, ListKind, ListParam } from '../navigation/Routes';
import { TopSpacer, BottomSpacer, SectionHeader } from '../components/StateViews';

const TAG: string = 'Mine';

/**
 * 我的。
 *
 * 这一页刻意只收入口与本地计数，不放任何需要登录才能取的数据：
 * 未登录是默认状态，页面的第一眼必须是完整的，而不是一进去就 401。
 */
@Component
export struct MineScreen {
  stack: NavPathStack = new NavPathStack();
  /** 切到书架 tab（由 Index 传入；书架是 tab 不是路由，不能 pushPath） */
  goLibrary: (tab: number) => void = (tab: number) => {};

  @StorageProp(ImmersiveWindow.KEY_TOP) topInset: number = 0;
  @StorageProp(ImmersiveWindow.KEY_BOTTOM) bottomInset: number = 0;
  /**
   * 本地订阅 / 历史的条数。
   *
   * 这两个 `@StorageProp` 只当**变更信号**用：计数器本身不出现在界面上。
   * 为了让"数字会不会自己更新"不依赖"未被 build() 读到的变量改了算不算数"这种
   * 框架细节，收到信号后把真实条数写进 `@State`，界面读 `@State` ——
   * 与 `LibraryScreen` 的 `@Watch('onShelfChanged')` 是同一招。
   */
  @StorageProp(LocalLibrary.APP_COLLECT) @Watch('onLibraryChanged') collectVersion: number = 0;
  @StorageProp(LocalLibrary.APP_HISTORY) @Watch('onLibraryChanged') historyVersion: number = 0;
  @State private collectCount: number = 0;
  @State private historyCount: number = 0;
  /**
   * 登录态必须**直接在 build() 里读**，否则不刷新。
   *
   * 历史写法是 `@StorageProp('authVersion') authVersion: number` 这个计数器，加一个
   * 从不被 build() 读到的变量，登录成功后计数器 +1 也顶不动重绘 —— 用户报的
   * "登录成功了但卡片还是游客态、得杀掉重进"就是这个。现在读 token/用户名本身。
   */
  @StorageLink(Credentials.APP_TOKEN) authToken: string = '';
  @StorageLink(Credentials.APP_NAME) authUser: string = '';

  @State private version: string = '1.0.0';

  aboutToAppear(): void {
    Logger.i(TAG, '进入我的页');
    try {
      const info: bundleManager.BundleInfo =
        bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      this.version = info.versionName;
    } catch (err) {
      Logger.w(TAG, `读取版本号失败：${Logger.errText(err as ESObject)}`);
    }
    this.onLibraryChanged();
  }

  private onLibraryChanged(): void {
    this.collectCount = LocalLibrary.collectList().length;
    this.historyCount = LocalLibrary.historyList().length;
  }

  private loggedIn(): boolean {
    return this.authToken.length > 0;
  }

  /**
   * 打开一个**必须登录**的云端列表。
   *
   * ★ 未登录时不要去请求再让页面显示 401：那会把页面第一眼变成错误页。
   *   这里拦截在入口，给出"登录后可用"的原话，用户点一下就去了登录页。
   */
  private goCloud(kind: number, title: string): void {
    if (!this.loggedIn()) {
      promptAction.showToast({ message: $r('app.string.library_need_login'), duration: 2000 });
      return;
    }
    const p: ListParam = new ListParam();
    p.kind = kind;
    p.title = title;
    this.stack.pushPath({ name: Routes.LIST, param: p });
  }

  private async doLogout(): Promise<void> {
    const res: promptAction.ShowDialogSuccessResponse = await promptAction.showDialog({
      title: $r('app.string.mine_logout'),
      message: $r('app.string.mine_logout_msg'),
      buttons: [
        { text: $r('app.string.common_cancel'), color: '#666666' },
        { text: $r('app.string.common_confirm'), color: '#E85A7A' }
      ]
    });
    if (res.index !== 1) {
      return;
    }
    // 服务端登出是"尽力而为"：本地 token 无论如何都要清掉，
    // 不能因为这一发失败（离线、token 已过期）就让用户退不出去。
    const r: ApiResult = await Api.logout();
    if (!r.ok) {
      Logger.w(TAG, `服务端登出未成功（不影响本地退出）：${r.diag}`);
    }
    // `Credentials.clear()` 内部会把 AppStorage 里的 token/用户名一并清空，
    // 绑了 `@StorageLink` 的界面（本页的账号卡片）当帧就会翻回游客态。
    Credentials.clear();
    Logger.i(TAG, '已退出登录');
  }

  @Builder
  entryRow(symbol: Resource, label: ResourceStr, value: string, onTap: () => void) {
    Row({ space: Ui.SPACE_MD }) {
      SymbolGlyph(symbol)
        .fontSize(20)
        .fontColor([$r('app.color.text_secondary')])
      Text(label)
        .fontSize(Ui.FONT_BODY)
        .fontColor($r('app.color.text_primary'))
        .layoutWeight(1)
      if (value.length > 0) {
        Text(value)
          .fontSize(Ui.FONT_BODY)
          .fontColor($r('app.color.text_tertiary'))
      }
      SymbolGlyph($r('sys.symbol.chevron_right'))
        .fontSize(14)
        .fontColor([$r('app.color.text_tertiary')])
    }
    .width('100%')
    .height(52)
    .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD })
    .onClick(onTap)
  }

  build() {
    Column() {
      List({ space: 0 }) {
        ListItem() {
          TopSpacer({ gap: this.topInset + Ui.TITLE_BAR_H })
        }

        // 账号卡片
        ListItem() {
          Row({ space: Ui.SPACE_MD }) {
            Column() {
              SymbolGlyph(this.loggedIn() ? $r('sys.symbol.person_fill') : $r('sys.symbol.person'))
                .fontSize(28)
                .fontColor([this.loggedIn() ? $r('app.color.on_brand') : $r('app.color.text_tertiary')])
            }
            .width(56)
            .height(56)
            .borderRadius(28)
            .backgroundColor(this.loggedIn() ? $r('app.color.brand_primary') : $r('app.color.tag_bg'))
            .justifyContent(FlexAlign.Center)

            Column({ space: 4 }) {
              Text(this.loggedIn() ? this.authUser : $r('app.string.mine_guest'))
                .fontSize(Ui.FONT_TITLE)
                .fontWeight(FontWeight.Bold)
                .fontColor($r('app.color.text_primary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              Text(this.loggedIn() ? $r('app.string.mine_logged_in') : $r('app.string.mine_login_hint'))
                .fontSize(Ui.FONT_CAPTION)
                .fontColor($r('app.color.text_secondary'))
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)

            if (this.loggedIn()) {
              Text($r('app.string.mine_logout'))
                .fontSize(Ui.FONT_CAPTION)
                .fontColor($r('app.color.danger'))
                .padding({ left: 12, right: 12, top: 6, bottom: 6 })
                .borderRadius(14)
                .backgroundColor($r('app.color.tag_bg'))
                .onClick(() => {
                  this.doLogout();
                })
            } else {
              Text($r('app.string.login_submit'))
                .fontSize(Ui.FONT_CAPTION)
                .fontColor($r('app.color.on_brand'))
                .padding({ left: 16, right: 16, top: 7, bottom: 7 })
                .borderRadius(16)
                .backgroundColor($r('app.color.brand_primary'))
                .onClick(() => {
                  this.stack.pushPath({ name: Routes.LOGIN, param: '' });
                })
            }
          }
          .width('100%')
          .padding(Ui.SPACE_LG)
          .borderRadius(Ui.RADIUS_LG)
          .backgroundColor($r('app.color.surface_card'))
        }
        // 水平内缩必须做在 ListItem（容器）的 padding 上，不能做在卡片的 margin 上：
        // 卡片自己的 width('100%') 是按父容器内容宽度解析的，再把 margin 加在外面，
        // 总宽就变成「父宽 + 左右 margin」，右边会溢出正好一个 PAGE_PAD 贴到屏幕边。
        .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD })

        ListItem() {
          SectionHeader({ title: $r('app.string.mine_group_browse') })
            .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD })
        }

        ListItem() {
          Column() {
            this.entryRow($r('sys.symbol.bookmark'), $r('app.string.mine_local_collect'),
              `${this.collectCount}`, () => {
                this.goLibrary(0);
              })
            Divider().color($r('app.color.divider_color')).margin({ left: Ui.PAGE_PAD })
            this.entryRow($r('sys.symbol.clock'), $r('app.string.library_tab_history'),
              `${this.historyCount}`, () => {
                this.goLibrary(1);
              })
            Divider().color($r('app.color.divider_color')).margin({ left: Ui.PAGE_PAD })
            this.entryRow($r('sys.symbol.icloud'), $r('app.string.mine_cloud_collect'), '', () => {
              this.goCloud(ListKind.COLLECT, '云端订阅');
            })
            Divider().color($r('app.color.divider_color')).margin({ left: Ui.PAGE_PAD })
            this.entryRow($r('sys.symbol.icloud_badge_arrow_2_circlepath'),
              $r('app.string.mine_cloud_history'), '', () => {
                this.goCloud(ListKind.CLOUD_HISTORY, '云端历史');
              })
          }
          .width('100%')
          .borderRadius(Ui.RADIUS_LG)
          .backgroundColor($r('app.color.surface_card'))
          .clip(true)
        }
        .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD })

        ListItem() {
          SectionHeader({ title: $r('app.string.mine_group_app') })
            .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD })
        }

        ListItem() {
          Column() {
            this.entryRow($r('sys.symbol.gearshape'), $r('app.string.action_settings'), '', () => {
              this.stack.pushPath({ name: Routes.SETTINGS, param: '' });
            })
            Divider().color($r('app.color.divider_color')).margin({ left: Ui.PAGE_PAD })
            this.entryRow($r('sys.symbol.info_circle'), $r('app.string.mine_version'), this.version, () => {})
          }
          .width('100%')
          .borderRadius(Ui.RADIUS_LG)
          .backgroundColor($r('app.color.surface_card'))
          .clip(true)
        }
        .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD })

        ListItem() {
          Text($r('app.string.settings_about_desc'))
            .fontSize(Ui.FONT_CAPTION)
            .fontColor($r('app.color.text_tertiary'))
            .textAlign(TextAlign.Center)
            .width('100%')
            .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD, top: Ui.SPACE_XL })
        }

        ListItem() {
          BottomSpacer({ gap: this.bottomInset + Ui.TAB_BAR_H + Ui.TAB_BOTTOM_GAP + Ui.CONTENT_END_EXTRA })
        }
      }
      .width('100%')
      .height('100%')
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
    }
    .width('100%')
    .height('100%')
  }
}
