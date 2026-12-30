import { common } from '@kit.AbilityKit';
import { pasteboard } from '@kit.BasicServicesKit';
import { promptAction } from '@kit.ArkUI';
import { picker, fileIo } from '@kit.CoreFileKit';
import { Api } from '../api/CopyApi';
import { Mhg } from '../api/MhgApi';
import { HostPool } from '../api/HostPool';
import { AppSettings, LocalLibrary, SearchHistory } from '../state/Store';
import { SystemMaterial, MaterialTier } from '../common/SystemMaterial';
import { Ui } from '../common/Ui';
import { Logger } from '../common/Logger';
import { Diagnostics } from '../common/Diagnostics';
import { ContentFilter } from '../logic/ContentFilter';
import { HdsNavDestination, HdsNavDestinationTitleMode } from '@kit.UIDesignKit';
import { ImmersiveWindow } from '../common/ImmersiveWindow';
import { HdsBars } from '../common/HdsBars';
import { FilterChip } from '../components/FilterChip';
import { DisplayMode } from '../common/DeviceForm';

const TAG: string = 'Settings';

/**
 * 设置页。
 *
 * 「材质诊断」那一行是刻意留的：沉浸光感的可用性取决于设备能力
 * （HDS 的 `SystemCapability.UIDesign.HDSComponent.Core` 与 ArkUI 的
 * `uiMaterial.isImmersiveMaterialSupported()`），而**两者都不保证在每台机器上为真**。
 * 把探测结论摊平成一行文本，用户截图就能反馈，比让他描述"玻璃效果没出来"有用得多。
 */
@Component
export struct SettingsPage {
  stack: NavPathStack = new NavPathStack();

  @StorageProp(ImmersiveWindow.KEY_TOP) topInset: number = 0;
  @StorageProp(ImmersiveWindow.KEY_BOTTOM) bottomInset: number = 0;
  @StorageProp(AppSettings.KEY_THEME) theme: number = 0;
  @StorageProp(AppSettings.KEY_TIER) tier: number = 0;
  @StorageProp(AppSettings.KEY_READER_MODE) readerMode: number = 0;
  @StorageProp(AppSettings.KEY_READER_GAP) readerGap: number = 8;
  @StorageProp(AppSettings.KEY_QUALITY) quality: string = '';
  @StorageProp(AppSettings.KEY_FILTER_LEVEL) filterLevel: number = 2;
  /** 界面模式：0 自动 / 1 手机 / 2 平板（见 `common/DeviceForm`） */
  @StorageProp(AppSettings.KEY_DISPLAY_MODE) displayMode: number = 0;
  /** 材质档位：顶栏的沉浸光感跟随"设置 → 材质"这一档（与首页同一份样式） */
  @StorageProp(SystemMaterial.KEY_TIER) materialTier: MaterialTier = MaterialTier.AUTO;

  @State private hosts: Array<string> = [];
  /** 顶栏的滚动渐变模糊要绑一个 Scroller 才跟手（与首页 `bindToScrollable` 同理） */
  private listScroller: Scroller = new Scroller();
  @State private probing: boolean = false;
  @State private diag: string = '';
  @State private blockedCount: number = 0;
  /** 各主机的探测结论，探完才上屏（和 `hosts` 一一对应） */
  @State private hostProbe: Array<string> = [];
  @State private proxyInput: string = '';
  /** 真正生效的代理（应用内 > 系统 > 直连），读系统代理是异步的，所以要用状态回填 */
  @State private proxyEffective: string = '';
  @State private commentProbing: boolean = false;
  @State private commentNote: string = '';
  /** 诊断日志导出中（防连点） */
  @State private exporting: boolean = false;
  /** 「日志记录」开关的当前状态（默认关） */
  @State private logOn: boolean = false;

  aboutToAppear(): void {
    Logger.i(TAG, '进入设置页');
    this.logOn = AppSettings.logEnabled();
    this.hosts = HostPool.list();
    this.diag = SystemMaterial.report();
    this.blockedCount = ContentFilter.blockedCount();
    this.proxyInput = AppSettings.proxy();
    // 进设置页重新跟随一次系统代理：用户可能刚在系统里改了代理
    AppSettings.followSystemProxy();
    this.refreshEffective();
  }

