import { HdsNavigation, HdsTabs, HdsTabsController, HdsNavigationTitleMode, BlurStrategy } from '@kit.UIDesignKit';
import { HomeScreen } from '../screens/HomeScreen';
import { RankScreen } from '../screens/RankScreen';
import { SearchScreen } from '../screens/SearchScreen';
import { LibraryScreen, PAD_FOCUS_KEY } from '../screens/LibraryScreen';
import { MineScreen } from '../screens/MineScreen';
import { ComicListPage } from '../screens/ComicListPage';
import { ComicDetailPage } from '../screens/ComicDetailPage';
import { ReaderPage } from '../screens/ReaderPage';
import { SettingsPage } from '../screens/SettingsPage';
import { LoginPage } from '../screens/LoginPage';
import { DownloadChaptersPage } from '../screens/DownloadChaptersPage';
import { MhgWebHost } from '../components/MhgWebHost';
import { MhgBridge } from '../logic/MhgBridge';
import { RotateHintButton } from '../components/RotateHint';
import { Follow } from '../state/Follow';
import { HdsBars, TabsGlassFallback } from '../common/HdsBars';
import { SystemMaterial, MaterialTier } from '../common/SystemMaterial';
import { ImmersiveWindow } from '../common/ImmersiveWindow';
import { Ui, Icons } from '../common/Ui';
import {
  Routes, ListParam, DetailParam, ReaderParam,
  asListParam, asDetailParam, asReaderParam, asDlParam
} from '../navigation/Routes';

/** 页签元数据 */
class TabMeta {
  symbol: Resource;
  symbolOn: Resource;
  label: Resource;
  title: Resource;

  constructor(symbol: Resource, symbolOn: Resource, label: Resource, title: Resource) {
    this.symbol = symbol;
    this.symbolOn = symbolOn;
    this.label = label;
    this.title = title;
  }
}

/**
 * 应用外壳。
 *
 * ## 浮起三条件缺一不可
 *
 * `.vertical(false)` + `.barPosition(BarPosition.End)` + `.barOverlap(true)` ——
 * 少任何一个，HDS 页签条就退回"贴在底部占位"的老样子，沉浸光感也就没有
 * "内容从玻璃下面穿过"的效果了。
 *
 * ## 让位契约
 *
 * 顶栏（`avoidLayoutSafeArea: true`）与页签条（`barOverlap(true)`）都浮在内容之上、
 * **不占布局**。所以让位只能由各页在**滚动内容的首/末 item**里做
 * （`TopSpacer` / `BottomSpacer`，或 `contentStartOffset` / `contentEndOffset`）。
 * 根容器**绝不能加 padding** —— 那会把列表视口整体下移，内容再也滚不到顶栏下面，
 * 顶栏的滚动渐变模糊就没有素材可模糊，表现为"顶栏一直没效果"。
 */
@Entry
@Component
struct Index {
  /**
   * 路由栈。**刻意不加 `@Provide`**：各页面把 `stack` 声明为普通成员接收它，
   * 而 `@Provide` 属性不允许赋给普通属性（会报
   * `The '@Provide' property 'pathStack' cannot be assigned to the 'regular' property 'stack'`）。
   * NavPathStack 是引用类型，普通成员传递同样能让所有页面共享同一个栈。
   */
  pathStack: NavPathStack = new NavPathStack();

  @StorageProp(ImmersiveWindow.KEY_TOP) topInset: number = 0;
  @StorageProp(ImmersiveWindow.KEY_BOTTOM) bottomInset: number = 0;
  @StorageProp(SystemMaterial.KEY_TIER) materialTier: MaterialTier = MaterialTier.AUTO;
  /** 隐藏的其他图源网页宿主是否需要挂起（按需，见 `MhgBridge.ensureHost`） */
  @StorageProp(MhgBridge.KEY_HOST) hostOn: boolean = false;

  @State selected: number = 0;

  private tabController: HdsTabsController = new HdsTabsController();
  private scrollers: Array<Scroller> = [
    new Scroller(), new Scroller(), new Scroller(), new Scroller(), new Scroller()
  ];
  /**
   * 书架页的三个滚动容器（订阅 Grid / 历史 List / 下载 List）。
   * `bindToScrollable` 在选中书架页时绑这一组 —— 标题栏的滚动渐变模糊据此跟手。
   */
  private libScrollers: Array<Scroller> = [
    new Scroller(), new Scroller(), new Scroller(), new Scroller()
  ];
  private fallback: TabsGlassFallback = new TabsGlassFallback();

