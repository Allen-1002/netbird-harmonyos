import { uiMaterial } from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';


/**
 * 沉浸光感（HarmonyOS 6，API 26 起的系统材质）。
 * 组件通过 attributeModifier 使用这里的修饰器：系统支持时套用材质，
 * 否则退回普通卡片底色。API 26 以下的设备上不会调用到新接口。
 */
export class Material {
  private static checked: boolean = false;
  private static ok: boolean = false;

  static supported(): boolean {
    if (!Material.checked) {
      Material.checked = true;
      try {
        Material.ok = deviceInfo.apiAvailable('26.0.0') && uiMaterial.isImmersiveMaterialSupported();
      } catch (e) {
        Material.ok = false;
      }
    }
    return Material.ok;
  }

  static make(style: number, interactive: boolean): uiMaterial.ImmersiveMaterial | undefined {
    if (!Material.supported()) {
      return undefined;
    }
    if (deviceInfo.apiAvailable('26.0.0')) {
      return new uiMaterial.ImmersiveMaterial({
        style: style as uiMaterial.ImmersiveStyle,
        interactive: interactive,
        applyShadow: true
      });
    }
    return undefined;
  }

  /** 底部面板（bindSheet 的 systemMaterial 选项；旧系统会忽略该字段） */
  static sheet(): uiMaterial.ImmersiveMaterial | undefined {
    return Material.make(2, false); // REGULAR
  }
}

/** 卡片：常规材质；interactive 时按压有光感反馈 */
export class CardMaterial implements AttributeModifier<CommonAttribute> {
  private interactive: boolean;

  constructor(interactive: boolean = false) {
    this.interactive = interactive;
  }

  applyNormalAttribute(instance: CommonAttribute): void {
    const m: uiMaterial.ImmersiveMaterial | undefined = Material.make(2, this.interactive); // REGULAR：THIN 在浅色背景上几乎看不出卡片
    if (deviceInfo.apiAvailable('26.0.0')) {
      if (m !== undefined) {
        instance.systemMaterial(m);
        return;
      }
    }
    instance.backgroundColor($r('app.color.nb_card'));
  }
}

/** 悬浮页签栏：常规厚度材质；旧系统保持默认页签栏 */
/** 是否使用悬浮底栏（API 26+） */
export function floatingBarSupported(): boolean {
  return deviceInfo.apiAvailable('26.0.0');
}

export class FloatingBar implements AttributeModifier<TabsAttribute> {
  /** 底部额外抬高（全屏布局下手势条的高度） */
  bottomInset: number = 0;

  constructor(bottomInset: number = 0) {
    this.bottomInset = bottomInset;
  }

  applyNormalAttribute(instance: TabsAttribute): void {
    if (deviceInfo.apiAvailable('26.0.0')) {
      instance.barOverlap(true);
      instance.barFloatingStyle({
        barBottomMargin: 20 + this.bottomInset,
        systemMaterial: Material.make(2, false)
      });
    }
  }
}

export const CARD: CardMaterial = new CardMaterial(false);
export const CARD_TAPPABLE: CardMaterial = new CardMaterial(true);
