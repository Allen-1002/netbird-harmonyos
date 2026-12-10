import { NbCore } from '../common/NbCore';
import { ConfigView, LoginRequiredResult, StatusView } from '../common/Models';
import { VpnController } from '../common/VpnController';
import { copyText, errMsg, formatDuration, statusText, showToast } from '../common/Ui';
import { CARD } from '../common/Material';
import { VpnToggle } from './VpnToggle';
import { ExitNodeCard } from './ExitNodeCard';

const IDLE_STATUS: StatusView = {
  running: false, status: 'Idle', connState: 'disconnected', address: '', lastError: '',
  peersConnected: 0, peersTotal: 0, uptimeSec: 0, sessionExpiresAt: 0
};

@Component
export struct HomeTab {
  @StorageProp('safeBottom') safeBottom: number = 0;
  @StorageLink('pausedSsid') pausedSsid: string = '';
  @StorageLink('status') status: StatusView = IDLE_STATUS;
  @StorageLink('loginBusy') loginBusy: boolean = false;
  @State busy: boolean = false;
  @State server: string = '';
  @State registered: boolean = false;
  @State hint: string = '';
  onNavigate: (index: number) => void = (index: number) => {
  };

  aboutToAppear(): void {
    this.loadConfig();
  }

  private loadConfig(): void {
    try {
      const cfg: ConfigView = NbCore.callSync<ConfigView>('getConfig');
      this.server = cfg.managementUrl;
      this.registered = cfg.registered;
    } catch (e) {
      this.hint = errMsg(e);
    }
  }

  private toast(msg: string): void {
    showToast(this.getUIContext(), msg);
  }

  private connected(): boolean {
    return this.status.running;
  }

  private stateColor(): ResourceColor {
    if (this.status.status === 'NeedsLogin' || this.status.status === 'LoginFailed' ||
      this.status.status === 'SessionExpired') {
      return $r('app.color.nb_err');
    }
    if (!this.status.running) {
      return $r('app.color.nb_text_secondary');
    }
    return this.status.connState === 'connected' ? $r('app.color.nb_ok') : $r('app.color.nb_warn');
  }

