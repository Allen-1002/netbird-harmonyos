import bridge from 'libnbbridge.so';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { CallResult } from './Models';

const DOMAIN: number = 0x4E42;
const TAG: string = 'NbCore';

export type CoreEventListener = (payload: string) => void;
export type CoreRequestHandler = (payload: string) => Promise<string>;

/**
 * Go 核心的 ArkTS 封装。
 *  - call()/callSync()：调用 Go 方法（参数和结果都是 JSON）
 *  - on()/off()：订阅 Go 发出的事件（id == 0）
 *  - handle()：处理 Go 发出的请求（id > 0），处理器返回的字符串作为回复
 */
export class NbCore {
  private static loaded: boolean = false;
  private static loadErr: string = '';
  private static listeners: Map<string, CoreEventListener[]> = new Map<string, CoreEventListener[]>();
  private static handlers: Map<string, CoreRequestHandler> = new Map<string, CoreRequestHandler>();

  /** 加载核心并注册回调。返回空串表示成功。 */
  static load(): string {
    if (NbCore.loaded) {
      return '';
    }
    try {
      const err: string = bridge.loadCore();
      if (err.length > 0) {
        NbCore.loadErr = err;
        hilog.error(DOMAIN, TAG, 'load core failed: %{public}s', err);
        return err;
      }
      const herr: string = bridge.setHandler((id: number, method: string, payload: string) => {
        NbCore.dispatch(id, method, payload);
      });
      if (herr.length > 0) {
        NbCore.loadErr = herr;
        return herr;
      }
      NbCore.loaded = true;
      return '';
    } catch (e) {
      NbCore.loadErr = `${e}`;
      hilog.error(DOMAIN, TAG, 'load core exception: %{public}s', NbCore.loadErr);
      return NbCore.loadErr;
    }
  }

  static get loadError(): string {
    return NbCore.loadErr;
  }

  static isLoaded(): boolean {
    return NbCore.loaded;
  }

  private static parse(raw: string, method: string): Object | undefined {
    let res: CallResult;
    try {
      res = JSON.parse(raw) as CallResult;
    } catch (e) {
      throw new Error(`${method}: bad response`);
    }
    if (!res.ok) {
      throw new Error(res.error ?? `${method} failed`);
    }
    return res.result;
  }

  /** 同步调用：只用于不做网络 IO 的快速方法 */
  static callSync<T>(method: string, args?: Object): T {
    if (!NbCore.loaded && NbCore.load().length > 0) {
      throw new Error(`core not loaded: ${NbCore.loadErr}`);
    }
    const raw: string = bridge.call(method, JSON.stringify(args ?? {}));
    return NbCore.parse(raw, method) as T;
  }

  /** 异步调用（在工作线程执行，可阻塞） */
  static async call<T>(method: string, args?: Object): Promise<T> {
    if (!NbCore.loaded && NbCore.load().length > 0) {
      throw new Error(`core not loaded: ${NbCore.loadErr}`);
    }
    const raw: string = await bridge.callAsync(method, JSON.stringify(args ?? {}));
    return NbCore.parse(raw, method) as T;
  }

  static on(event: string, listener: CoreEventListener): void {
    const list: CoreEventListener[] = NbCore.listeners.get(event) ?? [];
    list.push(listener);
    NbCore.listeners.set(event, list);
  }

  static off(event: string, listener: CoreEventListener): void {
    const list: CoreEventListener[] | undefined = NbCore.listeners.get(event);
    if (list === undefined) {
      return;
    }
    NbCore.listeners.set(event, list.filter((l: CoreEventListener) => l !== listener));
  }

  static handle(method: string, handler: CoreRequestHandler): void {
    NbCore.handlers.set(method, handler);
  }

  private static dispatch(id: number, method: string, payload: string): void {
    if (id === 0) {
      const list: CoreEventListener[] = NbCore.listeners.get(method) ?? [];
      for (const l of list) {
        try {
          l(payload);
        } catch (e) {
          hilog.error(DOMAIN, TAG, 'event %{public}s listener error: %{public}s', method, `${e}`);
        }
      }
      return;
    }
    const h: CoreRequestHandler | undefined = NbCore.handlers.get(method);
    if (h === undefined) {
      bridge.reply(id, `no handler for ${method}`, true);
      return;
    }
    h(payload).then((result: string) => {
      bridge.reply(id, result, false);
    }).catch((e: Error) => {
      hilog.error(DOMAIN, TAG, 'request %{public}s failed: %{public}s', method, e.message ?? `${e}`);
      bridge.reply(id, e.message ?? `${e}`, true);
    });
  }
}
