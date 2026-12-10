import { NbCore } from '../common/NbCore';
import { DomainView, NetworkView } from '../common/Models';
import { errMsg, showToast } from '../common/Ui';
import { CARD } from '../common/Material';
import { ExitNodeCard } from './ExitNodeCard';

interface RouteIdArgs {
  id: string;
}

/** 网络资源与出口节点（对应安卓客户端的 Networks 页面） */
@Component
export struct NetworksTab {
  @StorageProp('safeBottom') safeBottom: number = 0;
  @Prop @Watch('onActiveChange') active: boolean = false;
  @State networks: NetworkView[] = [];
  @State busyId: string = '';
  private timer: number = -1;

  aboutToDisappear(): void {
    this.stop();
  }

  onActiveChange(): void {
    if (this.active) {
      this.refresh();
      if (this.timer < 0) {
        this.timer = setInterval(() => {
          this.refresh();
        }, 4000);
      }
    } else {
      this.stop();
    }
  }

  private stop(): void {
    if (this.timer >= 0) {
      clearInterval(this.timer);
      this.timer = -1;
    }
  }

  private async refresh(): Promise<void> {
    try {
      // 出口节点由上方的专用卡片管理（与 iOS 一致），列表只显示普通网络路由
      const list: NetworkView[] = (await NbCore.call<NetworkView[]>('networks'))
        .filter((n: NetworkView) => !n.exitNode);
      list.sort((a: NetworkView, b: NetworkView) => a.name.localeCompare(b.name));
      this.networks = list;
    } catch (e) {
      this.networks = [];
    }
  }

  private async toggle(n: NetworkView, on: boolean): Promise<void> {
    this.busyId = n.name;
    try {
      const args: RouteIdArgs = { id: n.name };
      await NbCore.call<Object>(on ? 'selectRoute' : 'deselectRoute', args);
      await this.refresh();
    } catch (e) {
      showToast(this.getUIContext(), errMsg(e));
    } finally {
      this.busyId = '';
    }
  }

  private domainsText(ds: DomainView[]): string {
    return ds.map((d: DomainView) => d.resolvedIps.length > 0 ? `${d.address} (${d.resolvedIps.join(', ')})` : d.address)
      .join('\n');
  }

  build() {
    Column({ space: 10 }) {
      Text('网络').fontSize(30).fontWeight(FontWeight.Bold).fontColor($r('app.color.nb_text'))
        .alignSelf(ItemAlign.Start).padding({ left: 20, top: 20 })
      ExitNodeCard({ active: this.active }).padding({ left: 16, right: 16 })
      Text('网络路由').fontSize(13).fontColor($r('app.color.nb_text_secondary'))
        .alignSelf(ItemAlign.Start).padding({ left: 24, top: 8 })

      if (this.networks.length === 0) {
        Text('暂无网络路由（未连接，或管理端未配置）').fontSize(14)
          .fontColor($r('app.color.nb_text_secondary')).margin({ top: 32 })
      }

      List({ space: 8 }) {
        ForEach(this.networks, (n: NetworkView) => {
          ListItem() {
            Row({ space: 10 }) {
              Column({ space: 2 }) {
                Text(n.name).fontSize(16).fontWeight(FontWeight.Medium).fontColor($r('app.color.nb_text'))
                Text(n.network).fontSize(13).fontFamily('monospace').fontColor($r('app.color.nb_text_secondary'))
                if (n.domains.length > 0) {
                  Text(this.domainsText(n.domains)).fontSize(11).fontColor($r('app.color.nb_text_secondary'))
                }
                Text(`经由 ${n.peer.length > 0 ? n.peer : '-'} · ${n.status}`).fontSize(11)
                  .fontColor($r('app.color.nb_text_secondary'))
              }.alignItems(HorizontalAlign.Start).layoutWeight(1)

              if (this.busyId === n.name) {
                LoadingProgress().width(24).height(24)
              } else {
                Toggle({ type: ToggleType.Switch, isOn: n.selected })
                  .selectedColor($r('app.color.nb_primary'))
                  .onChange((on: boolean) => {
                    if (on !== n.selected) {
                      this.toggle(n, on);
                    }
                  })
              }
            }
            .padding({ left: 18, right: 14, top: 14, bottom: 14 })
            .borderRadius(18)
            .attributeModifier(CARD)
          }
        }, (n: NetworkView) => `${n.name}-${n.selected}-${n.status}`)
      }
      .layoutWeight(1)
      .padding({ left: 16, right: 16 })
      .contentEndOffset(112 + this.safeBottom)
    }
    .width('100%')
    .height('100%')
  }
}
