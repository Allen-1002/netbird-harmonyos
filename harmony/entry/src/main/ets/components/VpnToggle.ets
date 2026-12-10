/**
 * 胶囊开关（参考 iOS 版 VPNToggleView）：开为品牌橙，关为灰；
 * 过渡状态（连接中/断开中）轨道呼吸闪烁。
 */
@Component
export struct VpnToggle {
  @Prop isOn: boolean = false;
  @Prop @Watch('onTransitionChange') transitioning: boolean = false;
  @Prop locked: boolean = false;
  @State private pulse: number = 1;
  onTap: () => void = () => {
  };

  private readonly trackW: number = 120;
  private readonly trackH: number = 64;

  aboutToAppear(): void {
    this.onTransitionChange();
  }

  onTransitionChange(): void {
    if (this.transitioning) {
      this.getUIContext().animateTo({ duration: 700, iterations: -1, playMode: PlayMode.Alternate,
        curve: Curve.EaseInOut }, () => {
        this.pulse = 0.45;
      });
    } else {
      this.getUIContext().animateTo({ duration: 200 }, () => {
        this.pulse = 1;
      });
    }
  }

  private thumbOffset(): number {
    const d: number = this.trackH - 8;
    const travel: number = (this.trackW - d) / 2 - 4;
    return this.isOn ? travel : -travel;
  }

  build() {
    Stack() {
      Column()
        .width(this.trackW)
        .height(this.trackH)
        .borderRadius(this.trackH / 2)
        .backgroundColor(this.isOn ? $r('app.color.nb_primary') : $r('app.color.nb_track_off'))
        .opacity(this.pulse)
        .animation({ duration: 300, curve: Curve.EaseInOut })
      Column()
        .width(this.trackH - 8)
        .height(this.trackH - 8)
        .borderRadius((this.trackH - 8) / 2)
        .backgroundColor(Color.White)
        .shadow({ radius: 8, color: '#33000000', offsetY: 2 })
        .translate({ x: this.thumbOffset() })
        .animation({ duration: 300, curve: Curve.Smooth })
    }
    .width(this.trackW)
    .height(this.trackH)
    .opacity(this.locked ? 0.6 : 1)
    .accessibilityText(this.isOn ? '断开 VPN' : '连接 VPN')
    .onClick(() => {
      if (!this.locked) {
        this.onTap();
      }
    })
  }
}
