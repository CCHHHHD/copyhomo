import { promptAction } from '@kit.ArkUI';
import { Api, One } from '../api/CopyApi';
import { Mhg } from '../api/MhgApi';
import { Chapter, ChapterList, ComicDetail, Group } from '../model/Models';
import { LocalLibrary, LocalRecord } from '../state/Store';
import { Follow } from '../state/Follow';
import { Ui } from '../common/Ui';
import { Logger } from '../common/Logger';
import { ImmersiveWindow } from '../common/ImmersiveWindow';
import { DetailParam, ReaderParam, Routes } from '../navigation/Routes';
import { HdsNavDestination, HdsNavDestinationTitleMode } from '@kit.UIDesignKit';
import { CoverImage } from '../components/ComicViews';
import { HdsBars } from '../common/HdsBars';
import { SystemMaterial, MaterialTier } from '../common/SystemMaterial';
import { LoadingView, ErrorView, EmptyView } from '../components/StateViews';
import { ContentFilter } from '../logic/ContentFilter';

const TAG: string = 'Detail';

/** 章节列表一页拉满（站点上限 100）。 */
const CHAPTER_PAGE: number = 100;

/**
 * 漫画详情页。
 *
 * 章节列表不分页拉到底、直接给一个可滚动的芯片墙：章节是"有终点的有限集合"
 * （实测最长 214 话），分页反而会让用户为了找"最后一话"翻很多次。
 * 代价是首屏多一次大响应 —— 值。
 */
@Component
export struct ComicDetailPage {
  param: DetailParam = new DetailParam();
  stack: NavPathStack = new NavPathStack();

  @StorageProp(ImmersiveWindow.KEY_TOP) topInset: number = 0;
  @StorageProp(ImmersiveWindow.KEY_BOTTOM) bottomInset: number = 0;
  @StorageProp(LocalLibrary.APP_COLLECT) collectVersion: number = 0;
  /** 追更表版本：在别处（下载页）开关过后回到这里要能看到状态 */
  @StorageProp(Follow.APP_KEY) @Watch('onFollowVersion') followVersion: number = 0;
  /** 章节排序版本：改了排序（本页或下载页）就重算章节表 */
  @StorageProp(Mhg.APP_KEY) @Watch('onOrderChanged') orderVersion: number = 0;

  /** 排序设置变了 → 丢掉本地列表重取（`Mhg.setOrder` 已把章节缓存清掉了） */
  private onOrderChanged(): void {
    this.chapters = [];
    this.loadChapters(false);
  }

  /** 别的页面改了追更状态 → 本页按钮跟着变 */
  private onFollowVersion(): void {
    this.following = Follow.isOn(this.param.pathWord);
  }

  @State private state: number = 1; // 1=loading 2=ok 3=error 4=empty 5=成人内容已屏蔽
  @State private err: string = '';
  @State private detail: ComicDetail | undefined = undefined;
  /** 站点分级文案（如「情色級(收費)」），只在屏蔽页展示，不当标题用 */
  @State private blockText: string = '';
  @State private blocked: boolean = false;
  @State private chapters: Array<Chapter> = [];
  @State private chapterTotal: number = 0;
  @State private group: string = 'default';
  @State private briefExpanded: boolean = false;
  @State private collected: boolean = false;
  /** 是否在追更（有更新时书架订阅卡右上角会显示 +N） */
  @State private following: boolean = false;
  @State private local: LocalRecord | undefined = undefined;

  private scroller: Scroller = new Scroller();
  /** 材质档位：顶栏的沉浸光感跟随"设置 → 材质"这一档（与首页同一份样式） */
  @StorageProp(SystemMaterial.KEY_TIER) materialTier: MaterialTier = MaterialTier.AUTO;

  aboutToAppear(): void {
    Logger.i(TAG, `进入详情页：${this.param.pathWord}`);
    this.collected = LocalLibrary.isCollected(this.param.pathWord);
    this.following = Follow.isOn(this.param.pathWord);
    this.local = LocalLibrary.progressOf(this.param.pathWord);
    this.load();
  }

