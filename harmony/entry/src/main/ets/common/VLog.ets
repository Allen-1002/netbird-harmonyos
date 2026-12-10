import { hilog } from '@kit.PerformanceAnalysisKit';
import { NbCore } from './NbCore';

interface HostLogArgs {
  level: string;
  msg: string;
}

/**
 * hilog 与 Go 日志文件双写。VPN 扩展的 hilog 在设备上常被限流或看不到，
 * 写进 netbird-vpn.log 后能和引擎日志按顺序对照。
 */
export class VLog {
  static info(domain: number, tag: string, fmt: string, ...args: (string | number | boolean)[]): void {
    hilog.info(domain, tag, '%{public}s', VLog.send('info', fmt, args));
  }

  static warn(domain: number, tag: string, fmt: string, ...args: (string | number | boolean)[]): void {
    hilog.warn(domain, tag, '%{public}s', VLog.send('warn', fmt, args));
  }

  static error(domain: number, tag: string, fmt: string, ...args: (string | number | boolean)[]): void {
    hilog.error(domain, tag, '%{public}s', VLog.send('error', fmt, args));
  }

  private static send(level: string, fmt: string, args: (string | number | boolean)[]): string {
    let i: number = 0;
    const msg: string = fmt.replace(/%\{(public|private)\}[sdf]/g, (): string => {
      const v: string | number | boolean | undefined = i < args.length ? args[i] : undefined;
      i++;
      return v === undefined ? '' : `${v}`;
    });
    try {
      const a: HostLogArgs = { level: level, msg: msg };
      NbCore.callSync<Object>('hostLog', a);
    } catch (e) {
      // 核心未加载时只写 hilog
    }
    return msg;
  }
}
