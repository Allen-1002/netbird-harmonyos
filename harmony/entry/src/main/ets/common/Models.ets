// 与 Go 核心 (core/*.go) JSON 结构一一对应的数据模型

export interface CallResult {
  ok: boolean;
  result?: Object;
  error?: string;
}

export interface InitArgs {
  role: string; // 'ui' | 'vpn'
  filesDir: string;
  cacheDir: string;
  deviceName: string;
  uiVersion: string;
  osName: string;
  osVersion: string;
  model: string;
  manufacturer: string;
  serial: string;
  logLevel: string;
}

export interface InitResult {
  version: string;
}

export interface PreferencesView {
  rosenpassEnabled: boolean;
  rosenpassPermissive: boolean;
  disableClientRoutes: boolean;
  disableServerRoutes: boolean;
  disableDns: boolean;
  disableFirewall: boolean;
  blockInbound: boolean;
  disableIpv6: boolean;
  serverSshAllowed: boolean;
  forceRelay: boolean;
}

export interface ConfigView {
  managementUrl: string;
  adminUrl: string;
  hasPreSharedKey: boolean;
  preferences: PreferencesView;
  configPath: string;
  registered: boolean;
}

export interface StatusView {
  vpnProcess?: boolean; // 状态来自 VPN 扩展进程；false/缺省表示扩展进程不存在
  running: boolean;
  status: string;     // Idle / Connecting / Connected / NeedsLogin / LoginFailed / SessionExpired
  connState: string;  // disconnected / connecting / connected / disconnecting / no_network
  address: string;
  lastError: string;
  peersConnected: number;
  peersTotal: number;
  uptimeSec: number;
  sessionExpiresAt: number;
}

export interface PeerView {
  ip: string;
  ipv6: string;
  fqdn: string;
  status: string; // idle / connecting / connected
  pubKey: string;
  latency: string;
  latencyMs: number;
  bytesRx: number;
  bytesTx: number;
  connStatusUpdate: string;
  relayed: boolean;
  rosenpassEnabled: boolean;
  lastHandshake: string;
  localCandidateType: string;
  remoteCandidateType: string;
  localCandidateEndpoint: string;
  remoteCandidateEndpoint: string;
  routes: string[];
}

export interface DomainView {
  address: string;
  resolvedIps: string[];
}

export interface NetworkView {
  name: string;
  network: string;
  peer: string;
  status: string;
  selected: boolean;
  exitNode: boolean;
  domains: DomainView[];
}

export interface ProfileView {
  id: string;
  name: string;
  email: string;
  isActive: boolean;
}

export interface ServerCheckResult {
  ssoSupported: boolean;
}

export interface LoginRequiredResult {
  required: boolean;
}

export interface LogsView {
  ui: string;
  vpn: string;
}

// Go -> ArkTS 请求 configureInterface 的参数
export interface TunConfig {
  address: string;
  addressV6: string;
  mtu: number;
  dns: string;
  searchDomains: string;
  routes: string;
}

export interface FdReply {
  fd: number;
}

export interface OpenUrlEvent {
  url: string;
  userCode: string;
}

export interface RoutesChangedEvent {
  routes: string;
}

export interface EngineStoppedEvent {
  error: string;
}

export interface StartArgs {
  dns: string[];
  logLevel: string;
}

// 跨进程共享的少量 UI 偏好（存在 preferences 里）
export const PREF_STORE = 'nb_ui';
export const PREF_AUTO_RECONNECT = 'autoReconnect';
export const PREF_LOG_LEVEL = 'logLevel';
export const PREF_WANT_CONNECTED = 'wantConnected';

export interface ProtectedArgs {
  protected: boolean;
}

export interface AvailableArgs {
  available: boolean;
}

export interface DnsArgs {
  dns: string[];
}
