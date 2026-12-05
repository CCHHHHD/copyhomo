import { Api } from '../api/CopyApi';
import { Credentials, Headers } from '../api/Headers';
import { HdsNavDestination, HdsNavDestinationTitleMode } from '@kit.UIDesignKit';
import { Ui } from '../common/Ui';
import { Logger } from '../common/Logger';
import { ImmersiveWindow } from '../common/ImmersiveWindow';
import { HdsBars } from '../common/HdsBars';
import { SystemMaterial, MaterialTier } from '../common/SystemMaterial';

const TAG: string = 'Login';

/**
 * 登录页。
 *
 * ## 为什么失败时把**原始响应体**摊在界面上
 *
 * 站点会用与本问题无关的文案掩盖真因（缺客户端指纹被写成"当前 app 版本过低"，
 * 风控被写成"操作太频繁"）。只信报文不信文案 —— 把原文给用户看，
 * 他截图反馈才有可诊断的信息，而不是一句"登录失败"。
 *
 * ## 协议
 *
 * `POST /api/v3/login`，表单 `username` + `password=Base64(utf8("<明文>-<salt>"))`
 * + `salt` + `platform=3` + `version` + `source=Official`。
 * **密码不哈希**，站点自己也是这么算的。
 *
 * ★ **这条请求只打 `api.mangacopy.com`**（`Api.login` → `Api.postOfficial`）：
 *   实测同一账号同一表单，官方主机 `code 200` + token，而主机池里的
 *   `api.2024manga.com` / `mapi.hotmangasg.com` / `mapi.hotmangasd.com` 会回答
 *   `code 210 該賬戶不存在.`（把"主机不对"说成"账号不存在"），其余镜像
 *   干脆 `403` + 空响应体（于是只剩一个空白的 `code -1`）。
 */
@Component
export struct LoginPage {
  stack: NavPathStack = new NavPathStack();

  @StorageProp(ImmersiveWindow.KEY_TOP) topInset: number = 0;
  @StorageProp(ImmersiveWindow.KEY_BOTTOM) bottomInset: number = 0;
  /** 材质档位：顶栏的沉浸光感跟随"设置 → 材质"这一档 */
  @StorageProp(SystemMaterial.KEY_TIER) materialTier: MaterialTier = MaterialTier.AUTO;
  /** 顶栏的滚动渐变模糊要绑一个 Scroller 才跟手 */
  private formScroller: Scroller = new Scroller();

  @State private username: string = '';
  @State private password: string = '';
  @State private busy: boolean = false;
  @State private message: string = '';
  @State private raw: string = '';
  @State private ok: boolean = false;
  @State private showPassword: boolean = false;

  private submit(): void {
    const u: string = this.username.trim();
    if (u.length === 0 || this.password.length === 0) {
      this.ok = false;
      this.message = '账号和密码都不能为空';
      this.raw = '';
      return;
    }
    this.busy = true;
    this.message = '';
    this.raw = '';
    Api.login(u, this.password).then((r) => {
      this.busy = false;
      if (r.ok) {
        // `Api.login` 内部已经把 token 交给 `Headers`；这里只负责落盘 + 记住账号名
        const token: string = Headers.getToken();
        if (token.length === 0) {
          this.ok = false;
          this.message = '登录成功但响应里没有 token';
          this.raw = r.raw.length > 800 ? `${r.raw.substring(0, 800)}…` : r.raw;
          return;
        }
        // ★ `Credentials.save` 会把 token / 用户名同步进 AppStorage（键 `authToken`/
        //   `authUser`），「我的」页用 `@StorageLink` 直接读它们 —— 所以这里不需要
        //   再手动顶一个版本号：保存即生效，退回去就能看到已登录状态。
        Credentials.save(token, u);
        this.ok = true;
        this.message = '登录成功';
        Logger.i(TAG, '登录成功');
        setTimeout(() => {
          this.stack.pop();
        }, 700);
      } else {
        this.ok = false;
        // 失败原因按可信度取：服务端业务文案 → 网络层错误原文 → 兜底
        // ★ 为什么不能只看 `r.message`：主机不可达 / 403 空响应体时 `message` 是空串，
        //   界面就只剩"code -1 · 登录失败"—— 用户报的就是这个（什么都没说）。
        const why: string = r.message.length > 0
          ? r.message
          : (r.err.length > 0 ? r.err : '登录失败');
        this.message = `code ${r.code} · ${why}`;
        // 完整原文，不截断到 160 字 —— 这里正是需要看全文的地方；
        // 没有响应体时把诊断文本（主机 / HTTP 状态 / 网络错误）放进原文框
        const body: string = r.raw.length > 0 ? r.raw : r.diag;
        this.raw = body.length > 2000 ? `${body.substring(0, 2000)}…` : body;
        Logger.w(TAG, `登录失败：${r.diag}`);
      }
    });
  }

