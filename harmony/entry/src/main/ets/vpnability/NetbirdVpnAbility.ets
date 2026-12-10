import { Want } from '@kit.AbilityKit';
import { rpc } from '@kit.IPCKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { connection, vpnExtension, VpnExtensionAbility } from '@kit.NetworkKit';
import { NbCore } from '../common/NbCore';
import { VLog } from '../common/VLog';
import { buildInitArgs, physicalDnsServers } from '../common/DeviceEnv';
import {
  AvailableArgs, DnsArgs, EngineStoppedEvent, FdReply, ProtectedArgs, RoutesChangedEvent, StartArgs, TunConfig
} from '../common/Models';

const DOMAIN: number = 0x4E42;
const HOST_BINDING_PARAM: string = 'nbHostBinding';

class HostBinding extends rpc.RemoteObject {
  constructor() {
    super('netbird.vpn.host');
  }
}

function isHostBinding(want: Want): boolean {
  return want.parameters !== undefined && want.parameters[HOST_BINDING_PARAM] === true;
}
const TAG: string = 'NbVpn';

const FAMILY_V4: number = 1;
const FAMILY_V6: number = 2;

/**
 * NetBird 的 VPN 扩展。运行在独立进程中，持有 netbird 引擎：
 *  - onCreate：加载 Go 核心（role=vpn），启动引擎（RunWithoutLogin，登录已在 UI 进程完成）
 *  - Go 请求 configureInterface：用 VpnConnection.create() 建 TUN，把 fd 交还给 Go
 *  - Go 事件 routesChanged：以新路由重建 TUN，renewTun(fd)
 *  - 监听物理网络变化：通知引擎重连 / 更新上游 DNS
 *  - onDestroy：停止引擎并销毁 VPN
 */
export default class NetbirdVpnAbility extends VpnExtensionAbility {
  private conn: vpnExtension.VpnConnection | undefined = undefined;
  private tunFd: number = -1;
  private appliedKey: string = '';
  private pendingKey: string = '';
  private lastCfg: TunConfig | undefined = undefined;
  private netConn: connection.NetConnection | undefined = undefined;
  private destroyed: boolean = false;
  private configuring: Promise<number> | undefined = undefined;
  private lastNetId: number = -1;
  private engineStarted: boolean = false;

  onCreate(want: Want): void {
    this.conn = vpnExtension.createVpnConnection(this.context);
    if (isHostBinding(want)) {
      // 由 UI 绑定拉起（扩展刚被回收）：不自行启动，等 UI 的 startVpnExtensionAbility（onRequest）
      VLog.info(DOMAIN, TAG, 'vpn extension created by host binding, waiting for start request');
      return;
    }
    VLog.info(DOMAIN, TAG, 'vpn extension created');
    this.startup(want);
  }

  /** 扩展已存在时 startVpnExtensionAbility 只会触发 onRequest（SDK 未声明，运行时会调用）。 */
  onRequest(want: Want, startId: number): void {
    if (!this.engineStarted && !this.destroyed) {
      VLog.info(DOMAIN, TAG, 'start request on idle extension (startId=%{public}d)', startId);
      this.startup(want);
    }
  }

  /**
   * UI 绑定本扩展只为一件事：让扩展进程的回收优先级跟随 UI（不绑定时固定为 500，
   * 内存紧张时比普通后台应用更早被杀）。返回的对象不承载任何调用。
   */
  onConnect(want: Want): rpc.RemoteObject {
    VLog.info(DOMAIN, TAG, 'host bound');
    return new HostBinding();
  }

  onDisconnect(want: Want): void {
    VLog.info(DOMAIN, TAG, 'host unbound');
  }

