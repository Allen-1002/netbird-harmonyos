import { NbCore } from '../common/NbCore';
import { CARD } from '../common/Material';
import { ConfigView, LogsView, PreferencesView, ProfileView, ServerCheckResult, StatusView } from '../common/Models';
import { VpnController } from '../common/VpnController';
import { WifiRuleConfig, WifiRules } from '../common/WifiRules';
import { copyText, errMsg, showToast } from '../common/Ui';

interface UrlArgs {
  url: string;
}

interface SetupKeyArgs {
  setupKey: string;
  deviceName: string;
}

interface ProfileArgs {
  id: string;
  name: string;
}

interface MaxBytesArgs {
  maxBytes: number;
}

const EMPTY_PREFS: PreferencesView = {
  rosenpassEnabled: false, rosenpassPermissive: false, disableClientRoutes: false, disableServerRoutes: false,
  disableDns: false, disableFirewall: false, blockInbound: false, disableIpv6: false, serverSshAllowed: false,
  forceRelay: false
};

@Component
export struct SettingsTab {
  @StorageProp('safeBottom') safeBottom: number = 0;
  @StorageLink('loginBusy') loginBusy: boolean = false;
  @StorageLink('coreVersion') coreVersion: string = '';
  @StorageLink('wifiRules') wifiRules: WifiRuleConfig = { enabled: false, ssids: [] };
  @State newSsid: string = '';
  @State currentSsid: string = '';
  @State serverUrl: string = '';
  @State savedUrl: string = '';
  @State ssoSupported: boolean = true;
  @State registered: boolean = false;
  @State setupKey: string = '';
  @State deviceName: string = '';
  @State prefs: PreferencesView = EMPTY_PREFS;
  @State profiles: ProfileView[] = [];
  @State newProfile: string = '';
  @State busy: string = '';
  @State showLogs: boolean = false;
  @State logs: string = '';
  @State logRole: string = 'vpn';
  @State traceLog: boolean = false;

  aboutToAppear(): void {
    this.reload();
  }

  private toast(msg: string): void {
    showToast(this.getUIContext(), msg);
  }

  private reload(): void {
    try {
      const cfg: ConfigView = NbCore.callSync<ConfigView>('getConfig');
      this.serverUrl = cfg.managementUrl;
      this.savedUrl = cfg.managementUrl;
      this.registered = cfg.registered;
      this.prefs = cfg.preferences;
      this.profiles = NbCore.callSync<ProfileView[]>('listProfiles');
    } catch (e) {
      this.toast(errMsg(e));
    }
  }

  private async vpnRunning(): Promise<boolean> {
    try {
      const st: StatusView = await NbCore.call<StatusView>('status');
      return st.running;
    } catch (e) {
      return false;
    }
  }

  private async run(tag: string, fn: () => Promise<void>): Promise<void> {
    if (this.busy.length > 0) {
      return;
    }
    this.busy = tag;
    try {
      await fn();
    } catch (e) {
      this.toast(errMsg(e));
    } finally {
      this.busy = '';
    }
  }

  private async saveServer(): Promise<void> {
    await this.run('server', async () => {
      const args: UrlArgs = { url: this.serverUrl.trim() };
      const r: ServerCheckResult = await NbCore.call<ServerCheckResult>('setServer', args);
      this.ssoSupported = r.ssoSupported;
      this.reload();
      this.toast(r.ssoSupported ? '服务器可用，支持 SSO 登录' : '服务器可用（未启用 SSO，请使用 Setup Key）');
    });
  }

  private async loginSSO(): Promise<void> {
    await this.run('sso', async () => {
      this.loginBusy = true;
      try {
        await NbCore.call<Object>('loginSSO');
        this.toast('登录成功');
        this.reload();
      } finally {
        this.loginBusy = false;
      }
    });
  }