  private async load(): Promise<void> {
    this.state = 1;
    // 已知成人（详情页确认过、已落盘）：连站点都不请求。
    // 这一步同时挡住"从旧阅读历史/剪贴板进来的"，以及被站点下架后残留的入口。
    // ★ 去掉了"标题命中词表"这一道：它是子串匹配的猜测，会误伤正常作品 ——
    //   实例：「楠木同学高中出道失败了」因"高中出道"含"中出"被拦，而它是一般向。
    //   真正的分级以站点硬判据为准（见下面 `isAdultDetail(d)` 那一道）。
    if (ContentFilter.isBlocked(this.param.pathWord)) {
      this.blocked = true;
      this.state = 5;
      Logger.i(TAG, `成人内容已拦截（本地记录）：${this.param.pathWord}`);
      return;
    }
    const got: One<ComicDetail> = await Api.comicDetail(this.param.pathWord);
    const d: ComicDetail | undefined = got.value;
    if (d === undefined) {
      this.state = 3;
      // 服务端原话优先：已下架/已合并的作品会回 code 210 + 具体说明，
      // 比笼统的"接口没有返回可用数据"有用得多。
      this.err = got.fail.length > 0 ? got.fail : '详情接口没有返回可用数据';
      return;
    }
    if (d.name.length === 0) {
      this.state = 4;
      return;
    }
    // 站点分级硬判据（`restrict.value >= 阈值`，见 ContentFilter）。
    // 这里**不加载章节、也不把标题/封面放进任何状态** —— 屏蔽页上不会出现作品名与封面。
    if (ContentFilter.isAdultDetail(d)) {
      this.blocked = true;
      this.blockText = d.restrictText;
      this.state = 5;
      Logger.i(TAG, `成人内容已拦截（站点分级 ${d.restrictValue}：${d.restrictText}）：${d.pathWord}`);
      return;
    }
    this.detail = d;
    if (d.groups.length > 0) {
      this.group = d.groups[0].pathWord;
    }
    await this.loadChapters(false);
    this.state = 2;
    // 追更的作品：进详情页就算"已经看到最新"，书架上的 +N 角标随之清零
    if (this.following) {
      Follow.markSeen(this.param.pathWord, this.chapterTotal);
    }
    Logger.i(TAG, `详情就绪 ${d.pathWord}：${this.chapters.length}/${this.chapterTotal} 话`);
  }

  private async loadChapters(append: boolean): Promise<void> {
    const offset: number = append ? this.chapters.length : 0;
    const cl: ChapterList = await Api.chapters(this.param.pathWord, this.group, offset);
    this.chapterTotal = cl.total;
    this.chapters = append ? this.chapters.concat(cl.list) : cl.list;
    await this.loadRestChapters();
  }

  /**
   * 章节墙按"阅读序"存（旧→新），展示时再决定要不要翻过来。
   *
   * ★ 只能在这里翻：阅读器的"下一话"是按 `Api.chapters` 的顺序取 `list[i+1]`，
   *   如果数据层直接给倒序，翻页就会往回跳。
   */
  private viewChapters(): Array<Chapter> {
    if (Mhg.isMhg(this.param.pathWord) && Mhg.descOrder()) {
      return this.chapters.slice().reverse();
    }
    return this.chapters;
  }

  /**
   * 把展示用的章节列表切成"小节"（同 `grp` 的连续一段）。
   *
   * 用连续切分而不是 `Map` 归并：倒序显示时整组还是连在一起，
   * 所以翻过来之后小节顺序跟着倒，组内章节依然是连续的 —— 不会串。
   */
  private viewGroups(): Array<ChapterGroupVM> {
    const list: Array<Chapter> = this.viewChapters();
    const out: Array<ChapterGroupVM> = [];
    for (let i = 0; i < list.length; i++) {
      const c: Chapter = list[i];
      const g: string = c.grp;
      let target: ChapterGroupVM | undefined = undefined;
      if (out.length > 0 && out[out.length - 1].title === g) {
        target = out[out.length - 1];
      }
      if (target === undefined) {
        const sec: ChapterGroupVM = new ChapterGroupVM();
        sec.id = out.length;
        sec.title = g;
        sec.key = `${sec.id}|${g}`;
        out.push(sec);
        target = sec;
      }
      target.list.push(c);
    }
    return out;
  }