  private startup(want: Want): void {
    this.engineStarted = true;

    const err: string = NbCore.load();
    if (err.length > 0) {
      VLog.error(DOMAIN, TAG, 'cannot load netbird core: %{public}s', err);
      return;
    }

    NbCore.handle('configureInterface', (payload: string) => this.onConfigureInterface(payload));
    NbCore.handle('protectSocket', (payload: string) => this.onProtectSocket(payload));
    NbCore.on('routesChanged', (payload: string) => {
      this.onRoutesChanged(payload);
    });
    NbCore.on('engineStopped', (payload: string) => {
      this.onEngineStopped(payload);
    });

    let logLevel: string = 'info';
    if (want.parameters !== undefined && typeof want.parameters['logLevel'] === 'string') {
      logLevel = want.parameters['logLevel'] as string;
    }

    try {
      NbCore.callSync<Object>('init', buildInitArgs(this.context, 'vpn', logLevel));
    } catch (e) {
      VLog.error(DOMAIN, TAG, 'core init failed: %{public}s', `${e}`);
      return;
    }

    this.watchNetwork();
    this.startEngine(logLevel);
  }

  onDestroy(): void {
    VLog.info(DOMAIN, TAG, 'vpn extension destroyed');
    this.destroyed = true;
    this.unwatchNetwork();
    try {
      NbCore.callSync<Object>('stop');
    } catch (e) {
      VLog.warn(DOMAIN, TAG, 'stop engine: %{public}s', `${e}`);
    }
    this.destroyTun();
  }

  private async startEngine(logLevel: string): Promise<void> {
    const args: StartArgs = { dns: physicalDnsServers(), logLevel: logLevel };
    try {
      await NbCore.call<Object>('start', args);
      VLog.info(DOMAIN, TAG, 'engine started, upstream dns=%{public}s', args.dns.join(','));
    } catch (e) {
      VLog.error(DOMAIN, TAG, 'engine start failed: %{public}s', `${e}`);
    }
  }

  // ------------------------------------------------------------ TUN

  private async onConfigureInterface(payload: string): Promise<string> {
    const cfg: TunConfig = JSON.parse(payload) as TunConfig;
    const fd: number = await this.createTun(cfg);
    const reply: FdReply = { fd: fd };
    return JSON.stringify(reply);
  }

  private async onProtectSocket(payload: string): Promise<string> {
    const req: FdReply = JSON.parse(payload) as FdReply;
    // 隧道尚未建立时 socket 本来就不走隧道；建立后本应用已被 blockedApplications 排除，这里只是兜底
    if (this.conn !== undefined && this.tunFd >= 0) {
      try {
        await this.conn.protect(req.fd);
      } catch (e) {
        // VPN 尚未建立时 protect 会失败，此时 socket 本来就不走隧道，忽略
      }
    }
    return '{}';
  }

  private createTun(cfg: TunConfig): Promise<number> {
    // 串行化：路由变化与引擎重启可能同时触发重建
    const prev: Promise<number> = this.configuring ?? Promise.resolve(-1);
    const next: Promise<number> = prev.catch(() => -1).then(() => this.doCreateTun(cfg));
    this.configuring = next;
    return next;
  }

  private async doCreateTun(cfg: TunConfig): Promise<number> {
    if (this.conn === undefined || this.destroyed) {
      throw new Error('vpn connection not available');
    }
    // 依次尝试：完整配置 → 去掉假 IP 段（域名路由用）→ 上一次成功的配置（保证隧道不断）
    const attempts: TunConfig[] = [cfg];
    const stripped: TunConfig = withRoutes(cfg, splitList(cfg.routes).filter((r: string) => !isFakeIpBlock(r)).join(';'));
    if (stripped.routes !== cfg.routes) {
      attempts.push(stripped);
    }
    const prev: TunConfig | undefined = this.lastCfg;
    if (prev !== undefined && prev.routes !== cfg.routes) {
      attempts.push(prev);
    }
    let lastErr: string = '';
    for (const c of attempts) {
      try {
        const fd: number = await this.createOnce(c);
        this.tunFd = fd;
        this.lastCfg = c;
        // 记下目标配置，避免对同一组路由反复重建
        this.appliedKey = cfgKey(cfg);
        VLog.info(DOMAIN, TAG, 'tun created fd=%{public}d routes=%{public}s', fd, c.routes);
        await this.protectProcess();
        return fd;
      } catch (e) {
        lastErr = errStr(e);
        VLog.warn(DOMAIN, TAG, 'create tun failed (%{public}s) routes=%{public}s', lastErr, c.routes);
      }
    }
    throw new Error(`create tun: ${lastErr}`);
  }