  private async loginKey(): Promise<void> {
    if (this.setupKey.trim().length === 0) {
      this.toast('请输入 Setup Key');
      return;
    }
    await this.run('key', async () => {
      const args: SetupKeyArgs = { setupKey: this.setupKey.trim(), deviceName: this.deviceName.trim() };
      await NbCore.call<Object>('loginSetupKey', args);
      this.setupKey = '';
      this.toast('注册成功');
      this.reload();
    });
  }

  private async logout(): Promise<void> {
    await this.run('logout', async () => {
      if (await this.vpnRunning()) {
        await VpnController.disconnect();
      }
      await NbCore.call<Object>('logout');
      this.toast('已注销本设备');
      this.reload();
    });
  }

  private async setPref(key: string, value: boolean): Promise<void> {
    await this.run('pref', async () => {
      const args: Record<string, boolean> = {};
      args[key] = value;
      const cfg: ConfigView = await NbCore.call<ConfigView>('setPreferences', args);
      this.prefs = cfg.preferences;
      if (await this.vpnRunning()) {
        this.toast('设置已保存，重新连接后生效');
      }
    });
  }

  private async profileOp(method: string, args: ProfileArgs): Promise<void> {
    await this.run('profile', async () => {
      if (method === 'switchProfile' && await this.vpnRunning()) {
        await VpnController.disconnect();
      }
      this.profiles = await NbCore.call<ProfileView[]>(method, args);
      this.reload();
    });
  }

  private async loadLogs(): Promise<void> {
    try {
      const args: MaxBytesArgs = { maxBytes: 128 * 1024 };
      const lv: LogsView = await NbCore.call<LogsView>('readLogs', args);
      this.logs = this.logRole === 'vpn' ? lv.vpn : lv.ui;
      if (this.logs.length === 0) {
        this.logs = '（暂无日志）';
      }
    } catch (e) {
      this.logs = errMsg(e);
    }
  }

  @Builder
  section(title: string) {
    Text(title).fontSize(13).fontColor($r('app.color.nb_text_secondary')).alignSelf(ItemAlign.Start)
      .margin({ top: 12, left: 4 })
  }