  /** 系统代理是异步读的，回填两次（立刻 + 稍后）以免显示成上一状态 */
  private refreshEffective(): void {
    this.proxyEffective = AppSettings.effectiveProxyText();
    setTimeout(() => {
      this.proxyEffective = AppSettings.effectiveProxyText();
    }, 600);
  }

  /**
   * 导出诊断日志：设备信息 / 设置状态 / 阅读页图片快照 / 最近应用日志
   * 打包成一个 txt，走系统保存框让用户挑位置（下载目录等）。
   *
   * 用户反馈偶发问题（如"图已显示、转圈还在"）时，这份现场数据比任何文字描述都值钱 ——
   * hilog 日志用户取不出来，这里是唯一能把现场带出去的通道。
   */
  private async exportLog(): Promise<void> {
    if (this.exporting) {
      return;
    }
    // 日志记录关着时没有可导出的内容，先引导开启（避免导出一份空报告）
    if (!Logger.isEnabled()) {
      promptAction.showToast({ message: $r('app.string.settings_log_off_hint'), duration: 2000 });
      return;
    }
    this.exporting = true;
    try {
      const text: string = Diagnostics.build();
      const d: Date = new Date();
      const pad: (n: number) => string = (n: number) => {
        return n < 10 ? `0${n}` : `${n}`;
      };
      const stamp: string = `${d.getFullYear()}${pad(d.getMonth() + 1)}${pad(d.getDate())}`
        + `-${pad(d.getHours())}${pad(d.getMinutes())}`;
      const opts: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
      opts.newFileNames = [`copyhomo-log-${stamp}.txt`];
      const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
      const vp: picker.DocumentViewPicker = new picker.DocumentViewPicker(ctx);
      const uris: Array<string> = await vp.save(opts);
      if (uris.length === 0) {
        // 用户在保存框里取消了
        this.exporting = false;
        return;
      }
      const f: fileIo.File = await fileIo.open(uris[0],
        fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      try {
        await fileIo.write(f.fd, text);
      } finally {
        await fileIo.close(f);
      }
      Logger.i(TAG, `诊断日志已导出：${text.length} 字符 → ${uris[0]}`);
      promptAction.showToast({
        message: `日志已导出（${Math.ceil(text.length / 1024)} KB）`,
        duration: 2200
      });
    } catch (err) {
      Logger.w(TAG, `诊断日志导出失败：${Logger.errText(err as ESObject)}`);
      promptAction.showToast({
        message: `导出失败：${Logger.errText(err as ESObject)}`,
        duration: 2600
      });
    }
    this.exporting = false;
  }

  /** 屏蔽强度的说明文字：两档的取舍不一样，摊开写清楚，用户才知道自己看不到什么 */
  private filterHint(): ResourceStr {
    return this.filterLevel === ContentFilter.LEVEL_STRICT
      ? $r('app.string.settings_filter_hint_strict')
      : $r('app.string.settings_filter_hint_standard');
  }

  private setFilterLevel(level: number): void {
    AppSettings.setFilterLevel(level);
    this.blockedCount = ContentFilter.blockedCount();
  }

  private applyTheme(mode: number): void {
    AppSettings.setTheme(mode);
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      AppSettings.applyThemeColorMode(ctx.getApplicationContext());
      Logger.i(TAG, `主题切到 ${mode}`);
    } catch (err) {
      Logger.w(TAG, `主题切换失败：${Logger.errText(err as ESObject)}`);
    }
  }

  private applyTier(t: MaterialTier): void {
    SystemMaterial.setTier(t);
    AppSettings.setTier(t);
    this.diag = SystemMaterial.report();
  }

  private async probe(): Promise<void> {
    this.probing = true;
    const ok: Array<string> = await Api.probeHosts();
    this.probing = false;
    this.hostProbe = ok;
    this.hosts = HostPool.list();
    promptAction.showToast({
      message: `可用 ${ok.length} / 共 ${this.hosts.length}`,
      duration: 2000
    });
  }

  /** 保存代理并立刻探一发评论接口 —— 用户改完马上就知道生效没有 */
  private saveProxy(): void {
    const norm: string = AppSettings.setProxy(this.proxyInput);
    this.proxyInput = norm;
    this.refreshEffective();
    promptAction.showToast({
      message: norm.length === 0 ? $r('app.string.settings_proxy_off') : $r('app.string.settings_proxy_saved'),
      duration: 1400
    });
    this.probeComments();
  }