  /** 排序按钮文案（其他图源专属；拷贝漫画的章节序由接口给，不需要这个） */
  private orderLabel(): ResourceStr {
    if (Mhg.orderMode() === Mhg.ORDER_SITE) {
      return Mhg.descOrder() ? $r('app.string.mhg_order_site_desc') : $r('app.string.mhg_order_site_asc');
    }
    return $r('app.string.mhg_order_smart');
  }

  /**
   * 切换排序。
   *
   * 不在这里主动重载：`Mhg.setOrder` 会 bump `Mhg.APP_KEY`，
   * `onOrderChanged` 统一收口，避免一次点击触发两次请求。
   */
  private pickOrder(mode: string, desc: boolean): void {
    Mhg.setOrder(mode, desc);
    promptAction.showToast({ message: this.orderLabel() });
  }

  /**
   * 续取剩余章节。
   *
   * 站点单页上限 500 话（`limit=500` 可用、`limit=1000` 报 `code 210`），
   * 所以长篇（例如 217 话）第一页拿不全；不续取的话章节墙会停在
   * `第一章…第五百话`，后面的章节用户根本点不到。
   * `guard` 只是防御死循环，真实长篇最多几轮。
   */
  private async loadRestChapters(): Promise<void> {
    let guard: number = 0;
    while (this.chapters.length > 0 && this.chapters.length < this.chapterTotal && guard < 12) {
      guard++;
      const cl: ChapterList = await Api.chapters(this.param.pathWord, this.group, this.chapters.length);
      if (cl.list.length === 0) {
        break;
      }
      this.chapterTotal = cl.total > 0 ? cl.total : this.chapterTotal;
      this.chapters = this.chapters.concat(cl.list);
    }
  }

  private openChapter(c: Chapter): void {
    const p: ReaderParam = new ReaderParam();
    p.pathWord = this.param.pathWord;
    p.chapterUuid = c.uuid;
    p.chapterName = c.name;
    p.comicName = this.detail !== undefined ? this.detail.name : this.param.name;
    p.cover = this.param.cover;
    this.stack.pushPath({ name: Routes.READER, param: p });
  }

  /** 继续阅读：定位到上次那一话，没有就从头开始 */
  private continueRead(): void {
    // ★ 必须现读现取，不能用 `this.local`：详情页组件在「进阅读 → 返回」时是被
    //   NavPathStack 复用、`aboutToAppear` 不再触发，`this.local` 还是进阅读前的旧值
    //   （甚至 undefined = "开始阅读"）。拿旧 chapterUuid 去开话，阅读页 load() 里
    //   `rec.chapterUuid !== param.chapterUuid` → start=0 → saveProgress 把刚读到的
    //   新进度覆盖掉。这里直接重新读盘，保证跳转目标永远是最新进度。
    const l: LocalRecord | undefined = LocalLibrary.progressOf(this.param.pathWord);
    Logger.i(TAG, `继续阅读（现读进度）：${this.param.pathWord} → ${l !== undefined ? l.chapterName + ' P' + l.page : '无进度，从头开始'}`);
    if (l !== undefined && l.chapterUuid.length > 0) {
      const p: ReaderParam = new ReaderParam();
      p.pathWord = this.param.pathWord;
      p.chapterUuid = l.chapterUuid;
      p.chapterName = l.chapterName;
      p.comicName = this.detail !== undefined ? this.detail.name : this.param.name;
      p.cover = this.param.cover;
      this.stack.pushPath({ name: Routes.READER, param: p });
      return;
    }
    if (this.chapters.length > 0) {
      this.openChapter(this.chapters[0]);
    }
  }

