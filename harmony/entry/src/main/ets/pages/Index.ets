import { SymbolGlyphModifier } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { webview } from '@kit.ArkWeb';
import { NbCore } from '../common/NbCore';
import { OpenUrlEvent, StatusView } from '../common/Models';
import { copyText, errMsg, openUrl, showToast } from '../common/Ui';
import { HomeTab } from '../components/HomeTab';
import { PeersTab } from '../components/PeersTab';
import { NetworksTab } from '../components/NetworksTab';
import { SettingsTab } from '../components/SettingsTab';
import { CARD, FloatingBar, Material, floatingBarSupported } from '../common/Material';

const IDLE_STATUS: StatusView = {
  running: false, status: 'Idle', connState: 'disconnected', address: '', lastError: '',
  peersConnected: 0, peersTotal: 0, uptimeSec: 0, sessionExpiresAt: 0
};

@Entry
@Component
struct Index {
  @StorageLink('coreError') coreError: string = '';
  @StorageLink('status') status: StatusView = IDLE_STATUS;
  @StorageLink('ssoUrl') ssoUrl: string = '';
  @StorageLink('ssoUserCode') ssoUserCode: string = '';
  @StorageLink('loginBusy') loginBusy: boolean = false;
  @State currentTab: number = 0;
  @StorageProp('safeTop') safeTop: number = 0;
  @StorageProp('safeBottom') safeBottom: number = 0;
  @State showSsoWeb: boolean = false;
  private webController: webview.WebviewController = new webview.WebviewController();
  private timer: number = -1;
  private onOpenUrl: (payload: string) => void = (payload: string) => {
    const ev: OpenUrlEvent = JSON.parse(payload) as OpenUrlEvent;
    this.ssoUrl = ev.url;
    this.ssoUserCode = ev.userCode;
    // 默认在应用内 Web 组件中完成 SSO：PKCE 回调由本进程在 localhost 上接收，
    // 应用保持在前台就不会被系统冻结而丢失回调。
    this.showSsoWeb = true;
  };
  private onLoginSuccess: (payload: string) => void = (payload: string) => {
    this.ssoUrl = '';
    this.ssoUserCode = '';
    this.showSsoWeb = false;
    this.toast('登录成功');
  };

  private openInBrowser(): void {
    const ctx: common.UIAbilityContext = AppStorage.get<common.UIAbilityContext>('uiContext') as common.UIAbilityContext;
    this.showSsoWeb = false;
    openUrl(ctx, this.ssoUrl).catch((e: Object) => {
      this.toast(`无法打开浏览器：${errMsg(e)}`);
    });
  }

  private cancelSso(): void {
    try {
      NbCore.callSync<Object>('cancelLogin');
    } catch (e) {
      // ignore
    }
    this.ssoUrl = '';
    this.ssoUserCode = '';
    this.showSsoWeb = false;
  }

  @Builder
  ssoWebSheet() {
    Column({ space: 6 }) {
      Row({ space: 8 }) {
        if (this.ssoUserCode.length > 0) {
          Text(`设备码 ${this.ssoUserCode}`).fontSize(13).fontColor($r('app.color.nb_text'))
        }
        Blank()
        Button('系统浏览器').fontSize(13).height(30).backgroundColor($r('app.color.nb_text_secondary'))
          .onClick(() => {
            this.openInBrowser();
          })
        Button('取消').fontSize(13).height(30).backgroundColor($r('app.color.nb_err'))
          .onClick(() => {
            this.cancelSso();
          })
      }.width('100%').padding({ left: 12, right: 12 })
      Web({ src: this.ssoUrl, controller: this.webController })
        .domStorageAccess(true)
        .javaScriptAccess(true)
        .layoutWeight(1)
    }
    .height('100%')
  }

  aboutToAppear(): void {
    NbCore.on('openUrl', this.onOpenUrl);
    NbCore.on('loginSuccess', this.onLoginSuccess);
  }

  aboutToDisappear(): void {
    NbCore.off('openUrl', this.onOpenUrl);
    NbCore.off('loginSuccess', this.onLoginSuccess);
    this.stopPolling();
  }

  onPageShow(): void {
    this.startPolling();
  }

  onPageHide(): void {
    this.stopPolling();
  }

  private startPolling(): void {
    if (this.timer >= 0) {
      return;
    }
    this.refreshStatus();
    this.timer = setInterval(() => {
      this.refreshStatus();
    }, 2000);
  }

  private stopPolling(): void {
    if (this.timer >= 0) {
      clearInterval(this.timer);
      this.timer = -1;
    }
  }

  private async refreshStatus(): Promise<void> {
    if (!NbCore.isLoaded()) {
      return;
    }
    try {
      this.status = await NbCore.call<StatusView>('status');
    } catch (e) {
      this.status = IDLE_STATUS;
    }
  }

  private toast(msg: string): void {
    showToast(this.getUIContext(), msg);
  }

