import { NbCore } from '../common/NbCore';
import { NetworkView } from '../common/Models';
import { CARD_TAPPABLE, Material } from '../common/Material';
import { errMsg, showToast } from '../common/Ui';

interface ExitNodeArgs {
  id: string;
}

/**
 * 出口节点选择卡片（参考 iOS 版 ExitNodeSelectorCard）。
 * 同一时间只能有一个出口节点：切换由 Go 侧 setExitNode 原子完成（先取消其它再选中）。
 */
@Component
export struct ExitNodeCard {
  @Prop @Watch('onActiveChange') active: boolean = false;
  @State nodes: NetworkView[] = [];
  @State selectedId: string = '';
  @State busy: boolean = false;
  @State showPicker: boolean = false;
  private timer: number = -1;

  aboutToAppear(): void {
    this.onActiveChange();
  }

  aboutToDisappear(): void {
    this.stop();
  }

  onActiveChange(): void {
    if (this.active) {
      this.refresh();
      if (this.timer < 0) {
        this.timer = setInterval(() => {
          this.refresh();
        }, 5000);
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
    if (this.busy) {
      return;
    }
    try {
      const list: NetworkView[] = await NbCore.call<NetworkView[]>('networks');
      const exits: NetworkView[] = list.filter((n: NetworkView) => n.exitNode);
      exits.sort((a: NetworkView, b: NetworkView) => a.name.localeCompare(b.name));
      this.nodes = exits;
      const sel: NetworkView | undefined = exits.find((n: NetworkView) => n.selected);
      this.selectedId = sel !== undefined ? sel.name : '';
    } catch (e) {
      this.nodes = [];
      this.selectedId = '';
    }
  }

  private async choose(id: string): Promise<void> {
    this.showPicker = false;
    if (id === this.selectedId || this.busy) {
      return;
    }
    const prev: string = this.selectedId;
    this.selectedId = id;
    this.busy = true;
    try {
      const args: ExitNodeArgs = { id: id };
      await NbCore.call<Object>('setExitNode', args);
      showToast(this.getUIContext(), id.length > 0 ? `已切换出口节点：${id}` : '已关闭出口节点');
    } catch (e) {
      this.selectedId = prev;
      showToast(this.getUIContext(), `切换失败：${errMsg(e)}`);
    } finally {
      this.busy = false;
      this.refresh();
    }
  }

  private subtitle(): string {
    if (this.nodes.length === 0) {
      return this.active ? '没有可用的出口节点' : '连接后可选择';
    }
    return this.selectedId.length > 0 ? this.selectedId : '未使用（直连）';
  }

  @Builder
  pickerRow(title: string, detail: string, id: string) {
    Row({ space: 12 }) {
      Column({ space: 2 }) {
        Text(title).fontSize(16).fontColor($r('app.color.nb_text')).maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        if (detail.length > 0) {
          Text(detail).fontSize(12).fontColor($r('app.color.nb_text_secondary')).maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      if (this.selectedId === id) {
        SymbolGlyph($r('sys.symbol.checkmark')).fontSize(18).fontColor([$r('app.color.nb_primary')])
      }
    }
    .width('100%')
    .height(56)
    .padding({ left: 20, right: 20 })
    .onClick(() => {
      this.choose(id);
    })
  }

  @Builder
  picker() {
    Column() {
      Text('所有流量将经由所选节点访问互联网').fontSize(13).fontColor($r('app.color.nb_text_secondary'))
        .padding({ left: 20, right: 20, bottom: 8 }).alignSelf(ItemAlign.Start)
      List() {
        ListItem() {
          this.pickerRow('不使用', '只有内网流量走 NetBird', '')
        }
        ForEach(this.nodes, (n: NetworkView) => {
          ListItem() {
            this.pickerRow(n.name, `经由 ${n.peer.length > 0 ? n.peer : '-'}`, n.name)
          }
        }, (n: NetworkView) => `${n.name}-${n.selected}`)
      }
      .divider({ strokeWidth: 0.5, color: $r('app.color.nb_divider'), startMargin: 20, endMargin: 20 })
      .edgeEffect(EdgeEffect.None)
    }
    .padding({ bottom: 24 })
  }

  build() {
    Row({ space: 14 }) {
      SymbolGlyph($r('sys.symbol.route'))
        .fontSize(24)
        .fontColor([this.nodes.length > 0 ? $r('app.color.nb_primary') : $r('app.color.nb_text_secondary')])
      Column({ space: 2 }) {
        Text('出口节点').fontSize(16).fontWeight(FontWeight.Medium)
          .fontColor(this.nodes.length > 0 ? $r('app.color.nb_text') : $r('app.color.nb_text_secondary'))
        Text(this.subtitle()).fontSize(14).fontColor($r('app.color.nb_text_secondary')).maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      if (this.busy) {
        LoadingProgress().width(22).height(22)
      } else {
        SymbolGlyph($r('sys.symbol.chevron_down')).fontSize(16).fontColor([$r('app.color.nb_text_secondary')])
      }
    }
    .width('100%')
    .padding({ left: 18, right: 18, top: 14, bottom: 14 })
    .borderRadius(18)
    .attributeModifier(CARD_TAPPABLE)
    .onClick(() => {
      if (this.nodes.length > 0 && !this.busy) {
        this.showPicker = true;
      }
    })
    .bindSheet($$this.showPicker, this.picker(), {
      height: SheetSize.FIT_CONTENT,
      title: { title: '出口节点' },
      dragBar: true,
      systemMaterial: Material.sheet()
    })
  }
}