  private toggleCollect(): void {
    const name: string = this.detail !== undefined ? this.detail.name : this.param.name;
    const cover: string = this.detail !== undefined ? this.detail.cover : this.param.cover;
    // 作者一并存进本地记录 —— 书架"订阅"卡要显示它（不存就永远是"佚名"）
    const author: string = this.detail !== undefined ? this.detail.authorText : '';
    this.collected = LocalLibrary.toggleCollect(this.param.pathWord, name, cover, author);
    Logger.i(TAG, `${this.collected ? '本地收藏' : '取消收藏'}：${name}`);
    promptAction.showToast({
      message: this.collected ? $r('app.string.detail_collected') : $r('app.string.detail_collect'),
      duration: 1200
    });
    // 站点侧订阅需要登录，失败了也不影响本地那份；把原文抛出来让人能看到真因
    //
    // ⚠️ 写接口的 `comic_id` 要的是漫画 **UUID**，不是 `path_word` —— 传 path_word 时
    //    服务端回 `code 210 Error: Must be a valid UUID.`，界面看着"订阅成功"（本地那份
    //    确实记了），云端却一条都没写进去，表现就是"云端订阅永远不跟随"。
    //    详情接口和所有列表接口都带 uuid，两条路都取一下。
    const comicUuid: string = this.detail !== undefined && this.detail.uuid.length > 0
      ? this.detail.uuid
      : this.param.uuid;
    if (comicUuid.length === 0) {
      Logger.w(TAG, `云端订阅未同步：没拿到漫画 uuid（path_word=${this.param.pathWord}），本地那份照常`);
      return;
    }
    Api.setCollect(comicUuid, this.collected).then((r) => {
      if (!r.ok) {
        Logger.w(TAG, `云端订阅同步未成功：${r.diag}`);
      }
    });
  }

  /**
   * 追更开关。
   *
   * 追更是"订阅 + 更新提醒"，所以开启时顺带把作品订阅上 —— 否则角标在书架上
   * 没有落点（订阅栏里根本没有这部作品）。
   */
  private toggleFollow(): void {
    const name: string = this.detail !== undefined ? this.detail.name : this.param.name;
    const cover: string = this.detail !== undefined ? this.detail.cover : this.param.cover;
    const total: number = this.chapterTotal > 0 ? this.chapterTotal : this.chapters.length;
    const on: boolean = Follow.toggle(this.param.pathWord, name, cover, total);
    this.following = on;
    if (on && !LocalLibrary.isCollected(this.param.pathWord)) {
      LocalLibrary.toggleCollect(this.param.pathWord, name, cover,
        this.detail !== undefined ? this.detail.authorText : '');
      this.collected = true;
    }
    Logger.i(TAG, `${on ? '开启' : '取消'}追更：${name}（${total} 话）`);
    promptAction.showToast({
      message: on ? $r('app.string.follow_on_toast') : $r('app.string.follow_off_toast'),
      duration: 1400
    });
  }