  private tabs: Array<TabMeta> = [
    new TabMeta(Icons.home, Icons.homeOn, $r('app.string.tab_home'), $r('app.string.tab_home')),
    new TabMeta(Icons.rank, Icons.rankOn, $r('app.string.tab_rank'), $r('app.string.rank_title')),
    new TabMeta(Icons.search, Icons.search, $r('app.string.tab_search'), $r('app.string.tab_search')),
    new TabMeta(Icons.library, Icons.libraryOn, $r('app.string.tab_library'), $r('app.string.library_title')),
    new TabMeta(Icons.mine, Icons.mineOn, $r('app.string.tab_mine'), $r('app.string.mine_title'))
  ];

  private goLibrary(tab: number): void {
    this.selected = 3;
    this.tabController.changeIndex(3);
  }

  /**
   * 系统返回键 / 侧滑返回。
   *
   * ★ 书架（平板横屏）把某一栏"展开成整页"后，若用户点进漫画再返回，
   *   真机上出现过**左上角「返回三栏」点不动、整页卡在单栏**的现场
   *   （触摸事件被残留的覆盖层吃掉）。这里给一个完全不依赖触摸的退出口：
   *   没有下级页面时，返回键优先用来"收起展开的栏"。
   */
  onBackPress(): boolean {
    if (this.pathStack.size() > 0) {
      return false;
    }
    if (this.selected === 3) {
      const focus: number | undefined = AppStorage.get<number>(PAD_FOCUS_KEY);
      if (focus !== undefined && focus >= 0) {
        AppStorage.setOrCreate(PAD_FOCUS_KEY, -1);
        return true;
      }
    }
    return false;
  }

  @Builder
  TabItem(index: number) {
    Column({ space: 3 }) {
      SymbolGlyph(this.selected === index ? this.tabs[index].symbolOn : this.tabs[index].symbol)
        .fontSize(23)
        .fontColor([this.selected === index
          ? $r('app.color.brand_primary')
          : $r('app.color.text_secondary')])
      Text(this.tabs[index].label)
        .fontSize(10)
        .fontWeight(this.selected === index ? FontWeight.Medium : FontWeight.Normal)
        .fontColor(this.selected === index
          ? $r('app.color.brand_primary')
          : $r('app.color.text_secondary'))
    }
    .width('100%')
    .height(Ui.TAB_BAR_H)
    .justifyContent(FlexAlign.Center)
  }

  /**
   * NavDestination 统一入口。
   *
   * 参数一律先过 `asXxxParam` 收敛：`pushPath` 带过来的是 `ESObject`，
   * 页面里直接 `as` 断言的话，漏一个字段就会炸在某个不知名的 `Text` 上
   * （错误栈只指到渲染层，看不出是参数问题）。
   */
  @Builder
  destBuilder(name: string, param: ESObject) {
    if (name === Routes.DETAIL) {
      ComicDetailPage({ param: asDetailParam(param), stack: this.pathStack })
    } else if (name === Routes.READER) {
      ReaderPage({ param: asReaderParam(param), stack: this.pathStack })
    } else if (name === Routes.LIST) {
      ComicListPage({ param: asListParam(param), stack: this.pathStack })
    } else if (name === Routes.SETTINGS) {
      SettingsPage({ stack: this.pathStack })
    } else if (name === Routes.LOGIN) {
      LoginPage({ stack: this.pathStack })
    } else if (name === Routes.DL_CHAPTERS) {
      DownloadChaptersPage({ param: asDlParam(param), stack: this.pathStack })
    }
  }