  private async createOnce(cfg: TunConfig): Promise<number> {
    const conn: vpnExtension.VpnConnection = this.conn as vpnExtension.VpnConnection;
    const vpnCfg: vpnExtension.VpnConfig = this.buildVpnConfig(cfg);
    VLog.info(DOMAIN, TAG, 'create tun addr=%{public}s mtu=%{public}d dns=%{public}s routes=%{public}s',
      cfg.address, cfg.mtu, cfg.dns, cfg.routes);
    if (this.tunFd >= 0) {
      // 系统不支持替换已有 VPN（2203002），必须先 destroy
      await this.destroyTun(true);
    }
    try {
      return await conn.create(vpnCfg);
    } catch (e) {
      if (errCode(e) !== ERR_VPN_EXISTS) {
        throw e as Error;
      }
      // 之前失败的 create 可能留下了半建好的 VPN
      VLog.warn(DOMAIN, TAG, 'vpn still exists, destroy and retry');
      await this.destroyTun(true);
      return await conn.create(vpnCfg);
    }
  }

  /** 让本进程（Go 引擎的所有 socket）绕过 VPN。API 22+；更早的系统依靠 blockedApplications。 */
  private async protectProcess(): Promise<void> {
    if (this.conn === undefined) {
      return;
    }
    try {
      await this.conn.protectProcessNet();
      NbCore.callSync<Object>('setProcessProtected', protectedTrue());
      VLog.info(DOMAIN, TAG, 'process network protected');
    } catch (e) {
      VLog.warn(DOMAIN, TAG, 'protectProcessNet unavailable: %{public}s', `${e}`);
    }
  }

  private async destroyTun(force: boolean = false): Promise<void> {
    if (this.conn === undefined || (this.tunFd < 0 && !force)) {
      return;
    }
    this.tunFd = -1;
    // 先让 Go 关掉它持有的 TUN fd，否则系统建不出新的虚拟网卡（create 报 2200003）
    try {
      NbCore.callSync<Object>('releaseTun');
    } catch (e) {
      VLog.warn(DOMAIN, TAG, 'releaseTun: %{public}s', errStr(e));
    }
    try {
      await this.conn.destroy();
      VLog.info(DOMAIN, TAG, 'vpn destroyed');
    } catch (e) {
      VLog.warn(DOMAIN, TAG, 'vpn destroy failed: %{public}s', errStr(e));
    }
    if (!this.destroyed) {
      // destroy 返回后系统仍在拆除，立刻 create 会报 2200003
      await sleep(DESTROY_SETTLE_MS);
    }
  }


  private async onRoutesChanged(payload: string): Promise<void> {
    const ev: RoutesChangedEvent = JSON.parse(payload) as RoutesChangedEvent;
    VLog.info(DOMAIN, TAG, 'routesChanged event: "%{public}s", tun=%{public}d', ev.routes, this.tunFd);
    if (this.lastCfg === undefined || this.destroyed) {
      return;
    }
    // 通知本身不带路由（netbird 新版传空串），以引擎当前的路由表为准
    let routes: string = ev.routes.length > 0 ? ev.routes : this.lastCfg.routes;
    let searchDomains: string = this.lastCfg.searchDomains;
    try {
      const ts: Record<string, string> = NbCore.callSync<Record<string, string>>('tunSettings');
      if (ts['routes'] !== undefined && ts['routes'].length > 0) {
        routes = ts['routes'];
      }
      if (ts['searchDomains'] !== undefined) {
        searchDomains = ts['searchDomains'];
      }
    } catch (e) {
      VLog.warn(DOMAIN, TAG, 'tunSettings failed: %{public}s', `${e}`);
    }
    const key: string = `${routes}|${searchDomains}`;
    if (key === this.appliedKey || key === this.pendingKey) {
      return;
    }
    this.pendingKey = key;
    VLog.info(DOMAIN, TAG, 'routes changed: %{public}s', routes);
    const cfg: TunConfig = {
      address: this.lastCfg.address,
      addressV6: this.lastCfg.addressV6,
      mtu: this.lastCfg.mtu,
      dns: this.lastCfg.dns,
      searchDomains: searchDomains,
      routes: routes
    };
    try {
      const fd: number = await this.createTun(cfg);
      const renew: FdReply = { fd: fd };
      await NbCore.call<Object>('renewTun', renew);
      VLog.info(DOMAIN, TAG, 'tun renewed with new routes');
    } catch (e) {
      VLog.error(DOMAIN, TAG, 'renew tun failed: %{public}s', errStr(e));
    } finally {
      if (this.pendingKey === key) {
        this.pendingKey = '';
      }
    }
  }