  @Builder
  header() {
    Column({ space: Ui.SPACE_MD }) {
      Row({ space: Ui.SPACE_MD }) {
        CoverImage({ url: this.param.cover, imgW: 108, imgH: 108 * Ui.COVER_RATIO, radius: Ui.RADIUS_MD })
        Column({ space: Ui.SPACE_XS }) {
          Text(this.detail !== undefined && this.detail.name.length > 0 ? this.detail.name : this.param.name)
            .fontSize(20)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.text_primary'))
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(this.detail !== undefined ? this.detail.authorText : '')
            .fontSize(Ui.FONT_CAPTION)
            .fontColor($r('app.color.text_secondary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          if (this.detail !== undefined && this.detail.themeText.length > 0) {
            Text(this.detail.themeText)
              .fontSize(Ui.FONT_CAPTION)
              .fontColor($r('app.color.brand_primary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          Text(this.metaLine())
            .fontSize(Ui.FONT_CAPTION)
            .fontColor($r('app.color.text_tertiary'))
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
      }
      .width('100%')

      Row({ space: Ui.SPACE_MD }) {
        Button(this.local !== undefined ? $r('app.string.detail_continue_read') : $r('app.string.detail_start_read'))
          .fontSize(Ui.FONT_BODY)
          .fontColor($r('app.color.on_brand'))
          .backgroundColor($r('app.color.brand_primary'))
          .layoutWeight(1)
          .height(42)
          .onClick(() => {
            this.continueRead();
          })
        Row({ space: Ui.SPACE_XS }) {
          SymbolGlyph(this.following ? $r('sys.symbol.bell_fill') : $r('sys.symbol.bell'))
            .fontSize(18)
            .fontColor([this.following ? $r('app.color.brand_primary') : $r('app.color.text_secondary')])
          Text(this.following ? $r('app.string.follow_on') : $r('app.string.follow_btn'))
            .fontSize(Ui.FONT_BODY)
            .fontColor(this.following ? $r('app.color.brand_primary') : $r('app.color.text_secondary'))
        }
        .height(42)
        .padding({ left: Ui.SPACE_MD, right: Ui.SPACE_MD })
        .borderRadius(21)
        .backgroundColor(this.following ? $r('app.color.brand_primary_dim') : $r('app.color.tag_bg'))
        .onClick(() => {
          this.toggleFollow();
        })
        Row({ space: Ui.SPACE_XS }) {
          SymbolGlyph(this.collected ? $r('sys.symbol.bookmark_fill') : $r('sys.symbol.bookmark'))
            .fontSize(18)
            .fontColor([this.collected ? $r('app.color.brand_primary') : $r('app.color.text_secondary')])
          Text(this.collected ? $r('app.string.detail_collected') : $r('app.string.detail_collect'))
            .fontSize(Ui.FONT_BODY)
            .fontColor(this.collected ? $r('app.color.brand_primary') : $r('app.color.text_secondary'))
        }
        .height(42)
        .padding({ left: Ui.SPACE_MD, right: Ui.SPACE_MD })
        .borderRadius(21)
        .backgroundColor($r('app.color.tag_bg'))
        .onClick(() => {
          this.toggleCollect();
        })
      }
      .width('100%')
    }
    .width('100%')
    .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD, top: Ui.SPACE_MD, bottom: Ui.SPACE_MD })
  }

  private metaLine(): string {
    const d: ComicDetail | undefined = this.detail;
    if (d === undefined) {
      return '';
    }
    const parts: Array<string> = [];
    if (d.status.length > 0) {
      parts.push(d.status);
    }
    if (d.freeTypeText.length > 0) {
      parts.push(d.freeTypeText);
    }
    if (d.popular > 0) {
      parts.push(`${d.popular}`);
    }
    if (d.datetimeUpdated.length > 0) {
      parts.push(d.datetimeUpdated);
    }
    if (d.isLock) {
      parts.push('需登录');
    }
    return parts.join(' · ');
  }

  @Builder
  briefBlock() {
    if (this.detail !== undefined && this.detail.brief.length > 0) {
      Column({ space: Ui.SPACE_XS }) {
        Text($r('app.string.detail_section_brief'))
          .fontSize(Ui.FONT_TITLE)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
          .width('100%')
        Text(this.detail.brief)
          .fontSize(Ui.FONT_BODY)
          .fontColor($r('app.color.text_secondary'))
          .maxLines(this.briefExpanded ? 999 : 3)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
        Text(this.briefExpanded ? $r('app.string.action_close') : $r('app.string.action_more'))
          .fontSize(Ui.FONT_CAPTION)
          .fontColor($r('app.color.brand_primary'))
          .onClick(() => {
            this.briefExpanded = !this.briefExpanded;
          })
      }
      .width('100%')
      .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD, top: Ui.SPACE_MD })
      .alignItems(HorizontalAlign.Start)
    }
  }

  @Builder
  groupChips() {
    if (this.detail !== undefined && this.detail.groups.length > 1) {
      Scroll() {
        Row({ space: Ui.SPACE_SM }) {
          ForEach(this.detail.groups, (g: Group) => {
            Text(g.name)
              .fontSize(Ui.FONT_CAPTION)
              .fontColor(this.group === g.pathWord ? $r('app.color.on_brand') : $r('app.color.text_secondary'))
              .padding({ left: 14, right: 14, top: 6, bottom: 6 })
              .borderRadius(14)
              .backgroundColor(this.group === g.pathWord ? $r('app.color.brand_primary') : $r('app.color.tag_bg'))
              .onClick(() => {
                this.group = g.pathWord;
                this.chapters = [];
                this.loadChapters(false);
              })
          }, (g: Group) => g.pathWord)
        }
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .width('100%')
      .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD, top: Ui.SPACE_MD })
    }
  }