  private tabStyle(title: string, normal: Resource, selected: Resource): BottomTabBarStyle {
    return new BottomTabBarStyle({
      normal: new SymbolGlyphModifier(normal).fontColor([$r('app.color.nb_text_secondary')]),
      selected: new SymbolGlyphModifier(selected).fontColor([$r('app.color.nb_primary')])
    }, title)
      .labelStyle({ unselectedColor: $r('app.color.nb_text_secondary'), selectedColor: $r('app.color.nb_primary') });
  }

  @Builder
  ssoPanel() {
    Column({ space: 10 }) {
      Text('SSO 登录').fontSize(17).fontWeight(FontWeight.Bold).fontColor($r('app.color.nb_text'))
      Text('请在浏览器中完成登录后回到本应用。登录期间请勿关闭 NetBird；若浏览器未打开，可复制链接手动访问。')
        .fontSize(13).fontColor($r('app.color.nb_text_secondary'))
      if (this.ssoUserCode.length > 0) {
        Text(`设备码：${this.ssoUserCode}`).fontSize(15).fontColor($r('app.color.nb_text')).copyOption(CopyOptions.LocalDevice)
      }
      Text(this.ssoUrl).fontSize(12).fontColor($r('app.color.nb_text_secondary')).maxLines(3)
        .textOverflow({ overflow: TextOverflow.Ellipsis }).copyOption(CopyOptions.LocalDevice)
      Row({ space: 10 }) {
        Button('应用内登录').layoutWeight(1).backgroundColor($r('app.color.nb_primary'))
          .onClick(() => {
            this.showSsoWeb = true;
          })
        Button('复制链接').layoutWeight(1).backgroundColor($r('app.color.nb_primary'))
          .onClick(() => {
            copyText(this.ssoUrl);
            this.toast('已复制');
          })
        Button('取消登录').layoutWeight(1).backgroundColor($r('app.color.nb_text_secondary'))
          .onClick(() => {
            this.cancelSso();
          })
      }.width('100%')
    }
    .padding(16)
    .margin(12)
    .borderRadius(18)
    .attributeModifier(CARD)
  }

  private glowColor(): Resource {
    const s: StatusView = this.status;
    return s.running ? $r('app.color.nb_glow') : $r('app.color.nb_glow_idle');
  }

  build() {
    Stack({ alignContent: Alignment.Bottom }) {
      // 背景铺到状态栏和底部手势条下面，消除系统栏区域的白色色差；
      // 首页顶部的品牌色光晕（连接后变亮）也画在这一层，才能延伸到状态栏下面
      Column() {
        Column()
          .width('100%')
          .height('60%')
          .radialGradient({
            center: ['50%', '0%'],
            radius: '90%',
            colors: [[this.glowColor(), 0.0], [Color.Transparent, 1.0]]
          })
          .opacity(this.currentTab === 0 ? 1 : 0)
          .animation({ duration: 400, curve: Curve.EaseInOut })
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.Start)
      .backgroundColor($r('app.color.nb_bg'))
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])

      Column() {
        if (this.coreError.length > 0) {
          Text(`Go 核心加载失败：${this.coreError}`)
            .fontSize(13).fontColor(Color.White).backgroundColor($r('app.color.nb_err'))
            .padding(10).width('100%')
        }
        Tabs({ barPosition: BarPosition.End, index: this.currentTab }) {
          TabContent() {
            HomeTab({ onNavigate: (i: number) => { this.currentTab = i; } })
          }.tabBar(this.tabStyle('首页', $r('sys.symbol.house'), $r('sys.symbol.house_fill')))

          TabContent() {
            PeersTab({ active: this.currentTab === 1 })
          }.tabBar(this.tabStyle('节点', $r('sys.symbol.person_2'), $r('sys.symbol.person_2_fill')))

          TabContent() {
            NetworksTab({ active: this.currentTab === 2 })
          }.tabBar(this.tabStyle('网络', $r('sys.symbol.wifi_router'), $r('sys.symbol.wifi_router_fill')))

          TabContent() {
            SettingsTab()
          }.tabBar(this.tabStyle('设置', $r('sys.symbol.gearshape'), $r('sys.symbol.gearshape_fill')))
        }
        .layoutWeight(1)
        .attributeModifier(new FloatingBar(this.safeBottom))
        .onChange((i: number) => {
          this.currentTab = i;
        })
      }
      .width('100%')
      .height('100%')
      // 全屏布局下内容自己避让状态栏和手势条
      // 悬浮底栏时让 Tabs 铺到屏幕底部（底栏自己抬高），否则按手势条留白
      .padding({ top: this.safeTop, bottom: floatingBarSupported() ? 0 : this.safeBottom })

      if (this.ssoUrl.length > 0 && !this.showSsoWeb) {
        this.ssoPanel()
      }
    }
    .width('100%')
    .height('100%')
    .bindSheet($$this.showSsoWeb, this.ssoWebSheet(), {
      height: SheetSize.LARGE,
      systemMaterial: Material.sheet(),
      title: { title: 'SSO 登录' },
      dragBar: true
    })
  }
}