  private async onToggle(): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    this.hint = '';
    try {
      if (this.connected() || VpnController.isWanted()) {
        await VpnController.disconnect();
        return;
      }
      this.loadConfig();
      if (!this.registered) {
        this.toast('请先在“设置”中填写服务器地址并登录');
        this.onNavigate(3);
        return;
      }
      let needLogin: boolean = false;
      try {
        const r: LoginRequiredResult = await NbCore.call<LoginRequiredResult>('isLoginRequired');
        needLogin = r.required;
      } catch (e) {
        // 服务器暂时不可达：仍然启动引擎，由引擎自行重试
        this.hint = `检查登录状态失败：${errMsg(e)}`;
      }
      if (needLogin) {
        this.hint = '需要重新登录，正在打开 SSO…';
        this.loginBusy = true;
        try {
          await NbCore.call<Object>('loginSSO');
        } finally {
          this.loginBusy = false;
        }
        this.hint = '';
      }
      await VpnController.connect();
    } catch (e) {
      this.hint = errMsg(e);
    } finally {
      this.busy = false;
    }
  }

  private isTransitioning(): boolean {
    if (this.busy) {
      return true;
    }
    if (this.pausedSsid.length > 0) {
      return false;
    }
    return VpnController.isWanted() && !(this.status.running && this.status.connState === 'connected');
  }

  private isOn(): boolean {
    return this.connected() || VpnController.isWanted();
  }

  private host(): string {
    if (this.server.length === 0) {
      return '未设置服务器';
    }
    return this.server.replace(/^https?:\/\//, '').replace(/\/.*$/, '');
  }

  private address(): string {
    return this.status.address.length > 0 ? this.status.address : '—';
  }

  private detailLine(): string {
    if (this.pausedSsid.length > 0) {
      return `已连接信任的 Wi‑Fi「${this.pausedSsid}」，离开后自动恢复`;
    }
    if (!this.status.running) {
      return '点击开关连接到你的 NetBird 网络';
    }
    return `${this.status.peersConnected} / ${this.status.peersTotal} 个节点在线 · 已运行 ${formatDuration(this.status.uptimeSec)}`;
  }

  private needsRelogin(): boolean {
    return this.status.status === 'NeedsLogin' || this.status.status === 'SessionExpired';
  }

  private async relogin(): Promise<void> {
    this.loginBusy = true;
    try {
      await NbCore.call<Object>('loginSSO');
      this.toast('登录成功，正在重连');
      await VpnController.disconnect();
      await VpnController.connect();
    } catch (e) {
      this.hint = errMsg(e);
    } finally {
      this.loginBusy = false;
    }
  }

  build() {
    Stack({ alignContent: Alignment.Top }) {
      // 顶部光晕画在 Index 的全屏背景层里（需要铺到状态栏下面）

      Column() {
        // 服务器标签（对应 iOS 的 ProfileBadge）
        Row({ space: 6 }) {
          Column().width(8).height(8).borderRadius(4).backgroundColor(this.stateColor())
          Text(this.host()).fontSize(13).fontColor($r('app.color.nb_text_secondary')).maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .padding({ left: 12, right: 12, top: 6, bottom: 6 })
        .borderRadius(16)
        .attributeModifier(CARD)
        .margin({ top: 12 })
        .onClick(() => {
          this.onNavigate(3);
        })

        Blank()

        Column({ space: 22 }) {
          Image($r('app.media.startIcon')).width(64).height(64).borderRadius(16)
          VpnToggle({
            isOn: this.isOn(),
            transitioning: this.isTransitioning(),
            locked: this.busy || this.loginBusy,
            onTap: () => {
              this.onToggle();
            }
          })
          Text(this.pausedSsid.length > 0 ? '已暂停' :
            statusText(this.status.status, this.status.connState, this.status.running))
            .fontSize(20).fontWeight(FontWeight.Bold).fontColor($r('app.color.nb_text'))
          Column({ space: 8 }) {
            Row({ space: 6 }) {
              Text(this.address()).fontSize(15).fontFamily('monospace').fontColor($r('app.color.nb_text'))
              if (this.status.address.length > 0) {
                SymbolGlyph($r('sys.symbol.square_on_square_fill')).fontSize(14)
                  .fontColor([$r('app.color.nb_text_secondary')])
              }
            }
            .onClick(() => {
              if (this.status.address.length > 0) {
                copyText(this.status.address);
                this.toast('已复制地址');
              }
            })
            Text(this.detailLine()).fontSize(13).fontColor($r('app.color.nb_text_secondary'))
          }
          if (this.hint.length > 0) {
            Text(this.hint).fontSize(13).fontColor($r('app.color.nb_err')).textAlign(TextAlign.Center)
              .padding({ left: 24, right: 24 })
          }
          if (this.pausedSsid.length > 0) {
            Button('仍然连接').fontSize(15).height(40).backgroundColor($r('app.color.nb_primary'))
              .onClick(() => {
                VpnController.connectAnyway();
              })
          }
          if (this.needsRelogin()) {
            Button('重新登录').fontSize(15).height(40).backgroundColor($r('app.color.nb_primary'))
              .enabled(!this.loginBusy)
              .onClick(() => {
                this.relogin();
              })
          }
        }
        .alignItems(HorizontalAlign.Center)

        Blank()

        ExitNodeCard({ active: this.status.running })
          .padding({ left: 16, right: 16 })
          .margin({ bottom: 112 + this.safeBottom }) // 给悬浮页签栏留位置
      }
      .width('100%')
      .height('100%')
    }
    .width('100%')
    .height('100%')
    .onVisibleAreaChange([0.5], (visible: boolean) => {
      if (visible) {
        this.loadConfig();
      }
    })
  }
}