  @Builder
  chapterWall() {
    Column({ space: Ui.SPACE_SM }) {
      Row({ space: Ui.SPACE_SM }) {
        Text($r('app.string.detail_section_chapters'))
          .fontSize(Ui.FONT_TITLE)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
          .layoutWeight(1)
        if (Mhg.isMhg(this.param.pathWord)) {
          // 其他图源的章节表是扒页面来的，"网站顺序 / 智能排序"有时会打架，
          // 给用户一个就地切换的入口（拷贝漫画的章节序由接口给，不需要）
          Row({ space: 2 }) {
            Text(this.orderLabel())
              .fontSize(Ui.FONT_CAPTION)
              .fontColor($r('app.color.brand_primary'))
            SymbolGlyph($r('sys.symbol.chevron_down'))
              .fontSize(12)
              .fontColor([$r('app.color.brand_primary')])
          }
          .padding({ left: 8, right: 8, top: 4, bottom: 4 })
          .borderRadius(Ui.RADIUS_SM)
          .backgroundColor($r('app.color.tag_bg'))
          .bindMenu([
            {
              value: $r('app.string.mhg_order_smart'),
              action: () => {
                this.pickOrder(Mhg.ORDER_SMART, false);
              }
            },
            {
              value: $r('app.string.mhg_order_site_desc'),
              action: () => {
                this.pickOrder(Mhg.ORDER_SITE, true);
              }
            },
            {
              value: $r('app.string.mhg_order_site_asc'),
              action: () => {
                this.pickOrder(Mhg.ORDER_SITE, false);
              }
            }
          ] as MenuElement[])
        }
        Text(`${this.chapters.length}/${this.chapterTotal}`)
          .fontSize(Ui.FONT_CAPTION)
          .fontColor($r('app.color.text_tertiary'))
      }
      .width('100%')

      if (this.chapters.length === 0) {
        EmptyView({ text: $r('app.string.detail_no_chapter') })
      } else {
        // 按分组小节展示：其他图源一部作品常同时挂「单话 / 单行本 / 番外」几套，
        // 平铺出来就是"第1回…第35回、第1卷…第21卷"，看着像排序坏了。
        // 分组标签由 `MhgApi` 写进 `Chapter.grp`；拷贝漫画没有标签 → 单节、无标题，行为不变。
        ForEach(this.viewGroups(), (sec: ChapterGroupVM) => {
          Column({ space: Ui.SPACE_SM }) {
            if (sec.title.length > 0) {
              Row({ space: Ui.SPACE_SM }) {
                Text(sec.title)
                  .fontSize(Ui.FONT_CAPTION)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('app.color.text_secondary'))
                Text(`${sec.list.length}`)
                  .fontSize(Ui.FONT_CAPTION)
                  .fontColor($r('app.color.text_tertiary'))
              }
              .width('100%')
              .alignItems(VerticalAlign.Center)
            }
            Flex({ wrap: FlexWrap.Wrap }) {
              ForEach(sec.list, (c: Chapter) => {
                Text(c.name)
                  .fontSize(Ui.FONT_CAPTION)
                  .fontColor($r('app.color.text_primary'))
                  .padding({ left: 12, right: 12, top: 8, bottom: 8 })
                  .borderRadius(Ui.RADIUS_SM)
                  .backgroundColor($r('app.color.tag_bg'))
                  .margin({ right: Ui.SPACE_SM, bottom: Ui.SPACE_SM })
                  .onClick(() => {
                    this.openChapter(c);
                  })
              }, (c: Chapter) => c.uuid)
            }
            .width('100%')
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
          .margin({ bottom: Ui.SPACE_SM })
        }, (sec: ChapterGroupVM) => sec.key)
      }
    }
    .width('100%')
    .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD, top: Ui.SPACE_LG })
    .alignItems(HorizontalAlign.Start)
  }

  /**
   * 成人内容屏蔽页。
   *
   * 刻意**不显示作品名与封面**：很多作品名本身就是露骨描述，把封面放上来等于没挡。
   * 只说明"被过滤了"以及站点给的分级，并给回去的路。
   */
  @Builder
  blockedView() {
    Column({ space: Ui.SPACE_MD }) {
      Text($r('app.string.filter_blocked_title'))
        .fontSize(20)
        .fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.text_primary'))
      if (this.blockText.length > 0) {
        Text(this.blockText)
          .fontSize(Ui.FONT_CAPTION)
          .fontColor($r('app.color.danger'))
          .padding({ left: 10, right: 10, top: 4, bottom: 4 })
          .borderRadius(Ui.RADIUS_SM)
          .backgroundColor($r('app.color.tag_bg'))
      }
      Text($r('app.string.filter_blocked_reason'))
        .fontSize(Ui.FONT_BODY)
        .fontColor($r('app.color.text_secondary'))
        .textAlign(TextAlign.Center)
      Text($r('app.string.filter_blocked_hint'))
        .fontSize(Ui.FONT_CAPTION)
        .fontColor($r('app.color.text_tertiary'))
        .textAlign(TextAlign.Center)
    }
    .width('100%')
    .padding({ left: Ui.PAGE_PAD, right: Ui.PAGE_PAD, top: 96 })
    .alignItems(HorizontalAlign.Center)
  }

  build() {
    // ★ 顶栏交给 HDS（与首页同一个 `HdsBars.titleBar`）：滚动渐变模糊 + 状态栏让位
    //   全由系统出，自绘 `PageBar` 拿不到 `systemMaterialEffect`，已被替掉。
    HdsNavDestination() {
      Stack({ alignContent: Alignment.TopStart }) {
        List({ scroller: this.scroller, space: 0 }) {
          ListItem() {
            Column()
              .width('100%')
              .height(this.topInset + Ui.TITLE_BAR_H)
          }

          if (this.state === 1) {
            ListItem() {
              LoadingView()
            }
          } else if (this.state === 3) {
            ListItem() {
              ErrorView({ text: $r('app.string.state_error'), detail: this.err, onRetry: () => { this.load(); } })
            }
          } else if (this.state === 4) {
            ListItem() {
              EmptyView({ text: $r('app.string.detail_no_chapter') })
            }
          } else if (this.state === 5) {
            ListItem() {
              this.blockedView()
            }
          } else {
            ListItem() {
              this.header()
            }
            ListItem() {
              this.briefBlock()
            }
            ListItem() {
              this.groupChips()
            }
            ListItem() {
              this.chapterWall()
            }
          }

          ListItem() {
            Column()
              .width('100%')
              .height(this.bottomInset + Ui.CONTENT_END_EXTRA + 24)
          }
        }
        .width('100%')
        .height('100%')
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring)
      }
    }
    .titleMode(HdsNavDestinationTitleMode.MINI)
    .titleBar(HdsBars.titleBar(this.blocked
      ? $r('app.string.filter_blocked_title')
      : (this.detail !== undefined && this.detail.name.length > 0 ? this.detail.name : this.param.name),
      this.materialTier, true))
    .bindToScrollable([this.scroller])
    // ★ 从阅读页 pop 回来时本组件被 NavPathStack 复用、`aboutToAppear` 不会再跑，
    //   `this.local` 还是进阅读前的旧值 → 按钮文案停留在"开始阅读"（或旧进度的
    //   "继续阅读"）。每次页面重新露出来都现读一次进度，让按钮状态跟上真实进度。
    //   （进度页码变化不会 bump APP_HISTORY——它是 history.length，所以版本键用不上。）
    .onShown(() => {
      this.local = LocalLibrary.progressOf(this.param.pathWord);
    })
  }
}

/**
 * 章节小节（详情页专用的展示模型）。
 *
 * 只是 UI 分组：真正决定"下一话"的仍是 `Api.chapters` 的扁平顺序，
 * 所以这里可以随意切、随意倒，阅读器不受影响。
 */
class ChapterGroupVM {
  key: string = '';
  id: number = 0;
  /** 小节标题（组名，如「单话」「单行本 · 卷」；空串表示不显示标题） */
  title: string = '';
  list: Array<Chapter> = [];
}
