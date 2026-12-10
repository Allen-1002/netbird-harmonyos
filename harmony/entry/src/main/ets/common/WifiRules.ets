import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { wifiManager } from '@kit.ConnectivityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { VLog } from './VLog';

const DOMAIN: number = 0x4E42;
const TAG: string = 'WifiRules';
const STORE: string = 'wifi_rules';

/** 信任 Wi‑Fi 规则：连上信任的 Wi‑Fi 时暂停 VPN，离开后自动恢复。 */
export interface WifiRuleConfig {
  enabled: boolean;
  ssids: string[];
}

export class WifiRules {
  private static store: preferences.Preferences | undefined = undefined;
  private static cfg: WifiRuleConfig = { enabled: false, ssids: [] };
  private static listening: boolean = false;
  static lastRaw: string = '';
  private static onChange: (() => void) | undefined = undefined;

  static init(ctx: common.Context): void {
    try {
      WifiRules.store = preferences.getPreferencesSync(ctx, { name: STORE });
      const enabled: preferences.ValueType = WifiRules.store.getSync('enabled', false);
      const ssids: preferences.ValueType = WifiRules.store.getSync('ssids', '[]');
      WifiRules.cfg = {
        enabled: enabled === true,
        ssids: JSON.parse(ssids as string) as string[]
      };
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'load wifi rules: %{public}s', `${e}`);
    }
    AppStorage.setOrCreate('wifiRules', WifiRules.cfg);
  }

  static config(): WifiRuleConfig {
    return WifiRules.cfg;
  }

  static save(cfg: WifiRuleConfig): void {
    const clean: string[] = [];
    for (const s of cfg.ssids) {
      const t: string = s.trim();
      if (t.length > 0 && !clean.includes(t)) {
        clean.push(t);
      }
    }
    WifiRules.cfg = { enabled: cfg.enabled, ssids: clean };
    AppStorage.setOrCreate('wifiRules', WifiRules.cfg);
    const store: preferences.Preferences | undefined = WifiRules.store;
    if (store !== undefined) {
      store.putSync('enabled', WifiRules.cfg.enabled);
      store.putSync('ssids', JSON.stringify(clean));
      store.flush().catch(() => {});
    }
    WifiRules.onChange?.();
  }

  /** 当前连接的 Wi‑Fi 名称；未连接 Wi‑Fi 或读不到时返回空串。 */
  static currentSsid(): string {
    try {
      const connected: boolean = wifiManager.isConnected();
      if (!connected) {
        WifiRules.lastRaw = 'not-connected';
        return '';
      }
      const info: wifiManager.WifiLinkedInfo = wifiManager.getLinkedInfoSync();
      WifiRules.lastRaw = `ssid=${JSON.stringify(info.ssid)} state=${info.connState}`;
      return WifiRules.normalize(info.ssid);
    } catch (e) {
      WifiRules.lastRaw = `error ${e}`;
      VLog.warn(DOMAIN, TAG, 'read ssid: %{public}s', `${e}`);
      return '';
    }
  }

  /** 当前网络是否命中信任列表（规则关闭时恒为 false）。 */
  static onTrustedWifi(): string {
    if (!WifiRules.cfg.enabled || WifiRules.cfg.ssids.length === 0) {
      return '';
    }
    const ssid: string = WifiRules.currentSsid();
    return ssid.length > 0 && WifiRules.cfg.ssids.includes(ssid) ? ssid : '';
  }

  /** 监听 Wi‑Fi 连接变化与规则修改，回调里重新评估。 */
  static listen(cb: () => void): void {
    WifiRules.onChange = cb;
    if (WifiRules.listening) {
      return;
    }
    try {
      wifiManager.on('wifiConnectionChange', (state: number) => {
        VLog.info(DOMAIN, TAG, 'wifi connection change: %{public}d', state);
        // 连接后 SSID 可能稍晚才可读
        setTimeout(() => WifiRules.onChange?.(), 1500);
      });
      WifiRules.listening = true;
    } catch (e) {
      VLog.warn(DOMAIN, TAG, 'listen wifi: %{public}s', `${e}`);
    }
  }

  private static normalize(ssid: string): string {
    let s: string = ssid ?? '';
    if (s.length >= 2 && s.startsWith('"') && s.endsWith('"')) {
      s = s.substring(1, s.length - 1);
    }
    return s === '<unknown ssid>' ? '' : s;
  }
}
