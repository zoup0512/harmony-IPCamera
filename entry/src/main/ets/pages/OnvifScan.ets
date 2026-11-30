import { pasteboard } from '@kit.BasicServicesKit';
import { OnvifDevice, RtspServer } from '../model/RtspServer';
import { fitsDeviceStore, publicEndpoint, saveDevice } from '../util/DeviceStore';

import { HM_BG, HM_BRAND, HM_BRAND_TINT, HM_CARD, HM_TEXT, HM_TEXT_SECONDARY } from '../components/HarmonyTheme';
import { MgrAction, MgrIcon, MgrMore, MgrScanProgress, MgrToolbar } from '../components/MgrToolbar';

@Entry
@Component
struct OnvifScan {
  @State scanning: boolean = false;
  @State saving: boolean = false;
  @State searched: boolean = false;
  @State devices: OnvifDevice[] = [];
  @State added: string[] = [];
  private server: RtspServer = new RtspServer();

  private generation: number = 0;

  onPageHide(): void { this.generation++; }

  notice(message: Resource): void {
    this.getUIContext().getPromptAction().showToast({ message: message });
  }

  async onScan(): Promise<void> {
    if (this.scanning || this.saving) return;
    const gen = ++this.generation;
    this.scanning = true;
    try {
      const result = await this.server.scanOnvif(4000);
      if (gen !== this.generation) return;
      this.devices = result;
      this.searched = true;
    } catch (_) {
      if (gen === this.generation) this.notice($r('app.string.scan_discovery_failed'));
    } finally {
      this.scanning = false;
    }
  }

  async add(dev: OnvifDevice): Promise<void> {
    if (this.saving || this.added.includes(dev.streamUri)) return;
    if (!fitsDeviceStore({ name: dev.model, url: dev.streamUri })) {
      this.notice($r('app.string.scan_too_long'));
      return;
    }
    this.saving = true;
    try {
      await saveDevice('', dev.model, dev.streamUri);
      this.added = this.added.concat([dev.streamUri]);
      this.notice($r('app.string.scan_device_added'));
    } catch (_) {
      this.notice($r('app.string.scan_store_error'));
    } finally {
      this.saving = false;
    }
  }

  async copy(value: string): Promise<void> {
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, value);
      const options = data.getProperty();
      options.shareOption = pasteboard.ShareOption.LOCALDEVICE;
      data.setProperty(options);
      await pasteboard.getSystemPasteboard().setData(data);
      this.notice($r('app.string.scan_copied'));
    } catch (_) {
      this.notice($r('app.string.scan_copy_error'));
    }
  }

  private inspect(dev: OnvifDevice): void {
    if (this.scanning || this.saving) return;
    const gen = this.generation;
    const endpoint = publicEndpoint(dev.streamUri);
    const service = publicEndpoint(dev.xaddrs.split(/\s+/)[0]);
    const added = this.added.includes(dev.streamUri);
    const details = dev.profile ? service + '\n' + getContext(this).resourceManager
      .getStringSync($r('app.string.scan_profile').id, dev.profile) : service;
    this.getUIContext().showAlertDialog({
      title: dev.model || $r('app.string.scan_unnamed'), subtitle: details,
      message: endpoint ? $r('app.string.mgr_ui_confirm_device', endpoint) : $r('app.string.scan_no_stream'),
      buttonDirection: DialogButtonDirection.VERTICAL,
      buttons: [
        { value: added ? $r('app.string.scan_added') : $r('app.string.scan_add_device'), enabled: !!endpoint && !added,
          action: () => { if (gen === this.generation) this.add(dev); } },
        { value: $r('app.string.scan_copy'), enabled: !!endpoint,
          action: () => { if (gen === this.generation) this.copy(dev.streamUri); } },
        { value: $r('app.string.pub_cancel'), action: () => {} }
      ]
    });
  }

  build() {
    Column() {
      MgrToolbar({ title: $r('app.string.scan_discovery_title') }) {
        MgrIcon({ icon: $r('sys.symbol.magnifyingglass'), label: $r('app.string.scan_scan_network'),
          enabledAction: !this.scanning && !this.saving, action: () => this.onScan() })
        MgrMore({ enabledAction: !this.scanning && !this.saving }) { this.more() }
      }
      if (this.scanning) {
        MgrScanProgress()
      }
      if (this.devices.length) {
        List({ space: 12 }) {
          ForEach(this.devices, (dev: OnvifDevice) => {
            ListItem() {
              Row({ space: 12 }) {
                Stack() {
                  SymbolGlyph($r('sys.symbol.video_fill')).fontSize(22).fontColor([HM_BRAND]).accessibilityLevel('no')
                }.width(44).height(44).borderRadius(14).backgroundColor(HM_BRAND_TINT)
                Column({ space: 4 }) {
                  Text(dev.model || $r('app.string.scan_unnamed')).fontSize(16).fontWeight(FontWeight.Medium).fontColor(HM_TEXT)
                    .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                  Text(publicEndpoint(dev.xaddrs.split(/\s+/)[0]) || publicEndpoint(dev.streamUri))
                    .fontSize(12).fontColor(HM_TEXT_SECONDARY).maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }.layoutWeight(1).alignItems(HorizontalAlign.Start)
                if (this.added.includes(dev.streamUri)) {
                  Text($r('app.string.scan_added')).fontSize(12).fontColor(HM_BRAND)
                    .padding({ left: 8, right: 8, top: 2, bottom: 2 }).borderRadius(10).backgroundColor(HM_BRAND_TINT)
                }
              }.width('100%').padding(12).borderRadius(20).backgroundColor(HM_CARD)
                .enabled(!this.scanning && !this.saving).onClick(() => this.inspect(dev))
            }
          }, (_dev: OnvifDevice, index: number) => `${this.generation}-${index}`)
        }.layoutWeight(1).width('100%').padding({ left: 16, right: 16 }).contentStartOffset(8).contentEndOffset(16)
          .edgeEffect(EdgeEffect.Spring)
      } else {
        Column({ space: 8 }) {
          Stack() {
            SymbolGlyph($r('sys.symbol.dot_radiowaves_left_and_right')).fontSize(36).fontColor([HM_BRAND]).accessibilityLevel('no')
          }.width(88).height(88).borderRadius(44).backgroundColor(HM_BRAND_TINT).margin({ bottom: 8 })
          Text(this.scanning ? $r('app.string.scan_scanning') : this.searched ? $r('app.string.scan_discovery_empty') : $r('app.string.scan_discovery_ready'))
            .fontSize(16).fontWeight(FontWeight.Medium).fontColor(HM_TEXT).textAlign(TextAlign.Center)
          if (!this.scanning) {
            Text($r('app.string.scan_discovery_hint')).fontSize(14).fontColor(HM_TEXT_SECONDARY).textAlign(TextAlign.Center)
            MgrAction({ label: $r('app.string.scan_scan_network'), enabledAction: !this.saving, action: () => this.onScan() })
          }
        }.width('100%').layoutWeight(1).justifyContent(FlexAlign.Center).padding(20)
      }
    }.width('100%').height('100%').backgroundColor(HM_BG)
  }

  @Builder more() {
    Menu() {
      MenuItem({ content: $r('app.string.scan_manage'), labelInfo: 'HarmonyOS' })
        .onClick(() => this.getUIContext().getRouter().pushUrl({ url: 'pages/OnvifManaged' }))
    }
  }
}
