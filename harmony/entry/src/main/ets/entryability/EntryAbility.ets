import { AbilityConstant, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { NbCore } from '../common/NbCore';
import { buildInitArgs } from '../common/DeviceEnv';
import { VpnController } from '../common/VpnController';
import { InitResult } from '../common/Models';

const DOMAIN: number = 0x4E42;
const TAG: string = 'EntryAbility';

export default class EntryAbility extends UIAbility {
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    try {
      this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'setColorMode: %{public}s', `${e}`);
    }
    AppStorage.setOrCreate('uiContext', this.context);
    VpnController.init(this.context);

    const err: string = NbCore.load();
    if (err.length > 0) {
      AppStorage.setOrCreate('coreError', err);
      hilog.error(DOMAIN, TAG, 'core load failed: %{public}s', err);
      return;
    }
    try {
      const r: InitResult = NbCore.callSync<InitResult>('init', buildInitArgs(this.context, 'ui', 'info'));
      AppStorage.setOrCreate('coreVersion', r.version);
      AppStorage.setOrCreate('coreError', '');
    } catch (e) {
      AppStorage.setOrCreate('coreError', `${e}`);
    }
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    try {
      // 沉浸式布局：背景层铺到状态栏和手势条下面（内容仍按安全区避让）
      const win: window.Window = windowStage.getMainWindowSync();
      win.setWindowLayoutFullScreen(true);
      // 内容区按状态栏/手势条高度留白，背景层自己铺满
      const update = (): void => {
        const top: number = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM).topRect.height;
        const bottom: number = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR).bottomRect.height;
        const ui = win.getUIContext();
        AppStorage.setOrCreate('safeTop', ui.px2vp(top));
        AppStorage.setOrCreate('safeBottom', ui.px2vp(bottom));
      };
      windowStage.loadContent('pages/Index', (err) => {
        if (err.code) {
          hilog.error(DOMAIN, TAG, 'load content failed: %{public}s', JSON.stringify(err));
          return;
        }
        update();
      });
      win.on('avoidAreaChange', () => update());
      return;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'set full screen layout failed: %{public}s', `${e}`);
    }
    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, TAG, 'load content failed: %{public}s', JSON.stringify(err));
      }
    });
  }
}