  private clearProxy(): void {
    this.proxyInput = '';
    AppSettings.setProxy('');
    this.commentNote = '';
    this.refreshEffective();
    promptAction.showToast({ message: $r('app.string.settings_proxy_off'), duration: 1400 });
  }

  private async probeComments(): Promise<void> {
    this.commentProbing = true;
    const line: string = await Api.probeComments();
    this.commentProbing = false;
    this.commentNote = line;
    Logger.i(TAG, `评论接口自检：${line}`);
  }

  private copyDiag(): void {
    try {
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, this.diag);
      pasteboard.getSystemPasteboard().setDataSync(data);
      promptAction.showToast({ message: $r('app.string.settings_diag_copied'), duration: 1200 });
    } catch (err) {
      Logger.w(TAG, `复制诊断信息失败：${Logger.errText(err as ESObject)}`);
    }
  }

  @Builder
  groupTitle(title: ResourceStr) {
    Text(title)
      .fontSize(Ui.FONT_CAPTION)
      .fontColor($r('app.color.text_tertiary'))
      .width('100%')
      // 左内缩只需 SPACE_MD：水平 PAGE_PAD 由外层 List 的 padding 承担，
      // 这样分组标题与卡片内行文字（卡片 padding 为 SPACE_MD）左对齐。
      .padding({ left: Ui.SPACE_MD, top: Ui.SPACE_LG, bottom: Ui.SPACE_XS })
  }

  @Builder
  row(label: ResourceStr, value: string, onTap: () => void) {
    Row({ space: Ui.SPACE_MD }) {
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
    .height(48)
    .padding({ left: Ui.SPACE_MD, right: Ui.SPACE_MD })
    .onClick(onTap)
  }

  

  build() {
    // ★ 顶栏交给 HDS（与首页同一个 `HdsBars.titleBar`）：自绘 `PageBar` 拿不到系统材质。
    HdsNavDestination() {
      Stack({ alignContent: Alignment.TopStart }) {
        List({ scroller: this.listScroller, space: 0 }) {
          ListItem() {
            Column().width('100%').height(this.topInset + Ui.TITLE_BAR_H)
          }

          ListItem() {
            this.groupTitle($r('app.string.settings_appearance'))
          }
          ListItem() {
            Column() {
              Row() {
                Text($r('app.string.settings_theme'))
                  .fontSize(Ui.FONT_BODY)
                  .fontColor($r('app.color.text_primary'))
                  .width(84)
                Flex({ wrap: FlexWrap.Wrap }) {
                  FilterChip({
                    label: $r('app.string.settings_theme_system'),
                    active: this.theme === AppSettings.THEME_SYSTEM,
                    wrap: true,
                    onTap: () => {
                      this.applyTheme(AppSettings.THEME_SYSTEM);
                    }
                  })
                  FilterChip({
                    label: $r('app.string.settings_theme_light'),
                    active: this.theme === AppSettings.THEME_LIGHT,
                    wrap: true,
                    onTap: () => {
                      this.applyTheme(AppSettings.THEME_LIGHT);
                    }
                  })
                  FilterChip({
                    label: $r('app.string.settings_theme_dark'),
                    active: this.theme === AppSettings.THEME_DARK,
                    wrap: true,
                    onTap: () => {
                      this.applyTheme(AppSettings.THEME_DARK);
                    }
                  })
                }
                .layoutWeight(1)
              }
              .width('100%')
              .padding({ left: Ui.SPACE_MD, right: Ui.SPACE_MD, top: Ui.SPACE_SM, bottom: Ui.SPACE_XS })

              Row() {
                Text($r('app.string.settings_display_mode'))
                  .fontSize(Ui.FONT_BODY)
                  .fontColor($r('app.color.text_primary'))
                  .width(84)
                Flex({ wrap: FlexWrap.Wrap }) {
                  FilterChip({
                    label: $r('app.string.settings_display_auto'),
                    active: this.displayMode === DisplayMode.AUTO,
                    wrap: true,
                    onTap: () => {
                      AppSettings.setDisplayMode(DisplayMode.AUTO);
                    }
                  })
                  FilterChip({
                    label: $r('app.string.settings_display_phone'),
                    active: this.displayMode === DisplayMode.PHONE,
                    wrap: true,
                    onTap: () => {
                      AppSettings.setDisplayMode(DisplayMode.PHONE);
                    }
                  })
                  FilterChip({
                    label: $r('app.string.settings_display_pad'),
                    active: this.displayMode === DisplayMode.PAD,
                    wrap: true,
                    onTap: () => {
                      AppSettings.setDisplayMode(DisplayMode.PAD);
                    }
                  })
                }
                .layoutWeight(1)
              }
              .width('100%')
              .padding({ left: Ui.SPACE_MD, right: Ui.SPACE_MD, bottom: Ui.SPACE_XS })

              Text($r('app.string.settings_display_hint'))
                .fontSize(Ui.FONT_CAPTION)
                .fontColor($r('app.color.text_tertiary'))
                .width('100%')
                .padding({ left: Ui.SPACE_MD, right: Ui.SPACE_MD, bottom: Ui.SPACE_XS })

              Row() {
                Text($r('app.string.settings_material'))
                  .fontSize(Ui.FONT_BODY)
                  .fontColor($r('app.color.text_primary'))
                  .width(84)
                Flex({ wrap: FlexWrap.Wrap }) {
                  FilterChip({
                    label: $r('app.string.settings_material_auto'),
                    active: this.tier === MaterialTier.AUTO,
                    wrap: true,
                    onTap: () => {
                      this.applyTier(MaterialTier.AUTO);
                    }
                  })
                  FilterChip({
                    label: $r('app.string.settings_material_strong'),
                    active: this.tier === MaterialTier.EXQUISITE,
                    wrap: true,
                    onTap: () => {
                      this.applyTier(MaterialTier.EXQUISITE);
                    }
                  })
                  FilterChip({
                    label: $r('app.string.settings_material_balanced'),
                    active: this.tier === MaterialTier.GENTLE,
                    wrap: true,
                    onTap: () => {
                      this.applyTier(MaterialTier.GENTLE);
                    }
                  })
                  FilterChip({
                    label: $r('app.string.settings_material_weak'),
                    active: this.tier === MaterialTier.SMOOTH,
                    wrap: true,
                    onTap: () => {
                      this.applyTier(MaterialTier.SMOOTH);
                    }
                  })
                }
                .layoutWeight(1)
              }
              .width('100%')
              .padding({ left: Ui.SPACE_MD, right: Ui.SPACE_MD, bottom: Ui.SPACE_SM })
            }
            .width('100%')
            .borderRadius(Ui.RADIUS_LG)
            .backgroundColor($r('app.color.surface_card'))
          }

          ListItem() {
            this.groupTitle($r('app.string.settings_material_diag'))
          }
          ListItem() {
            Column({ space: Ui.SPACE_SM }) {
              Text(this.diag)
                .fontSize(Ui.FONT_CAPTION)
                .fontColor($r('app.color.text_secondary'))
                .width('100%')
              Row({ space: Ui.SPACE_SM }) {
                Text($r('app.string.settings_diag_copy'))
                  .fontSize(Ui.FONT_CAPTION)
                  .fontColor($r('app.color.brand_primary'))
                  .onClick(() => {
                    this.copyDiag();
                  })
                Text($r('app.string.action_refresh'))
                  .fontSize(Ui.FONT_CAPTION)
                  .fontColor($r('app.color.brand_primary'))
                  .onClick(() => {
                    this.diag = SystemMaterial.report();
                  })
              }
            }
            .width('100%')
            .padding(Ui.SPACE_MD)
            .borderRadius(Ui.RADIUS_LG)
            .backgroundColor($r('app.color.surface_card'))
          }

          ListItem() {
            this.groupTitle($r('app.string.settings_reader'))
          }
          ListItem() {
            Column() {
              Row() {
                Text($r('app.string.settings_reader_mode'))
                  .fontSize(Ui.FONT_BODY)
                  .fontColor($r('app.color.text_primary'))
                  .width(84)
                Flex({ wrap: FlexWrap.Wrap }) {
                  FilterChip({
                    label: $r('app.string.reader_mode_scroll'),
                    active: this.readerMode === 0,
                    wrap: true,
                    onTap: () => {
                      AppSettings.setReaderMode(0);
                    }
                  })
                  FilterChip({
                    label: $r('app.string.reader_mode_page'),
                    active: this.readerMode === 1,
                    wrap: true,
                    onTap: () => {
                      AppSettings.setReaderMode(1);
                    }
                  })
                  FilterChip({
                    label: $r('app.string.reader_mode_page_rtl'),
                    active: this.readerMode === 2,
                    wrap: true,
                    onTap: () => {
                      AppSettings.setReaderMode(2);
                    }
                  })
                }
                .layoutWeight(1)
              }
              .width('100%')
              .padding({ left: Ui.SPACE_MD, right: Ui.SPACE_MD, top: Ui.SPACE_SM, bottom: Ui.SPACE_XS })

              // 左右两个横向模式单看名字分不清"往哪边滑"，把差别摊开写清楚
              Text($r('app.string.settings_reader_mode_hint'))
                .fontSize(Ui.FONT_CAPTION)
                .fontColor($r('app.color.text_tertiary'))
                .width('100%')
                .padding({ left: Ui.SPACE_MD, right: Ui.SPACE_MD, bottom: Ui.SPACE_XS })

              Row() {
                Text($r('app.string.settings_reader_gap'))
                  .fontSize(Ui.FONT_BODY)
                  .fontColor($r('app.color.text_primary'))
                  .width(84)
                Flex({ wrap: FlexWrap.Wrap }) {
                  FilterChip({
                    label: $r('app.string.settings_reader_gap_none'),
                    active: this.readerGap === 0,
                    wrap: true,
                    onTap: () => {
                      AppSettings.setReaderGap(0);
                    }
                  })
                  FilterChip({
                    label: '2',
                    active: this.readerGap === 2,
                    wrap: true,
                    onTap: () => {
                      AppSettings.setReaderGap(2);
                    }
                  })
                  FilterChip({
                    label: '8',
                    active: this.readerGap === 8,
                    wrap: true,
                    onTap: () => {
                      AppSettings.setReaderGap(8);
                    }
                  })
                  FilterChip({
                    label: '16',
                    active: this.readerGap === 16,
                    wrap: true,
                    onTap: () => {
                      AppSettings.setReaderGap(16);
                    }
                  })
                }
                .layoutWeight(1)
              }
              .width('100%')
              .padding({ left: Ui.SPACE_MD, right: Ui.SPACE_MD, bottom: Ui.SPACE_SM })
            }
            .width('100%')
            .borderRadius(Ui.RADIUS_LG)
            .backgroundColor($r('app.color.surface_card'))
          }

          ListItem() {
            this.groupTitle($r('app.string.settings_network'))
          }
          ListItem() {
            Column() {
              Row({ space: Ui.SPACE_SM }) {
                Text($r('app.string.settings_proxy_label'))
                  .fontSize(Ui.FONT_BODY)
                  .fontColor($r('app.color.text_primary'))
                  .width(84)
                TextInput({ text: this.proxyInput, placeholder: $r('app.string.settings_proxy_ph') })
                  .layoutWeight(1)
                  .height(40)
                  .fontSize(Ui.FONT_CAPTION)
                  .backgroundColor($r('app.color.tag_bg'))
                  .borderRadius(Ui.RADIUS_SM)
                  .onChange((v: string) => {
                    this.proxyInput = v;
                  })
              }
              .width('100%')
              .padding({ left: Ui.SPACE_MD, right: Ui.SPACE_MD, top: Ui.SPACE_SM })

              Row({ space: Ui.SPACE_LG }) {
                Text($r('app.string.settings_proxy_save'))
                  .fontSize(Ui.FONT_CAPTION)
                  .fontColor($r('app.color.brand_primary'))
                  .onClick(() => {
                    this.saveProxy();
                  })
                Text($r('app.string.settings_proxy_clear'))
                  .fontSize(Ui.FONT_CAPTION)
                  .fontColor($r('app.color.text_secondary'))
                  .onClick(() => {
                    this.clearProxy();
                  })
                Text(this.commentProbing ? $r('app.string.settings_comment_testing')
                  : $r('app.string.settings_comment_test'))
                  .fontSize(Ui.FONT_CAPTION)
                  .fontColor(this.commentProbing
                    ? $r('app.color.text_tertiary') : $r('app.color.brand_primary'))
                  .onClick(() => {
                    if (!this.commentProbing) {
                      this.probeComments();
                    }
                  })
              }
              .width('100%')
              .padding({ left: Ui.SPACE_MD, right: Ui.SPACE_MD, top: Ui.SPACE_MD, bottom: Ui.SPACE_XS })

              if (this.commentNote.length > 0) {
                Text(this.commentNote)
                  .fontSize(Ui.FONT_CAPTION)
                  .fontColor(this.commentNote.indexOf('✓') >= 0
                    ? $r('app.color.success') : $r('app.color.danger'))
                  .width('100%')
                  .padding({ left: Ui.SPACE_MD, right: Ui.SPACE_MD, bottom: Ui.SPACE_XS })
              }

              Text($r('app.string.settings_proxy_effective', this.proxyEffective))
                .fontSize(Ui.FONT_CAPTION)
                .fontColor($r('app.color.text_secondary'))
                .width('100%')
                .padding({ left: Ui.SPACE_MD, right: Ui.SPACE_MD, bottom: Ui.SPACE_XS })

              Text($r('app.string.settings_proxy_hint'))
                .fontSize(Ui.FONT_CAPTION)
                .fontColor($r('app.color.text_tertiary'))
                .width('100%')
                .padding({ left: Ui.SPACE_MD, right: Ui.SPACE_MD, bottom: Ui.SPACE_MD })
            }
            .width('100%')
            .borderRadius(Ui.RADIUS_LG)
            .backgroundColor($r('app.color.surface_card'))
            .clip(true)
          }

          ListItem() {
            this.groupTitle($r('app.string.settings_source'))
          }
          ListItem() {
            Column() {
              ForEach(this.hosts, (h: string, i: number) => {
                Row({ space: Ui.SPACE_SM }) {
                  Text(`${i + 1}`)
                    .fontSize(Ui.FONT_CAPTION)
                    .fontColor($r('app.color.text_tertiary'))
                    .width(20)
                  Text(h)
                    .fontSize(Ui.FONT_CAPTION)
                    .fontColor($r('app.color.text_primary'))
                    .layoutWeight(1)
                  Text(i === 0 ? '主' : '')
                    .fontSize(Ui.FONT_CAPTION)
                    .fontColor($r('app.color.brand_primary'))
                }
                .width('100%')
                .padding({ left: Ui.SPACE_MD, right: Ui.SPACE_MD, top: Ui.SPACE_SM, bottom: Ui.SPACE_SM })
              }, (h: string) => h)

              ForEach(this.hostProbe, (line: string, i: number) => {
                Text(line)
                  .fontSize(Ui.FONT_CAPTION)
                  .fontColor(line.indexOf('✓') >= 0
                    ? $r('app.color.success') : $r('app.color.text_tertiary'))
                  .width('100%')
                  .padding({ left: Ui.SPACE_MD, right: Ui.SPACE_MD, bottom: Ui.SPACE_XS })
              }, (line: string, i: number) => `${i}-${line}`)

              Row({ space: Ui.SPACE_LG }) {
                Text(this.probing ? $r('app.string.settings_hosts_probing') : $r('app.string.settings_hosts_probe'))
                  .fontSize(Ui.FONT_CAPTION)
                  .fontColor(this.probing ? $r('app.color.text_tertiary') : $r('app.color.brand_primary'))
                  .onClick(() => {
                    if (!this.probing) {
                      this.probe();
                    }
                  })
                Text($r('app.string.settings_hosts_refresh'))
                  .fontSize(Ui.FONT_CAPTION)
                  .fontColor($r('app.color.brand_primary'))
                  .onClick(() => {
                    HostPool.refresh().then((ok: boolean) => {
                      this.hosts = HostPool.list();
                      promptAction.showToast({
                        message: ok ? $r('app.string.action_ok') : $r('app.string.net_all_hosts_failed'),
                        duration: 1600
                      });
                    });
                  })
              }
              .width('100%')
              .padding({ left: Ui.SPACE_MD, right: Ui.SPACE_MD, top: Ui.SPACE_SM, bottom: Ui.SPACE_MD })
            }
            .width('100%')
            .borderRadius(Ui.RADIUS_LG)
            .backgroundColor($r('app.color.surface_card'))
          }

          // 内容过滤分组不在界面上暴露：过滤本身照旧生效（阈值取本地已存的值，默认标准档），
          // 只是不给设置入口。字段、方法与字符串资源全部原样保留，需要时在"接口状态"与"数据"
          // 之间接回 `groupTitle(settings_filter)` + 那张卡片两个 ListItem 即可
          // （`filterHint()` / `setFilterLevel()` / `blockedCount` 都还在）。

          ListItem() {
            this.groupTitle($r('app.string.settings_data'))
          }
          ListItem() {
            Column() {
              this.row($r('app.string.search_history_clear'), `${SearchHistory.list().length}`, () => {
                SearchHistory.clear();
              })
              Divider().color($r('app.color.divider_color')).margin({ left: Ui.SPACE_MD })
              this.row($r('app.string.library_history_clear'),
                `${LocalLibrary.historyList().length}`, () => {
                  LocalLibrary.clearHistory();
                  promptAction.showToast({ message: $r('app.string.settings_clear_history_kept'), duration: 1800 });
                })
              Divider().color($r('app.color.divider_color')).margin({ left: Ui.SPACE_MD })
              // 其他图源的图片缓存是"看过即离线"，偶尔会留下坏数据（旧版本把只认出一页的
              // 章节写成完整缓存、图床返回错误页被当成 jpg…）。给一个一键清空的口子。
              this.row($r('app.string.settings_clear_mhg_cache'), '', () => {
                Mhg.clearCache();
                promptAction.showToast({ message: $r('app.string.settings_clear_mhg_done'), duration: 1500 });
              })
            }
            .width('100%')
            .borderRadius(Ui.RADIUS_LG)
            .backgroundColor($r('app.color.surface_card'))
            .clip(true)
          }

          ListItem() {
            this.groupTitle($r('app.string.settings_diag'))
          }
          ListItem() {
            Column() {
              // 「日志记录」开关：只给一个开关，不开 = 零采集（见 Logger.setEnabled 的说明）
              Row({ space: Ui.SPACE_MD }) {
                Text($r('app.string.settings_log_switch'))
                  .fontSize(Ui.FONT_BODY)
                  .fontColor($r('app.color.text_primary'))
                  .layoutWeight(1)
                Toggle({ type: ToggleType.Switch, isOn: this.logOn })
                  .selectedColor($r('app.color.brand_primary'))
                  .onChange((on: boolean) => {
                    this.logOn = on;
                    AppSettings.setLogEnabled(on);
                    promptAction.showToast({
                      message: on ? $r('app.string.settings_log_on') : $r('app.string.settings_log_off'),
                      duration: 1200
                    });
                  })
              }
              .width('100%')
              .padding({ left: Ui.SPACE_MD, right: Ui.SPACE_MD, top: Ui.SPACE_SM, bottom: Ui.SPACE_SM })

              Divider().color($r('app.color.divider_color')).margin({ left: Ui.SPACE_MD })

              this.row($r('app.string.settings_export_log'),
                `${Logger.ringCount()} 条`, () => {
                  this.exportLog();
                })
              Text($r('app.string.settings_export_log_hint'))
                .fontSize(Ui.FONT_CAPTION)
                .fontColor($r('app.color.text_tertiary'))
                .width('100%')
                .padding({ left: Ui.SPACE_MD, right: Ui.SPACE_MD, top: Ui.SPACE_SM, bottom: Ui.SPACE_MD })
            }
            .width('100%')
            .borderRadius(Ui.RADIUS_LG)
            .backgroundColor($r('app.color.surface_card'))
            .clip(true)
          }

          ListItem() {
            Column().width('100%').height(this.bottomInset + Ui.CONTENT_END_EXTRA + 24)
          }
        }
        .width('100%')
        .height('100%')
        .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD })
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring)
      }
    }
    .titleMode(HdsNavDestinationTitleMode.MINI)
    .titleBar(HdsBars.titleBar('设置', this.materialTier, true))
    .bindToScrollable([this.listScroller])
  }
}