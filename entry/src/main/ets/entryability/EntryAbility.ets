import { Configuration, UIAbility } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';

const TAG: string = 'IPCameraEntry';
const DOMAIN: number = 0x0000;

export default class EntryAbility extends UIAbility {
  private mainWindow?: window.Window;

  onDestroy(): void {
    hilog.info(DOMAIN, TAG, '%{public}s', 'Ability onDestroy');
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    // The app follows the system light/dark setting; pages paint themselves from resource colors.
    try {
      this.mainWindow = windowStage.getMainWindowSync();
      this.paintWindow();
    } catch (_) {
      hilog.warn(DOMAIN, TAG, 'Window theme unavailable');
    }
    windowStage.loadContent('pages/Devices', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, TAG, 'loadContent failed: %{public}s', JSON.stringify(err));
        return;
      }
      hilog.info(DOMAIN, TAG, '%{public}s', 'loadContent done');
    });
  }

  onConfigurationUpdate(_config: Configuration): void {
    this.paintWindow();
  }

  // The window background shows during page transitions; keep it in step with the color mode.
  private paintWindow(): void {
    if (!this.mainWindow) return;
    try {
      const argb = this.context.resourceManager.getColorSync($r('app.color.hm_bg').id) >>> 0;
      this.mainWindow.setWindowBackgroundColor(`#${argb.toString(16).padStart(8, '0')}`);
    } catch (_) {
      hilog.warn(DOMAIN, TAG, 'Window background unavailable');
    }
  }

  onWindowStageDestroy(): void {
    this.mainWindow = undefined;
  }

  onForeground(): void {
  }

  onBackground(): void {
  }
}