  private onEngineStopped(payload: string): void {
    const ev: EngineStoppedEvent = JSON.parse(payload) as EngineStoppedEvent;
    VLog.warn(DOMAIN, TAG, 'engine stopped: %{public}s', ev.error);
    // 引擎退出后拆掉隧道，避免流量被黑洞
    this.destroyTun();
  }

  private buildVpnConfig(cfg: TunConfig): vpnExtension.VpnConfig {
    const addresses: connection.LinkAddress[] = [];
    const v4: connection.LinkAddress | undefined = toLinkAddress(cfg.address);
    if (v4 !== undefined) {
      addresses.push(v4);
    }
    const v6: connection.LinkAddress | undefined = toLinkAddress(cfg.addressV6);
    if (v6 !== undefined) {
      addresses.push(v6);
    }

    const routes: connection.RouteInfo[] = [];
    for (const r of splitList(cfg.routes)) {
      const ri: connection.RouteInfo | undefined = toRoute(r, v6 !== undefined);
      if (ri !== undefined) {
        routes.push(ri);
      }
    }

    const vpnCfg: vpnExtension.VpnConfig = {
      addresses: addresses,
      routes: routes,
      mtu: cfg.mtu > 0 ? cfg.mtu : 1280,
      isIPv4Accepted: true,
      isIPv6Accepted: v6 !== undefined,
      isInternal: false,
      isBlocking: false,
      // 把本应用排除出隧道：Go 引擎连接管理/信令/中继服务器的流量不会被自己的隧道吞掉
      blockedApplications: [this.context.applicationInfo.name]
    };
    if (cfg.dns.length > 0) {
      vpnCfg.dnsAddresses = [cfg.dns];
    }
    const sd: string[] = splitList(cfg.searchDomains);
    if (sd.length > 0) {
      vpnCfg.searchDomains = sd;
    }
    return vpnCfg;
  }

  // ------------------------------------------------------------ 物理网络监听

  private watchNetwork(): void {
    try {
      const spec: connection.NetSpecifier = {
        netCapabilities: {
          networkCap: [connection.NetCap.NET_CAPABILITY_INTERNET],
          bearerTypes: [
            connection.NetBearType.BEARER_CELLULAR,
            connection.NetBearType.BEARER_WIFI,
            connection.NetBearType.BEARER_ETHERNET
          ]
        }
      };
      const nc: connection.NetConnection = connection.createNetConnection(spec);
      nc.on('netAvailable', (h: connection.NetHandle) => {
        this.onPhysicalNetAvailable(h);
      });
      nc.on('netLost', (h: connection.NetHandle) => {
        this.onPhysicalNetLost(h);
      });
      nc.on('netConnectionPropertiesChange', (data: connection.NetConnectionPropertyInfo) => {
        this.pushHostDns();
      });
      nc.register((err: BusinessError) => {
        if (err) {
          VLog.warn(DOMAIN, TAG, 'net register failed: %{public}d', err.code);
        }
      });
      this.netConn = nc;
    } catch (e) {
      VLog.warn(DOMAIN, TAG, 'watch network failed: %{public}s', `${e}`);
    }
  }

  private unwatchNetwork(): void {
    if (this.netConn !== undefined) {
      try {
        this.netConn.unregister((err: BusinessError) => {
        });
      } catch (e) {
        // ignore
      }
      this.netConn = undefined;
    }
  }

  private onPhysicalNetAvailable(h: connection.NetHandle): void {
    try {
      NbCore.callSync<Object>('setNetworkAvailable', availability(true));
      if (this.lastNetId >= 0 && this.lastNetId !== h.netId) {
        VLog.info(DOMAIN, TAG, 'physical network switched %{public}d -> %{public}d', this.lastNetId, h.netId);
        NbCore.callSync<Object>('notifyNetworkChange');
      }
      this.lastNetId = h.netId;
    } catch (e) {
      // 引擎未就绪
    }
    this.pushHostDns();
  }

