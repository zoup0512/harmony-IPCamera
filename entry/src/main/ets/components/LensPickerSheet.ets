import { CameraDeviceOption } from '../model/CameraCapabilities';
import { UsbLens } from '../util/UsbLenses';
import { HM_BG, HM_BRAND, HM_BRAND_TINT, HM_DIVIDER, HM_FILL, HM_MASK, HM_ROW_MIN_HEIGHT,
  HM_TEXT, HM_TEXT_SECONDARY, HM_TEXT_TERTIARY, HmBanner, hmCard } from './HarmonyTheme';

@Component
export struct LensPickerSheet {
  @Prop devices: CameraDeviceOption[] = [];
  @Prop lenses: UsbLens[] = [];
  @Prop facing: number = 0;
  @Prop deviceId: string = '';
  @Prop usbKey: string = '';
  @Prop usbSelected: boolean = false;
  @Prop busy: boolean = false;
  @Prop notice: string = '';
  onBuiltin: (device: CameraDeviceOption) => void = () => {};
  onUsb: (lens: UsbLens) => void = () => {};
  onRefresh: () => void = () => {};
  onDismiss: () => void = () => {};

  private builtins(): CameraDeviceOption[] {
    if (this.devices.length === 0) {
      return [{ id: '', front: false }, { id: '', front: true }];
    }
    return this.devices.filter((d: CameraDeviceOption) => !d.front)
      .concat(this.devices.filter((d: CameraDeviceOption) => d.front));
  }

  private firstOfFacing(device: CameraDeviceOption): boolean {
    return !device.id || this.devices.find((d: CameraDeviceOption) => d.front === device.front)?.id === device.id;
  }

  private isCurrent(device: CameraDeviceOption): boolean {
    if (this.usbSelected || device.front !== (this.facing === 1)) return false;
    return this.deviceId && device.id ? device.id === this.deviceId : this.firstOfFacing(device);
  }

  private detail(device: CameraDeviceOption): string {
    return this.devices.some((d: CameraDeviceOption) => d.front === device.front && d.id !== device.id)
      ? device.id : '';
  }