  @Builder
  prefRow(title: string, desc: string, key: string, value: boolean) {
    Row() {
      Column() {
        Text(title).fontSize(15).fontColor($r('app.color.nb_text'))
        if (desc.length > 0) {
          Text(desc).fontSize(11).fontColor($r('app.color.nb_text_secondary'))
        }
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      Toggle({ type: ToggleType.Switch, isOn: value })
        .selectedColor($r('app.color.nb_primary'))
        .onChange((on: boolean) => {
          if (on !== value) {
            this.setPref(key, on);
          }
        })
    }.width('100%').padding({ top: 8, bottom: 8 })
  }

  private saveWifi(enabled: boolean, ssids: string[]): void {
    WifiRules.save({ enabled: enabled, ssids: ssids });
  }

  private addSsid(ssid: string): void {
    const t: string = ssid.trim();
    if (t.length === 0) {
      return;
    }
    if (this.wifiRules.ssids.includes(t)) {
      this.toast('已在列表中');
      return;
    }
    const list: string[] = this.wifiRules.ssids.concat([t]);
    this.saveWifi(this.wifiRules.enabled, list);
    this.newSsid = '';
  }

  @Builder
  wifiCard() {
    Column() {
      Row() {
        Column() {
          Text('在信任的 Wi‑Fi 上自动暂停').fontSize(15).fontColor($r('app.color.nb_text'))
          Text('连上列表中的 Wi‑Fi 时暂停隧道，离开后自动恢复（应用需保持连接状态，不能被划掉）')
            .fontSize(11).fontColor($r('app.color.nb_text_secondary'))
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: this.wifiRules.enabled })
          .selectedColor($r('app.color.nb_primary'))
          .onChange((on: boolean) => {
            if (on !== this.wifiRules.enabled) {
              this.saveWifi(on, this.wifiRules.ssids);
            }
          })
      }.width('100%').padding({ top: 8, bottom: 8 })

      ForEach(this.wifiRules.ssids, (ssid: string) => {
        Divider()
        Row({ space: 8 }) {
          SymbolGlyph($r('sys.symbol.wifi')).fontSize(16).fontColor([$r('app.color.nb_text_secondary')])
          Text(ssid).fontSize(15).fontColor($r('app.color.nb_text')).layoutWeight(1)
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          if (ssid === this.currentSsid) {
            Text('当前').fontSize(11).fontColor($r('app.color.nb_primary'))
          }
          Button('移除').fontSize(13).height(28).backgroundColor($r('app.color.nb_err'))
            .onClick(() => {
              this.saveWifi(this.wifiRules.enabled, this.wifiRules.ssids.filter((x: string) => x !== ssid));
            })
        }.width('100%').padding({ top: 8, bottom: 8 })
      }, (ssid: string) => ssid)

      Divider()
      Row({ space: 8 }) {
        TextInput({ placeholder: 'Wi‑Fi 名称', text: this.newSsid })
          .fontSize(14).height(36).layoutWeight(1)
          .onChange((v: string) => {
            this.newSsid = v;
          })
        Button('添加').fontSize(13).height(32).enabled(this.newSsid.trim().length > 0)
          .backgroundColor($r('app.color.nb_primary'))
          .onClick(() => {
            this.addSsid(this.newSsid);
          })
      }.width('100%').padding({ top: 8, bottom: 4 })
      Button(this.currentSsid.length > 0 ? `添加当前 Wi‑Fi「${this.currentSsid}」` : '当前未连接 Wi‑Fi')
        .fontSize(13).height(32).width('100%').margin({ top: 4, bottom: 8 })
        .enabled(this.currentSsid.length > 0 && !this.wifiRules.ssids.includes(this.currentSsid))
        .backgroundColor($r('app.color.nb_primary'))
        .onClick(() => {
          this.addSsid(this.currentSsid);
        })
    }
    .padding({ left: 14, right: 14, top: 4, bottom: 4 }).borderRadius(18).attributeModifier(CARD)
    .onAppear(() => {
      this.currentSsid = WifiRules.currentSsid();
    })
    .onVisibleAreaChange([0.0, 1.0], (visible: boolean) => {
      if (visible) {
        this.currentSsid = WifiRules.currentSsid();
      }
    })
  }

  @Builder
  logsSheet() {
    Column({ space: 8 }) {
      Row({ space: 8 }) {
        Button('VPN 进程').fontSize(13).height(30)
          .backgroundColor(this.logRole === 'vpn' ? $r('app.color.nb_primary') : $r('app.color.nb_text_secondary'))
          .onClick(() => {
            this.logRole = 'vpn';
            this.loadLogs();
          })
        Button('界面进程').fontSize(13).height(30)
          .backgroundColor(this.logRole === 'ui' ? $r('app.color.nb_primary') : $r('app.color.nb_text_secondary'))
          .onClick(() => {
            this.logRole = 'ui';
            this.loadLogs();
          })
        Blank()
        Button('刷新').fontSize(13).height(30).onClick(() => {
          this.loadLogs();
        })
        Button('复制').fontSize(13).height(30).onClick(() => {
          copyText(this.logs);
          this.toast('已复制');
        })
      }.width('100%')
      Scroll() {
        Text(this.logs).fontSize(10).fontFamily('monospace').fontColor($r('app.color.nb_text'))
          .copyOption(CopyOptions.LocalDevice)
      }
      .layoutWeight(1)
      .initialOffset({ yOffset: 100000 })
    }
    .padding(12)
    .height('100%')
  }

