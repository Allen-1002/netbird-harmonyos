import { common, Want, wantAgent, WantAgent } from '@kit.AbilityKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { vpnExtension } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { NbCore } from './NbCore';
import { StatusView } from './Models';
import { VLog } from './VLog';
import { WifiRules } from './WifiRules';

const DOMAIN: number = 0x4E42;
const TAG: string = 'VpnController';
const VPN_ABILITY: string = 'NetbirdVpnAbility';
const WATCHDOG_INTERVAL_MS: number = 5000;
const WATCHDOG_GRACE_MS: number = 20000;
const WATCHDOG_FAILS: number = 3;

/**
 * UI 进程侧的 VPN 控制：
 *  - 启停 VpnExtensionAbility（首次启动系统会弹 VPN 授权框）
 *  - 申请/释放数据传输长时任务，保证切到后台后隧道不被回收
 *  - 看门狗：用户希望保持连接时，若扩展进程被系统回收，自动重新拉起
 */
export class VpnController {
  private static ctx: common.UIAbilityContext | undefined = undefined;
  private static wantConnected: boolean = false;
  private static bgTaskStarted: boolean = false;
  private static watchdogId: number = -1;
  private static graceUntil: number = 0;
  private static fails: number = 0;
  private static logLevel: string = 'info';
  private static bindingId: number = -1;
  // 信任 Wi‑Fi 暂停：保持“想要连接”和长时任务，只停掉隧道
  private static paused: boolean = false;
  // 用户在某个信任 Wi‑Fi 上手动“仍然连接”，在离开该 Wi‑Fi 前不再自动暂停
  private static overrideSsid: string = '';

  static init(ctx: common.UIAbilityContext): void {
    VpnController.ctx = ctx;
    WifiRules.init(ctx);
    WifiRules.listen(() => {
      VpnController.evaluateWifi();
    });
  }

  static isPaused(): boolean {
    return VpnController.paused;
  }

  /** 按信任 Wi‑Fi 规则暂停或恢复隧道。 */
  static async evaluateWifi(): Promise<void> {
    if (!VpnController.wantConnected) {
      return;
    }
    const trusted: string = WifiRules.onTrustedWifi();
    VpnController.logWifi(trusted);
    if (VpnController.overrideSsid.length > 0 && trusted !== VpnController.overrideSsid) {
      VpnController.overrideSsid = '';
    }
    if (trusted.length > 0 && trusted !== VpnController.overrideSsid && !VpnController.paused) {
      await VpnController.pause(trusted);
    } else if ((trusted.length === 0 || trusted === VpnController.overrideSsid) && VpnController.paused) {
      await VpnController.resume();
    }
  }

  private static lastWifiLog: string = '';

  private static logWifi(trusted: string): void {
    const cfg = WifiRules.config();
    const line: string = `wifi rules enabled=${cfg.enabled} list=${cfg.ssids.length} current="${WifiRules.currentSsid()}" ` +
      `trusted="${trusted}" paused=${VpnController.paused} override="${VpnController.overrideSsid}" raw=${WifiRules.lastRaw}`;
    if (line !== VpnController.lastWifiLog) {
      VpnController.lastWifiLog = line;
      VLog.info(DOMAIN, TAG, '%{public}s', line);
    }
  }

  /** 在信任 Wi‑Fi 上仍然连接（直到离开这个 Wi‑Fi）。 */
  static async connectAnyway(): Promise<void> {
    VpnController.overrideSsid = WifiRules.onTrustedWifi();
    await VpnController.evaluateWifi();
  }