  @Builder
  lensRow(icon: Resource, label: ResourceStr, subtitle: ResourceStr, usb: boolean,
    selected: () => boolean, key: string, activate: () => void) {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 12 }) {
        Stack() {
          SymbolGlyph(icon).fontSize(20).fontColor([usb ? HM_BRAND : HM_TEXT]).accessibilityLevel('no')
        }.width(36).height(36).borderRadius(14).backgroundColor(usb ? HM_BRAND_TINT : HM_FILL)
        Column({ space: 2 }) {
          Text(label).fontSize(16).fontWeight(FontWeight.Medium).fontColor(HM_TEXT)
            .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
          if (subtitle !== '') {
            Text(subtitle).fontSize(13).fontColor(HM_TEXT_SECONDARY).maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
        if (selected()) {
          Row({ space: 4 }) {
            Text('\u2713').fontSize(17).fontWeight(FontWeight.Bold).fontColor(HM_BRAND).accessibilityLevel('no')
            Text($r('app.string.lens_picker_selected')).fontSize(13).fontColor(HM_BRAND)
          }.constraintSize({ maxWidth: '36%' })
        } else {
          SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(16).fontColor([HM_TEXT_TERTIARY])
            .accessibilityLevel('no')
        }
      }.width('100%').padding({ top: 10, bottom: 10 }).constraintSize({ minHeight: HM_ROW_MIN_HEIGHT })
    }.id(key).width('100%').height('auto').padding(0).borderRadius(12)
      .backgroundColor(Color.Transparent).onClick(activate)
  }

  @Builder
  choices() {
    Text($r('app.string.lens_picker_builtin')).fontSize(14).fontColor(HM_TEXT_SECONDARY)
      .margin({ left: 8, top: 10, bottom: 8 })
    Column() {
      ForEach(this.builtins(), (device: CameraDeviceOption, index: number) => {
        if (index > 0) {
          Divider().strokeWidth(0.5).color(HM_DIVIDER).margin({ left: 48 })
        }
        this.lensRow(device.front ? $r('sys.symbol.person_filled_viewfinder') : $r('sys.symbol.camera'),
          device.front ? $r('app.string.lens_picker_front') : $r('app.string.lens_picker_rear'),
          this.detail(device), false, () => this.isCurrent(device),
          (device.front ? 'pickFrontLens' : 'pickRearLens') + (this.firstOfFacing(device) ? '' : index.toString()),
          () => this.onBuiltin(device))
      }, (device: CameraDeviceOption, index: number) => `${device.front}:${device.id}:${index}:${this.devices.length}`)
    }.attributeModifier(hmCard)
    Row() {
      Text($r('app.string.lens_picker_usb')).fontSize(14).fontColor(HM_TEXT_SECONDARY).layoutWeight(1)
      Button({ type: ButtonType.Capsule }) {
        Row({ space: 5 }) {
          SymbolGlyph($r('sys.symbol.arrow_clockwise')).fontSize(14).fontColor([HM_BRAND]).accessibilityLevel('no')
          Text($r('app.string.usb_probe_refresh')).fontSize(14).fontColor(HM_BRAND)
        }
      }.id('refreshLenses').height(44).padding({ left: 10, right: 8 })
        .backgroundColor(Color.Transparent).onClick(() => this.onRefresh())
    }.width('100%').padding({ left: 8, top: 4 })
    Column() {
      if (this.lenses.length === 0) {
        Text($r('app.string.lens_picker_empty')).fontSize(14).fontColor(HM_TEXT_SECONDARY)
          .width('100%').padding({ top: 14, bottom: 14 }).textAlign(TextAlign.Center)
      } else {
        ForEach(this.lenses, (lens: UsbLens, index: number) => {
          if (index > 0) {
            Divider().strokeWidth(0.5).color(HM_DIVIDER).margin({ left: 48 })
          }
          this.lensRow($r('sys.symbol.video'), lens.name,
            this.usbSelected && this.usbKey === lens.key ? '' : $r('app.string.lens_picker_authorize'),
            true, () => this.usbSelected && this.usbKey === lens.key,
            index === 0 ? 'pickUsbLens' : 'pickUsbLens' + index.toString(), () => this.onUsb(lens))
        }, (lens: UsbLens, index: number) => `${lens.key}:${lens.name}:${index}:${this.usbKey}:${this.usbSelected}`)
      }
    }.attributeModifier(hmCard)
  }

  build() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column().width('100%').height('100%').backgroundColor(HM_MASK).accessibilityLevel('no')
        .onClick(() => this.onDismiss())
      Scroll() {
        Column() {
          Row().width(36).height(4).borderRadius(2).backgroundColor(HM_TEXT_TERTIARY)
            .alignSelf(ItemAlign.Center).margin({ bottom: 4 })
          Row() {
            Text($r('app.string.lens_picker_title')).fontSize(20).fontWeight(FontWeight.Bold)
              .fontColor(HM_TEXT).layoutWeight(1)
            Button({ type: ButtonType.Circle }) {
              Stack() {
                SymbolGlyph($r('sys.symbol.xmark')).fontSize(17).fontColor([HM_TEXT])
              }.width(32).height(32).borderRadius(16).backgroundColor(HM_FILL)
            }.id('dismissLensPicker').width(44).height(44).padding(0).backgroundColor(Color.Transparent)
              .accessibilityText($r('app.string.lens_picker_close')).onClick(() => this.onDismiss())
          }.width('100%').padding({ left: 4 })
          if (this.notice !== '') {
            HmBanner(this.notice)
          }
          if (this.busy) {
            Row({ space: 12 }) {
              LoadingProgress().color(HM_BRAND).width(26).height(26)
              Text($r('app.string.lens_picker_pending')).fontSize(15).fontColor(HM_TEXT_SECONDARY)
            }.width('100%').justifyContent(FlexAlign.Center).padding({ top: 22, bottom: 22 })
            Button($r('app.string.srv_cancel')).width('100%').height(44).fontColor(HM_BRAND)
              .backgroundColor(HM_FILL).onClick(() => this.onDismiss())
          } else {
            this.choices()
          }
        }.width('100%').padding({ top: 10, left: 16, right: 16, bottom: 24 }).alignItems(HorizontalAlign.Start)
      }.width('100%').constraintSize({ maxWidth: 560, maxHeight: '90%' }).scrollBar(BarState.Auto)
        .backgroundColor(HM_BG).borderRadius({ topLeft: 24, topRight: 24 }).clip(true)
    }.width('100%').height('100%')
  }
}
