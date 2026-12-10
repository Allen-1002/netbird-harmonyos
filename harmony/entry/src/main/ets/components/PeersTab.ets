import { NbCore } from '../common/NbCore';
import { CARD } from '../common/Material';
import { PeerView } from '../common/Models';
import { copyText, formatBytes } from '../common/Ui';

@Component
export struct PeersTab {
  @StorageProp('safeBottom') safeBottom: number = 0;
  @Prop @Watch('onActiveChange') active: boolean = false;
  @State peers: PeerView[] = [];
  @State filter: string = '';
  @State expanded: string = '';
  @State onlyOnline: boolean = false;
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
        }, 3000);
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
      const list: PeerView[] = await NbCore.call<PeerView[]>('peers');
      list.sort((a: PeerView, b: PeerView) => {
        const sa: number = a.status === 'connected' ? 0 : 1;
        const sb: number = b.status === 'connected' ? 0 : 1;
        if (sa !== sb) {
          return sa - sb;
        }
        return a.fqdn.localeCompare(b.fqdn);
      });
      this.peers = list;
    } catch (e) {
      this.peers = [];
    }
  }

  private visible(): PeerView[] {
    const f: string = this.filter.trim().toLowerCase();
    return this.peers.filter((p: PeerView) => {
      if (this.onlyOnline && p.status !== 'connected') {
        return false;
      }
      return f.length === 0 || p.fqdn.toLowerCase().indexOf(f) >= 0 || p.ip.indexOf(f) >= 0;
    });
  }

  private shortName(p: PeerView): string {
    const i: number = p.fqdn.indexOf('.');
    return i > 0 ? p.fqdn.substring(0, i) : (p.fqdn.length > 0 ? p.fqdn : p.ip);
  }

  private dotColor(p: PeerView): ResourceColor {
    if (p.status === 'connected') {
      return $r('app.color.nb_ok');
    }
    return p.status === 'connecting' ? $r('app.color.nb_warn') : $r('app.color.nb_text_secondary');
  }

  @Builder
  detail(label: string, value: string) {
    Row() {
      Text(label).fontSize(12).fontColor($r('app.color.nb_text_secondary')).width(96)
      Text(value.length > 0 ? value : '-').fontSize(12).fontColor($r('app.color.nb_text')).layoutWeight(1)
        .copyOption(CopyOptions.LocalDevice)
    }.width('100%').padding({ top: 2, bottom: 2 })
  }

  build() {
    Column({ space: 10 }) {
      Row({ space: 8 }) {
        Search({ value: this.filter, placeholder: '搜索名称或 IP' })
          .layoutWeight(1)
          .onChange((v: string) => {
            this.filter = v;
          })
        Toggle({ type: ToggleType.Button, isOn: this.onlyOnline }) {
          Text('仅在线').fontSize(13)
        }
        .onChange((on: boolean) => {
          this.onlyOnline = on;
        })
      }
      .padding({ left: 12, right: 12, top: 16 })

      Text(`共 ${this.peers.length} 个节点，在线 ${this.peers.filter((p: PeerView) => p.status === 'connected').length} 个`)
        .fontSize(12).fontColor($r('app.color.nb_text_secondary')).alignSelf(ItemAlign.Start)
        .padding({ left: 16 })

      if (this.peers.length === 0) {
        Text('暂无节点（未连接或尚未同步）').fontSize(14).fontColor($r('app.color.nb_text_secondary'))
          .margin({ top: 40 })
      }

      List({ space: 8 }) {
        ForEach(this.visible(), (p: PeerView) => {
          ListItem() {
            Column({ space: 4 }) {
              Row({ space: 8 }) {
                Column().width(10).height(10).borderRadius(10 / 2).backgroundColor(this.dotColor(p))
                Column() {
                  Text(this.shortName(p)).fontSize(15).fontWeight(FontWeight.Medium).fontColor($r('app.color.nb_text'))
                  Text(p.ip).fontSize(12).fontColor($r('app.color.nb_text_secondary'))
                }.alignItems(HorizontalAlign.Start).layoutWeight(1)
                Column() {
                  Text(p.status === 'connected' ? (p.relayed ? '中继' : 'P2P') : '离线')
                    .fontSize(12).fontColor($r('app.color.nb_text_secondary'))
                  if (p.status === 'connected' && p.latencyMs > 0) {
                    Text(`${p.latencyMs} ms`).fontSize(12).fontColor($r('app.color.nb_text_secondary'))
                  }
                }.alignItems(HorizontalAlign.End)
              }.width('100%')

              if (this.expanded === p.pubKey) {
                Column() {
                  this.detail('域名', p.fqdn)
                  this.detail('IPv4', p.ip)
                  this.detail('IPv6', p.ipv6)
                  this.detail('公钥', p.pubKey)
                  this.detail('连接方式', p.relayed ? '中继 (relay)' : '直连 (P2P)')
                  this.detail('本端候选', `${p.localCandidateType} ${p.localCandidateEndpoint}`)
                  this.detail('对端候选', `${p.remoteCandidateType} ${p.remoteCandidateEndpoint}`)
                  this.detail('延迟', p.latency)
                  this.detail('收/发', `${formatBytes(p.bytesRx)} / ${formatBytes(p.bytesTx)}`)
                  this.detail('最近握手', p.lastHandshake)
                  this.detail('状态更新', p.connStatusUpdate)
                  this.detail('Rosenpass', p.rosenpassEnabled ? '启用' : '未启用')
                  this.detail('路由', p.routes.join(', '))
                  Button('复制 IP').fontSize(12).height(28).margin({ top: 6 })
                    .backgroundColor($r('app.color.nb_primary'))
                    .onClick(() => {
                      copyText(p.ip);
                    })
                }.padding({ top: 6 })
              }
            }
            .padding(12)
            .borderRadius(18)
            .attributeModifier(CARD)
            .onClick(() => {
              this.expanded = this.expanded === p.pubKey ? '' : p.pubKey;
            })
          }
        }, (p: PeerView) => `${p.pubKey}-${p.status}-${p.latencyMs}-${p.relayed}`)
      }
      .layoutWeight(1)
      .padding({ left: 16, right: 16 })
      .contentEndOffset(112 + this.safeBottom)
    }
    .width('100%')
    .height('100%')
  }
}