  private static async pause(ssid: string): Promise<void> {
    hilog.info(DOMAIN, TAG, 'trusted wifi, pausing tunnel');
    VpnController.paused = true;
    AppStorage.setOrCreate('pausedSsid', ssid);
    VpnController.unbind();
    try {
      await NbCore.call<Object>('stop');
    } catch (e) {
      // 引擎可能尚未启动
    }
    try {
      await vpnExtension.stopVpnExtensionAbility(VpnController.want());
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'stop vpn extension: %{public}s', `${e}`);
    }
  }

  private static async resume(): Promise<void> {
    hilog.info(DOMAIN, TAG, 'left trusted wifi, resuming tunnel');
    VpnController.paused = false;
    AppStorage.setOrCreate('pausedSsid', '');
    VpnController.graceUntil = Date.now() + WATCHDOG_GRACE_MS;
    VpnController.fails = 0;
    try {
      await vpnExtension.startVpnExtensionAbility(VpnController.want());
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'resume vpn extension failed: %{public}s', `${e}`);
    }
  }

  static setLogLevel(level: string): void {
    VpnController.logLevel = level;
  }

  static isWanted(): boolean {
    return VpnController.wantConnected;
  }

  private static want(): Want {
    const ctx: common.UIAbilityContext | undefined = VpnController.ctx;
    const w: Want = {
      bundleName: ctx !== undefined ? ctx.abilityInfo.bundleName : '',
      abilityName: VPN_ABILITY,
      parameters: { 'logLevel': VpnController.logLevel }
    };
    return w;
  }

  static async connect(): Promise<void> {
    VpnController.wantConnected = true;
    VpnController.graceUntil = Date.now() + WATCHDOG_GRACE_MS;
    VpnController.fails = 0;
    VpnController.paused = false;
    VpnController.overrideSsid = '';
    AppStorage.setOrCreate('pausedSsid', '');
    const trusted: string = WifiRules.onTrustedWifi();
    if (trusted.length === 0) {
      await vpnExtension.startVpnExtensionAbility(VpnController.want());
    }
    await VpnController.startBackgroundTask();
    VpnController.startWatchdog();
    if (trusted.length > 0) {
      await VpnController.pause(trusted);
    }
  }

  static async disconnect(): Promise<void> {
    VpnController.wantConnected = false;
    VpnController.paused = false;
    VpnController.overrideSsid = '';
    AppStorage.setOrCreate('pausedSsid', '');
    VpnController.stopWatchdog();
    VpnController.unbind();
    try {
      await NbCore.call<Object>('stop');
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'stop via ipc: %{public}s', `${e}`);
    }
    try {
      await vpnExtension.stopVpnExtensionAbility(VpnController.want());
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'stop vpn extension: %{public}s', `${e}`);
    }
    await VpnController.stopBackgroundTask();
  }

  // ------------------------------------------------------------ 绑定扩展

  /**
   * 绑定 VPN 扩展。未被绑定的扩展进程回收优先级固定为 500（比普通后台应用还低），
   * 绑定后跟随 UI 进程，配合长时任务可在后台长期存活。只在引擎运行后绑定，
   * 避免绑定本身把扩展拉起来。
   */
  private static bind(): void {
    const ctx: common.UIAbilityContext | undefined = VpnController.ctx;
    if (ctx === undefined || VpnController.bindingId >= 0) {
      return;
    }
    const want: Want = {
      bundleName: ctx.abilityInfo.bundleName,
      abilityName: VPN_ABILITY,
      parameters: { 'nbHostBinding': true }
    };
    try {
      VpnController.bindingId = ctx.connectServiceExtensionAbility(want, {
        onConnect: () => {
          hilog.info(DOMAIN, TAG, 'vpn extension bound');
        },
        onDisconnect: () => {
          // 扩展进程退出（被回收或停止）
          hilog.warn(DOMAIN, TAG, 'vpn extension binding lost');
          VpnController.bindingId = -1;
        },
        onFailed: (code: number) => {
          hilog.warn(DOMAIN, TAG, 'bind vpn extension failed: %{public}d', code);
          VpnController.bindingId = -1;
        }
      });
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'bind vpn extension: %{public}s', `${e}`);
      VpnController.bindingId = -1;
    }
  }

  private static unbind(): void {
    const ctx: common.UIAbilityContext | undefined = VpnController.ctx;
    const id: number = VpnController.bindingId;
    VpnController.bindingId = -1;
    if (ctx === undefined || id < 0) {
      return;
    }
    ctx.disconnectServiceExtensionAbility(id).catch((e: BusinessError) => {
      hilog.warn(DOMAIN, TAG, 'unbind vpn extension: %{public}d', e.code);
    });
  }

  // ------------------------------------------------------------ 长时任务

  private static async startBackgroundTask(): Promise<void> {
    const ctx: common.UIAbilityContext | undefined = VpnController.ctx;
    if (ctx === undefined || VpnController.bgTaskStarted) {
      return;
    }
    try {
      const info: wantAgent.WantAgentInfo = {
        wants: [{ bundleName: ctx.abilityInfo.bundleName, abilityName: 'EntryAbility' }],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: 0,
        wantAgentFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
      };
      const agent: WantAgent = await wantAgent.getWantAgent(info);
      await backgroundTaskManager.startBackgroundRunning(ctx, backgroundTaskManager.BackgroundMode.DATA_TRANSFER, agent);
      VpnController.bgTaskStarted = true;
      hilog.info(DOMAIN, TAG, 'background task started');
    } catch (e) {
      const err: BusinessError = e as BusinessError;
      hilog.warn(DOMAIN, TAG, 'start background task failed: %{public}d %{public}s', err.code, err.message);
    }
  }

  private static async stopBackgroundTask(): Promise<void> {
    const ctx: common.UIAbilityContext | undefined = VpnController.ctx;
    if (ctx === undefined || !VpnController.bgTaskStarted) {
      return;
    }
    try {
      await backgroundTaskManager.stopBackgroundRunning(ctx);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'stop background task: %{public}s', `${e}`);
    }
    VpnController.bgTaskStarted = false;
  }

  // ------------------------------------------------------------ 看门狗

  private static startWatchdog(): void {
    if (VpnController.watchdogId >= 0) {
      return;
    }
    VpnController.watchdogId = setInterval(() => {
      VpnController.check();
    }, WATCHDOG_INTERVAL_MS);
  }

  private static stopWatchdog(): void {
    if (VpnController.watchdogId >= 0) {
      clearInterval(VpnController.watchdogId);
      VpnController.watchdogId = -1;
    }
  }

  private static async check(): Promise<void> {
    if (!VpnController.wantConnected) {
      return;
    }
    // 兜底：Wi‑Fi 事件可能漏掉（如后台冻结），每次看门狗都重新评估一次
    await VpnController.evaluateWifi();
    if (VpnController.paused) {
      return;
    }
    if (Date.now() < VpnController.graceUntil) {
      // 宽限期内只做绑定，不判定失败
      try {
        const early: StatusView = await NbCore.call<StatusView>('status');
        if (early.running) {
          VpnController.bind();
        }
      } catch (e) {
        // 引擎尚未就绪
      }
      return;
    }
    let st: StatusView | undefined = undefined;
    try {
      st = await NbCore.call<StatusView>('status');
    } catch (e) {
      st = undefined;
    }
    if (st !== undefined && st.running) {
      VpnController.fails = 0;
      VpnController.bind();
      return;
    }
    if (st !== undefined && (st.status === 'NeedsLogin' || st.status === 'LoginFailed' ||
      st.status === 'SessionExpired')) {
      // 需要用户重新登录，重启扩展没有意义
      return;
    }
    VpnController.fails++;
    if (VpnController.fails < WATCHDOG_FAILS) {
      return;
    }
    VpnController.fails = 0;
    VpnController.graceUntil = Date.now() + WATCHDOG_GRACE_MS;
    const processAlive: boolean = st !== undefined && st.vpnProcess === true;
    hilog.warn(DOMAIN, TAG, 'tunnel down (extension alive=%{public}s), restarting', processAlive ? 'yes' : 'no');
    try {
      if (processAlive) {
        // 扩展进程还在但引擎已退出：onCreate 不会再次触发，需先停止扩展
        await vpnExtension.stopVpnExtensionAbility(VpnController.want());
      }
      await vpnExtension.startVpnExtensionAbility(VpnController.want());
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'restart vpn extension failed: %{public}s', `${e}`);
    }
  }
}