  build() {
    HdsNavigation(this.pathStack) {
      // ★ 隐藏的网页宿主垫在**最底层**：其他图源的章节图片地址只有页面脚本跑起来才有，
      //   整个进程需要永远挂着一个 Web。放在页签内容后面（而不是上面）是为了
      //   彻底避免它抢触摸 —— 即使 `hitTestBehavior(None)` 哪天失效，也只是被盖住而已。
      //   它尺寸 360×640、透明度 0.01，肉眼不可见。
      Stack({ alignContent: Alignment.TopStart }) {
        if (this.hostOn) {
          MhgWebHost()
        }

        HdsTabs({ barPosition: BarPosition.End, controller: this.tabController }) {
        TabContent() {
          HomeScreen({ stack: this.pathStack, scroller: this.scrollers[0] })
        }
        .tabBar(this.TabItem(0))

        TabContent() {
          RankScreen({ stack: this.pathStack, scroller: this.scrollers[1] })
        }
        .tabBar(this.TabItem(1))

        TabContent() {
          SearchScreen({ stack: this.pathStack })
        }
        .tabBar(this.TabItem(2))

        TabContent() {
          LibraryScreen({ stack: this.pathStack, scrollers: this.libScrollers })
        }
        .tabBar(this.TabItem(3))

        TabContent() {
          MineScreen({ stack: this.pathStack, goLibrary: (t: number) => { this.goLibrary(t); } })
        }
        .tabBar(this.TabItem(4))
      }
      .width('100%')
      .height('100%')
      .vertical(false)
      .barPosition(BarPosition.End)
      .barOverlap(true)
      .barHeight(Ui.TAB_BAR_H)
      .barFloatingStyle(HdsBars.tabsFloating(this.bottomInset, this.materialTier))
      .blurStrategy(BlurStrategy.ADAPTIVE)
      .attributeModifier(this.fallback)
      .onChange((i: number) => {
        this.selected = i;
        const s: Scroller = this.scrollers[i];
        if (s !== undefined) {
          this.pathStack.clear();
        }
        // 切到「书架」时顺手查一次追更：TabContent 只创建一次，
        // 光靠 LibraryScreen.aboutToAppear 的话整个进程生命周期里只会查一次。
        // `Follow.refresh(false)` 内部有 10 分钟节流 + 串行 + 单次上限，不会打疼接口。
        if (i === 3) {
          Follow.refresh(false).then(() => {
            // 角标由 followVersion 驱动刷新，这里不用再做什么
          }).catch(() => {
            // refresh 内部已逐条吞异常，这里只是兜一层，避免未处理的 Promise
          });
        }
      })
      }
      // 手动旋转按钮：直接挂在根 Stack 下（不是自定义组件内部），
      // 否则 .position 会以组件为参照系，右下角定位会偏。
      RotateHintButton()
      .width('100%')
      .height('100%')
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.page_background'))
    // 注意：**不要**在这里加 `.expandSafeArea(...)`。实测它是空操作 ——
    // 布局本来就已经是满屏（`root` 的 origBounds = [0,0][1280,2832]），
    // 没有任何"待展开的安全区"。`uitest dumpLayout` 里的 `bounds` 与 `origBounds`
    // 不等，含义是"**去掉被系统状态栏压住的那一段之后**剩下的矩形"，不是被裁掉了：
    //   设置页 TitleBar  origBounds [0,0][1280,196]   bounds [0,137][1280,196]
    //   标题文字 设置      origBounds [224,57][364,139] bounds [224,137][364,139]
    // 也就是说顶栏确实画在 y=0..196，而状态栏盖住 0..137 —— 标题只剩底下 2px。
    // HDS 的顶栏自己把这段让位算进去了（bar 高 = 状态栏 + 56vp，内容落在下面 56vp），
    // 但 **NavDestination 自带的系统顶栏是固定 56vp、不含让位**，SDK 也没给开关
    // （`NavigationTitleOptions` 只有 backgroundColor/backgroundBlurStyle/backgroundEffect/
    //  barStyle/paddingStart）。历史上二级页因此 `.hideTitleBar(true)` + 自绘顶栏；
    //  现在统一改成 HDS 的 `HdsNavDestination` + 同一个 `HdsBars.titleBar`（见 README 第四节），
    //  自绘那版拿不到 `systemMaterialEffect`，只能做到"磨砂"而不是"沉浸光感"。
    .titleMode(HdsNavigationTitleMode.MINI)
    .hideBackButton(true)
    .mode(NavigationMode.Stack)
    // 不绑 scrollable，顶栏的滚动渐变模糊不会跟手，而且**不报任何错**。
    // 书架页（3）用自己的一组成员滚动容器（订阅 Grid / 历史 List / 下载 List）——
    // 它的分段栏是悬浮的、内容在滚动流里，三个容器都要接进来。
    .bindToScrollable(this.selected === 3
      ? this.libScrollers
      : [this.scrollers[this.selected]])
    .titleBar(HdsBars.titleBar(this.tabs[this.selected].title, this.materialTier, true))
    .navDestination(this.destBuilder)
  }
}