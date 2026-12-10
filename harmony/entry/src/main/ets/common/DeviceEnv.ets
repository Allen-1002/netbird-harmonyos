import { common } from '@kit.AbilityKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { connection } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { InitArgs } from './Models';

const DOMAIN: number = 0x4E42;
const TAG: string = 'DeviceEnv';

export const APP_UI_VERSION: string = '0.1.0';

/** 构造 Go 核心的 init 参数。两个进程都用 ApplicationContext 的目录，保证读写同一份配置。 */
export function buildInitArgs(ctx: common.Context, role: string, logLevel: string): InitArgs {
  const appCtx: common.ApplicationContext = ctx.getApplicationContext();
  let name: string = deviceInfo.marketName;
  if (name === undefined || name.length === 0) {
    name = deviceInfo.productModel;
  }
  const args: InitArgs = {
    role: role,
    filesDir: appCtx.filesDir,
    cacheDir: appCtx.cacheDir,
    deviceName: name,
    uiVersion: `netbird-harmonyos/${APP_UI_VERSION}`,
    osName: 'HarmonyOS',
    osVersion: deviceInfo.displayVersion,
    model: deviceInfo.productModel,
    manufacturer: deviceInfo.manufacture,
    serial: '',
    logLevel: logLevel
  };
  return args;
}

/** 底层（非 VPN）网络当前的 DNS 服务器，作为 netbird DNS 的上游 */
export function physicalDnsServers(): string[] {
  const out: string[] = [];
  try {
    const nets: connection.NetHandle[] = connection.getAllNetsSync();
    for (const h of nets) {
      let caps: connection.NetCapabilities;
      try {
        caps = connection.getNetCapabilitiesSync(h);
      } catch (e) {
        continue;
      }
      if (caps.bearerTypes.indexOf(connection.NetBearType.BEARER_VPN) >= 0) {
        continue;
      }
      const props: connection.ConnectionProperties = connection.getConnectionPropertiesSync(h);
      for (const d of props.dnses) {
        if (d.address && out.indexOf(d.address) < 0) {
          out.push(d.address);
        }
      }
    }
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'read dns servers failed: %{public}s', `${e}`);
  }
  if (out.length === 0) {
    // 读不到时的兜底（国内常用公共 DNS）
    out.push('223.5.5.5');
    out.push('119.29.29.29');
  }
  return out;
}