  build() {
    Scroll() {
      Column({ space: 6 }) {
        Text('设置').fontSize(30).fontWeight(FontWeight.Bold).fontColor($r('app.color.nb_text'))
          .alignSelf(ItemAlign.Start).margin({ top: 20 })

        // ---------------------------------------------------------- 服务器
        this.section('管理服务器（自托管）')
        Column({ space: 8 }) {
          TextInput({ text: this.serverUrl, placeholder: 'https://netbird.example.com' })
            .type(InputType.URL)
            .onChange((v: string) => {
              this.serverUrl = v;
            })
          Row({ space: 8 }) {
            Text(this.registered ? '本设备已注册' : '本设备尚未注册').fontSize(12)
              .fontColor(this.registered ? $r('app.color.nb_ok') : $r('app.color.nb_text_secondary'))
            Blank()
            Button(this.busy === 'server' ? '检测中…' : '保存并检测')
              .fontSize(14).height(34).backgroundColor($r('app.color.nb_primary'))
              .enabled(this.busy.length === 0)
              .onClick(() => {
                this.saveServer();
              })
          }.width('100%')
          Text('填写管理服务器地址（与 Dashboard 同域名，默认端口 443）。修改服务器后需要重新登录。')
            .fontSize(11).fontColor($r('app.color.nb_text_secondary'))
        }
        .padding(14).borderRadius(18).attributeModifier(CARD)

        // ---------------------------------------------------------- 登录
        this.section('登录')
        Column({ space: 10 }) {
          Button(this.busy === 'sso' ? '等待浏览器登录…' : 'SSO 登录（浏览器）')
            .width('100%').backgroundColor($r('app.color.nb_primary'))
            .enabled(this.busy.length === 0 && this.ssoSupported)
            .onClick(() => {
              this.loginSSO();
            })
          Divider()
          TextInput({ text: this.setupKey, placeholder: 'Setup Key（如 xxxxxxxx-xxxx-xxxx-…）' })
            .type(InputType.Password)
            .onChange((v: string) => {
              this.setupKey = v;
            })
          TextInput({ text: this.deviceName, placeholder: '设备名称（可选，默认为机型名）' })
            .onChange((v: string) => {
              this.deviceName = v;
            })
          Button(this.busy === 'key' ? '注册中…' : '使用 Setup Key 注册')
            .width('100%').backgroundColor($r('app.color.nb_primary'))
            .enabled(this.busy.length === 0)
            .onClick(() => {
              this.loginKey();
            })
          if (this.registered) {
            Divider()
            Button('注销本设备').width('100%').backgroundColor($r('app.color.nb_err'))
              .enabled(this.busy.length === 0)
              .onClick(() => {
                this.logout();
              })
          }
        }
        .padding(14).borderRadius(18).attributeModifier(CARD)

        // ---------------------------------------------------------- 信任 Wi‑Fi
        this.section('信任的 Wi‑Fi')
        this.wifiCard()

        // ---------------------------------------------------------- 选项
        this.section('连接选项（重新连接后生效）')
        Column() {
          this.prefRow('启用 Rosenpass', '后量子安全的密钥交换', 'rosenpassEnabled', this.prefs.rosenpassEnabled)
          Divider()
          this.prefRow('Rosenpass 宽松模式', '允许与未启用 Rosenpass 的节点通信', 'rosenpassPermissive',
            this.prefs.rosenpassPermissive)
          Divider()
          this.prefRow('禁用客户端路由', '不使用其他节点通告的网络路由', 'disableClientRoutes',
            this.prefs.disableClientRoutes)
          Divider()
          this.prefRow('禁用 DNS', '不接管系统 DNS（内网域名将无法解析）', 'disableDns', this.prefs.disableDns)
          Divider()
          this.prefRow('阻止入站连接', '其他节点不能主动访问本机', 'blockInbound', this.prefs.blockInbound)
          Divider()
          this.prefRow('禁用 IPv6', '隧道内只使用 IPv4', 'disableIpv6', this.prefs.disableIpv6)
          Divider()
          this.prefRow('禁用防火墙', '关闭用户态 ACL 过滤', 'disableFirewall', this.prefs.disableFirewall)
        }
        .padding({ left: 14, right: 14, top: 4, bottom: 4 }).borderRadius(18).attributeModifier(CARD)

        // ---------------------------------------------------------- 配置文件
        this.section('配置文件（多账号/多服务器）')
        Column({ space: 6 }) {
          ForEach(this.profiles, (p: ProfileView) => {
            Row({ space: 8 }) {
              Column() {
                Text(p.name + (p.isActive ? '（当前）' : '')).fontSize(15).fontColor($r('app.color.nb_text'))
                if (p.email.length > 0) {
                  Text(p.email).fontSize(11).fontColor($r('app.color.nb_text_secondary'))
                }
              }.alignItems(HorizontalAlign.Start).layoutWeight(1)
              if (!p.isActive) {
                Button('切换').fontSize(12).height(28).backgroundColor($r('app.color.nb_primary'))
                  .onClick(() => {
                    this.profileOp('switchProfile', { id: p.id, name: '' });
                  })
                Button('删除').fontSize(12).height(28).backgroundColor($r('app.color.nb_err'))
                  .onClick(() => {
                    this.profileOp('removeProfile', { id: p.id, name: '' });
                  })
              }
            }.width('100%').padding({ top: 4, bottom: 4 })
          }, (p: ProfileView) => `${p.id}-${p.isActive}`)
          Row({ space: 8 }) {
            TextInput({ text: this.newProfile, placeholder: '新配置文件名称' }).layoutWeight(1)
              .onChange((v: string) => {
                this.newProfile = v;
              })
            Button('添加').fontSize(13).height(34).backgroundColor($r('app.color.nb_primary'))
              .onClick(() => {
                if (this.newProfile.trim().length > 0) {
                  this.profileOp('addProfile', { id: '', name: this.newProfile.trim() });
                  this.newProfile = '';
                }
              })
          }
        }
        .padding(14).borderRadius(18).attributeModifier(CARD)

        // ---------------------------------------------------------- 诊断
        this.section('诊断')
        Column() {
          Row() {
            Column() {
              Text('详细日志 (trace)').fontSize(15).fontColor($r('app.color.nb_text'))
              Text('下次连接时生效').fontSize(11).fontColor($r('app.color.nb_text_secondary'))
            }.alignItems(HorizontalAlign.Start).layoutWeight(1)
            Toggle({ type: ToggleType.Switch, isOn: this.traceLog })
              .selectedColor($r('app.color.nb_primary'))
              .onChange((on: boolean) => {
                this.traceLog = on;
                VpnController.setLogLevel(on ? 'trace' : 'info');
              })
          }.width('100%').padding({ top: 8, bottom: 8 })
          Divider()
          Row() {
            Text('查看日志').fontSize(15).fontColor($r('app.color.nb_text'))
            Blank()
            Text('›').fontSize(18).fontColor($r('app.color.nb_text_secondary'))
          }
          .width('100%').padding({ top: 10, bottom: 10 })
          .onClick(() => {
            this.showLogs = true;
            this.loadLogs();
          })
          Divider()
          Row() {
            Text('核心版本').fontSize(15).fontColor($r('app.color.nb_text'))
            Blank()
            Text(this.coreVersion).fontSize(13).fontColor($r('app.color.nb_text_secondary'))
          }.width('100%').padding({ top: 10, bottom: 10 })
        }
        .padding({ left: 14, right: 14, top: 4, bottom: 4 }).borderRadius(18).attributeModifier(CARD)

        Text('非官方鸿蒙移植版，基于 netbirdio/netbird 开源代码（BSD-3-Clause）。')
          .fontSize(11).fontColor($r('app.color.nb_text_secondary')).margin({ top: 16, bottom: 120 + this.safeBottom })
      }
      .padding({ left: 16, right: 16 })
    }
    .width('100%')
    .height('100%')
    .scrollBar(BarState.Off)
    .bindSheet($$this.showLogs, this.logsSheet(), {
      height: SheetSize.LARGE,
      title: { title: '日志' },
      dragBar: true
    })
    .onVisibleAreaChange([0.5], (visible: boolean) => {
      if (visible) {
        this.reload();
      }
    })
  }
}