  @Builder
  field(label: ResourceStr, value: string, isPassword: boolean, onChange: (v: string) => void) {
    Column({ space: Ui.SPACE_XS }) {
      Text(label)
        .fontSize(Ui.FONT_CAPTION)
        .fontColor($r('app.color.text_secondary'))
        .width('100%')
      Row({ space: Ui.SPACE_SM }) {
        TextInput({ text: value })
          .type(isPassword && !this.showPassword ? InputType.Password : InputType.Normal)
          .fontSize(Ui.FONT_BODY)
          .fontColor($r('app.color.text_primary'))
          .placeholderColor($r('app.color.text_tertiary'))
          .backgroundColor(Color.Transparent)
          .padding(0)
          .layoutWeight(1)
          .onChange(onChange)
        if (isPassword) {
          SymbolGlyph(this.showPassword ? $r('sys.symbol.eye_slash') : $r('sys.symbol.eye'))
            .fontSize(18)
            .fontColor([$r('app.color.text_tertiary')])
            .onClick(() => {
              this.showPassword = !this.showPassword;
            })
        }
      }
      .width('100%')
      .height(44)
      .padding({ left: Ui.SPACE_MD, right: Ui.SPACE_MD })
      .borderRadius(Ui.RADIUS_MD)
      .backgroundColor($r('app.color.tag_bg'))
    }
    .width('100%')
  }

  build() {
    // ★ 顶栏交给 HDS（与首页同一个 `HdsBars.titleBar`）：自绘 `PageBar` 拿不到系统材质。
    HdsNavDestination() {
      Stack({ alignContent: Alignment.TopStart }) {
        Scroll(this.formScroller) {
          Column({ space: Ui.SPACE_LG }) {
            Column({ space: Ui.SPACE_XS }) {
              SymbolGlyph($r('sys.symbol.person_crop_circle_fill'))
                .fontSize(56)
                .fontColor([$r('app.color.brand_primary')])
              Text($r('app.string.login_title'))
                .fontSize(22)
                .fontWeight(FontWeight.Bold)
                .fontColor($r('app.color.text_primary'))
              Text($r('app.string.login_hint'))
                .fontSize(Ui.FONT_CAPTION)
                .fontColor($r('app.color.text_tertiary'))
                .textAlign(TextAlign.Center)
            }
            .width('100%')
            .padding({ top: this.topInset + Ui.TITLE_BAR_H + Ui.SPACE_XL, bottom: Ui.SPACE_MD })

            this.field($r('app.string.login_account'), this.username, false, (v: string) => {
              this.username = v;
            })
            this.field($r('app.string.login_password'), this.password, true, (v: string) => {
              this.password = v;
            })

            Button(this.busy ? $r('app.string.login_processing') : $r('app.string.login_submit'))
              .width('100%')
              .height(44)
              .fontSize(Ui.FONT_BODY)
              .fontColor($r('app.color.on_brand'))
              .backgroundColor(this.busy ? $r('app.color.text_tertiary') : $r('app.color.brand_primary'))
              .enabled(!this.busy)
              .onClick(() => {
                if (!this.busy) {
                  this.submit();
                }
              })

            if (this.message.length > 0) {
              Row({ space: Ui.SPACE_XS }) {
                SymbolGlyph(this.ok ? $r('sys.symbol.checkmark_circle') : $r('sys.symbol.exclamationmark_circle'))
                  .fontSize(16)
                  .fontColor([this.ok ? $r('app.color.success') : $r('app.color.danger')])
                Text(this.message)
                  .fontSize(Ui.FONT_BODY)
                  .fontColor(this.ok ? $r('app.color.success') : $r('app.color.danger'))
              }
              .width('100%')
            }

            if (this.raw.length > 0) {
              Column({ space: Ui.SPACE_XS }) {
                Text($r('app.string.login_raw_response'))
                  .fontSize(Ui.FONT_CAPTION)
                  .fontColor($r('app.color.text_secondary'))
                  .width('100%')
                Text(this.raw)
                  .fontSize(Ui.FONT_CAPTION)
                  .fontColor($r('app.color.text_tertiary'))
                  .width('100%')
                  .padding(Ui.SPACE_MD)
                  .borderRadius(Ui.RADIUS_SM)
                  .backgroundColor($r('app.color.tag_bg'))
              }
              .width('100%')
            }

            Column().width('100%').height(this.bottomInset + Ui.SPACE_XL + 24)
          }
          .width('100%')
          .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD })
        }
        .width('100%')
        .height('100%')
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring)
      }
    }
    .titleMode(HdsNavDestinationTitleMode.MINI)
    .titleBar(HdsBars.titleBar($r('app.string.login_title'), this.materialTier, true))
    .bindToScrollable([this.formScroller])
  }
}