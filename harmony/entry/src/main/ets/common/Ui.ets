import { common, Want } from '@kit.AbilityKit';
import { pasteboard } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x4E42;
const TAG: string = 'Ui';

export function showToast(ui: UIContext, msg: string): void {
  try {
    ui.getPromptAction().showToast({ message: msg, duration: 2500 });
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'toast failed: %{public}s', `${e}`);
  }
}

export function formatBytes(n: number): string {
  if (n < 1024) {
    return `${n} B`;
  }
  const units: string[] = ['KB', 'MB', 'GB', 'TB'];
  let v: number = n / 1024;
  let i: number = 0;
  while (v >= 1024 && i < units.length - 1) {
    v /= 1024;
    i++;
  }
  return `${v.toFixed(1)} ${units[i]}`;
}

export function formatDuration(sec: number): string {
  if (sec < 60) {
    return `${sec} 秒`;
  }
  const m: number = Math.floor(sec / 60);
  if (m < 60) {
    return `${m} 分钟`;
  }
  const h: number = Math.floor(m / 60);
  if (h < 24) {
    return `${h} 小时 ${m % 60} 分`;
  }
  return `${Math.floor(h / 24)} 天 ${h % 24} 小时`;
}

/** netbird 运行状态的中文描述 */
export function statusText(status: string, connState: string, running: boolean): string {
  if (status === 'NeedsLogin') {
    return '需要登录';
  }
  if (status === 'LoginFailed') {
    return '登录失败';
  }
  if (status === 'SessionExpired') {
    return '会话已过期';
  }
  if (!running) {
    return '未连接';
  }
  switch (connState) {
    case 'connected':
      return '已连接';
    case 'connecting':
      return '连接中…';
    case 'disconnecting':
      return '断开中…';
    case 'no_network':
      return '无网络';
    default:
      return status === 'Connected' ? '已连接' : '连接中…';
  }
}

export function errMsg(e: Object): string {
  if (e instanceof Error) {
    return e.message;
  }
  return `${e}`;
}

export function copyText(text: string): void {
  try {
    const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
    pasteboard.getSystemPasteboard().setData(data);
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'copy failed: %{public}s', `${e}`);
  }
}

/** 用系统浏览器打开链接（SSO 登录） */
export async function openUrl(ctx: common.UIAbilityContext, url: string): Promise<void> {
  try {
    await ctx.openLink(url);
    return;
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'openLink failed, fallback to startAbility: %{public}s', `${e}`);
  }
  const want: Want = {
    action: 'ohos.want.action.viewData',
    entities: ['entity.system.browsable'],
    uri: url
  };
  await ctx.startAbility(want);
}