  private onPhysicalNetLost(h: connection.NetHandle): void {
    try {
      const nets: connection.NetHandle[] = connection.getAllNetsSync();
      let hasPhysical: boolean = false;
      for (const n of nets) {
        const caps: connection.NetCapabilities = connection.getNetCapabilitiesSync(n);
        if (caps.bearerTypes.indexOf(connection.NetBearType.BEARER_VPN) < 0) {
          hasPhysical = true;
        }
      }
      if (!hasPhysical) {
        NbCore.callSync<Object>('setNetworkAvailable', availability(false));
      }
    } catch (e) {
      // ignore
    }
  }

  private pushHostDns(): void {
    NbCore.call<Object>('updateHostDNS', dnsArgs(physicalDnsServers())).catch(() => {
    });
  }
}

function protectedTrue(): ProtectedArgs {
  const a: ProtectedArgs = { protected: true };
  return a;
}

function availability(v: boolean): AvailableArgs {
  const a: AvailableArgs = { available: v };
  return a;
}

function dnsArgs(servers: string[]): DnsArgs {
  const a: DnsArgs = { dns: servers };
  return a;
}

const ERR_VPN_EXISTS: number = 2203002;
const DESTROY_SETTLE_MS: number = 800;

function sleep(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => {
    setTimeout(resolve, ms);
  });
}

function errCode(e: Object | undefined | null): number {
  if (e === undefined || e === null) {
    return 0;
  }
  const be: BusinessError = e as BusinessError;
  return be.code !== undefined ? Number(be.code) : 0;
}

function cfgKey(c: TunConfig): string {
  return `${c.routes}|${c.searchDomains}`;
}

function withRoutes(c: TunConfig, routes: string): TunConfig {
  const n: TunConfig = {
    address: c.address,
    addressV6: c.addressV6,
    mtu: c.mtu,
    dns: c.dns,
    searchDomains: c.searchDomains,
    routes: routes
  };
  return n;
}

// netbird 为域名路由分配的假 IP 段（240.0.0.0/8、100::/64），系统可能拒绝非单播网段
function isFakeIpBlock(r: string): boolean {
  return r.startsWith('240.') || r.startsWith('100::');
}

function errStr(e: Object | undefined | null): string {
  if (e === undefined || e === null) {
    return 'unknown';
  }
  const be: BusinessError = e as BusinessError;
  if (be.code !== undefined) {
    return `code=${be.code} ${be.message}`;
  }
  return `${e}`;
}

function splitList(s: string): string[] {
  if (s === undefined || s.length === 0) {
    return [];
  }
  return s.split(';').map((x: string) => x.trim()).filter((x: string) => x.length > 0);
}

function familyOf(ip: string): number {
  return ip.indexOf(':') >= 0 ? FAMILY_V6 : FAMILY_V4;
}

function toLinkAddress(cidr: string): connection.LinkAddress | undefined {
  if (cidr === undefined || cidr.length === 0) {
    return undefined;
  }
  const parts: string[] = cidr.split('/');
  const ip: string = parts[0];
  const fam: number = familyOf(ip);
  const prefix: number = parts.length > 1 ? parseInt(parts[1]) : (fam === FAMILY_V4 ? 32 : 128);
  const la: connection.LinkAddress = {
    address: { address: ip, family: fam, port: 0 },
    prefixLength: prefix
  };
  return la;
}

function toRoute(cidr: string, hasV6: boolean): connection.RouteInfo | undefined {
  const la: connection.LinkAddress | undefined = toLinkAddress(cidr);
  if (la === undefined) {
    return undefined;
  }
  const fam: number = la.address.family ?? FAMILY_V4;
  if (fam === FAMILY_V6 && !hasV6) {
    // 隧道没有 IPv6 地址时不能装 IPv6 路由
    return undefined;
  }
  const ri: connection.RouteInfo = {
    interface: '',
    destination: la,
    gateway: { address: fam === FAMILY_V4 ? '0.0.0.0' : '::', family: fam, port: 0 },
    hasGateway: false,
    isDefaultRoute: la.prefixLength === 0
  };
  return ri;
}
