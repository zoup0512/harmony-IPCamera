import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { BusinessError } from '@kit.BasicServicesKit';
import { scanBarcode, scanCore } from '@kit.ScanKit';
import { DeviceDraft, DeviceItem, deleteDevice, fitsDeviceStore, listDevices, publicEndpoint, readDevice,
  readDeviceQr, saveDevice } from '../util/DeviceStore';

import { HM_BG, HM_BRAND, HM_BRAND_TINT, HM_CARD, HM_FILL, HM_ICON_BUTTON, HM_MASK, HM_ON_BRAND, HM_POPUP,
  HM_TEXT, HM_TEXT_SECONDARY, HM_TEXT_TERTIARY, HM_TITLE_BAR_HEIGHT, hmCard, hmInput, hmPrimaryButton,
  hmSecondaryButton } from '../components/HarmonyTheme';

// A process launch preference, not an on-resume or every-navigation preference.
let checkedAutoStart = false;
const FAB_SIZE = 56;
// The Android widget's shadow insets add to main.xml's 10/18dp layout margins.
const FAB_RIGHT = 15;
const FAB_BOTTOM = 25;
const SERVICE_HEIGHT = 54;

@Entry
@Component
struct Devices {
  @State items: DeviceItem[] = [];
  @State query: string = '';
  @State editing: boolean = false;
  @State name: string = '';
  @State address: string = '';
  @State busy: boolean = false;
  @State loading: boolean = true;
  @State loadFailed: boolean = false;
  @State canScan: boolean = false;
  @State adding: boolean = false;
  @State searching: boolean = false;
  @State rowMenuId: string = '';
  @State fabHidden: boolean = false;
  @State pageWidth: number = 360;
  private firstRow: number = 0;
  private editId: string = '';
  private generation: number = 0;

  aboutToAppear(): void {
    this.canScan = canIUse('SystemCapability.Multimedia.Scan.ScanBarcode') &&
      canIUse('SystemCapability.Multimedia.Scan.Core');
  }

  onPageShow(): void {
    if (!checkedAutoStart) {
      checkedAutoStart = true;
      try {
        const ctx = getContext(this) as common.UIAbilityContext;
        const settings = preferences.getPreferencesSync(ctx, { name: 'ipcamSettings' });
        const autoRtsp = settings.getSync('auto_rtsp_after_turn_on', false) === true;
        const autoRtmp = settings.getSync('auto_rtmp_after_turn_on', false) === true;
        if (autoRtsp || autoRtmp) {
          this.open('pages/Index', true);
        }
      } catch (_) {
        this.notice($r('app.string.dm_settings_error'));
      }
    }
    this.refresh();
  }

  onBackPress(): boolean {
    if (this.busy) return true;
    if (this.rowMenuId !== '') {
      this.rowMenuId = '';
    } else if (this.adding) {
      this.adding = false;
    } else if (this.editing) {
      this.closeEditor();
    } else if (this.searching) {
      this.closeSearch();
    } else {
      return false;
    }
    return true;
  }

  closeSearch(): void {
    this.query = '';
    this.searching = false;
    this.fabHidden = false;
  }

  onPageHide(): void {
    this.adding = false;
    this.rowMenuId = '';
    this.fabHidden = false;
  }

  rowActions(item: DeviceItem): MenuElement[] {
    return [
      { value: $r('app.string.dm_edit'), action: () => { this.rowMenuId = ''; this.edit(item); } },
      { value: $r('app.string.dm_delete'), action: () => { this.rowMenuId = ''; this.confirmDelete(item); } }
    ];
  }

  // As in the reference, get out of the way when moving down the list. Restore the
  // button on scroll stop too: reaching the last row must not strand the add action.
  onListPosition(first: number): void {
    if (first !== this.firstRow && !this.adding) this.fabHidden = first > this.firstRow;
    this.firstRow = first;
  }

  notice(message: Resource): void {
    this.getUIContext().getPromptAction().showToast({ message: message });
  }

  async refresh(): Promise<void> {
    const generation = ++this.generation;
    this.loading = true;
    this.loadFailed = false;
    try {
      const rows = await listDevices();
      if (generation === this.generation) this.items = rows;
    } catch (_) {
      if (generation === this.generation) this.loadFailed = true;
    } finally {
      if (generation === this.generation) this.loading = false;
    }
  }

  matches(): DeviceItem[] {
    const needle = this.query.trim().toLowerCase();
    return this.items.filter((item: DeviceItem) =>
      item.name.toLowerCase().includes(needle) || item.endpoint.toLowerCase().includes(needle));
  }

  async open(page: string, coldAutoStart: boolean = false): Promise<void> {
    try {
      const router = this.getUIContext().getRouter();
      if (coldAutoStart) {
        await router.pushUrl({ url: page, params: { coldAutoStart: true } });
      } else {
        await router.pushUrl({ url: page });
      }
    } catch (_) {
      this.notice($r('app.string.dm_open_error'));
    }
  }

  async openSettings(): Promise<void> {
    try {
      await this.getUIContext().getRouter().pushUrl({ url: 'pages/Index', params: { section: 'settings' } });
    } catch (_) {
      this.notice($r('app.string.dm_open_error'));
    }
  }

  async play(item: DeviceItem): Promise<void> {
    if (this.busy) return;
    this.busy = true;
    try {
      // Never put a saved URL (stream keys, signed queries, userinfo) in navigation state.
      await this.getUIContext().getRouter().pushUrl({ url: 'pages/Player', params: { deviceId: item.id } });
    } catch (_) {
      this.notice($r('app.string.dm_open_error'));
    } finally {
      this.busy = false;
    }
  }

  startEditor(id: string, draft: DeviceDraft): void {
    this.editId = id;
    this.name = draft.name;
    this.address = draft.url;
    this.editing = true;
  }

  closeEditor(): void {
    this.editing = false;
    this.editId = '';
    this.address = '';
    this.name = '';
  }

  async edit(item: DeviceItem): Promise<void> {
    if (this.busy) return;
    this.busy = true;
    try {
      this.startEditor(item.id, await readDevice(item.id));
    } catch (_) {
      this.notice($r('app.string.dm_store_error'));
    } finally {
      this.busy = false;
    }
  }

  async scan(): Promise<void> {
    if (!this.canScan || this.busy) return;
    this.busy = true;
    try {
      const result = await scanBarcode.startScanForResult(getContext(this) as common.UIAbilityContext,
        { scanTypes: [scanCore.ScanType.QR_CODE], enableAlbum: true });
      try {
        this.startEditor('', readDeviceQr(result.originalValue));
      } catch (_) {
        this.notice($r('app.string.dm_invalid_qr'));
      }
    } catch (err) {
      const code = (err as BusinessError).code;
      if (code === 801) this.canScan = false;
      if (code !== scanCore.ScanErrorCode.SCAN_SERVICE_CANCELED) this.notice($r('app.string.dm_scan_error'));
    } finally {
      this.busy = false;
    }
  }

  async save(): Promise<void> {
    if (this.busy) return;
    const draft: DeviceDraft = { name: this.name.trim(), url: this.address.trim() };
    if (!publicEndpoint(draft.url)) {
      this.notice($r('app.string.viewer_device_invalid_url'));
      return;
    }
    if (!fitsDeviceStore(draft)) {
      this.notice($r('app.string.dm_too_long'));
      return;
    }
    this.busy = true;
    try {
      await saveDevice(this.editId, draft.name, draft.url);
      this.query = '';
      this.closeEditor();
      await this.refresh();
    } catch (_) {
      this.notice($r('app.string.dm_store_error'));
    } finally {
      this.busy = false;
    }
  }

  confirmDelete(item: DeviceItem): void {
    this.getUIContext().showAlertDialog({
      title: $r('app.string.dm_confirm_delete'), message: item.name,
      primaryButton: { value: $r('app.string.dm_cancel'), action: () => {} },
      secondaryButton: { value: $r('app.string.dm_delete'), fontColor: '#E84026', action: () => this.remove(item.id) }
    });
  }

  async remove(id: string): Promise<void> {
    if (this.busy) return;
    this.busy = true;
    try {
      await deleteDevice(id);
      await this.refresh();
    } catch (_) {
      this.notice($r('app.string.dm_store_error'));
    } finally {
      this.busy = false;
    }
  }

  @Builder
  editor() {
    Column() {
      Row({ space: 12 }) {
        Button({ type: ButtonType.Circle }) { this.icon($r('sys.symbol.xmark'), 20, HM_TEXT) }
          .width(HM_ICON_BUTTON).height(HM_ICON_BUTTON).padding(0).backgroundColor(HM_FILL)
          .accessibilityText($r('app.string.dm_cancel')).onClick(() => this.closeEditor())
        Text(this.editId ? $r('app.string.dm_edit_device') : $r('app.string.dm_add_device'))
          .fontSize(20).fontWeight(FontWeight.Bold).fontColor(HM_TEXT).layoutWeight(1)
      }.width('100%').height(HM_TITLE_BAR_HEIGHT)
      Column({ space: 8 }) {
        Text($r('app.string.dm_name')).fontSize(14).fontWeight(FontWeight.Medium).fontColor(HM_TEXT_SECONDARY)
          .padding({ left: 12, top: 8 })
        TextInput({ text: this.name, placeholder: $r('app.string.dm_name_hint') }).attributeModifier(hmInput)
          .accessibilityText($r('app.string.dm_name'))
          .maxLength(80).onChange((value: string) => { this.name = value; })
        Text($r('app.string.dm_url')).fontSize(14).fontWeight(FontWeight.Medium).fontColor(HM_TEXT_SECONDARY)
          .padding({ left: 12, top: 8 })
        TextInput({ text: this.address, placeholder: $r('app.string.viewer_device_url_hint') }).attributeModifier(hmInput)
          .type(InputType.Password).showPasswordIcon(false).enableAutoFill(false)
          .accessibilityText($r('app.string.dm_url'))
          .onChange((value: string) => { this.address = value; })
        Text($r('app.string.dm_auth_hint')).fontSize(12).fontColor(HM_TEXT_TERTIARY).padding({ left: 12, right: 12, bottom: 8 })
      }.attributeModifier(hmCard).padding(16).alignItems(HorizontalAlign.Start).margin({ top: 8 })
      Column({ space: 12 }) {
        Button($r('app.string.dm_save')).attributeModifier(hmPrimaryButton).width('100%').onClick(() => this.save())
        Button($r('app.string.dm_cancel')).attributeModifier(hmSecondaryButton).width('100%').onClick(() => this.closeEditor())
      }.width('100%').margin({ top: 24 })
    }.padding({ left: 16, right: 16, bottom: 24 }).width('100%').alignItems(HorizontalAlign.Start).enabled(!this.busy)
  }

  @Builder
  icon(symbol: Resource, size: number, color: ResourceColor) {
    SymbolGlyph(symbol).fontSize(`${size}vp`).fontColor([color]).accessibilityLevel('no')
  }

  @Builder
  roundButton(symbol: Resource, label: Resource, run: () => void) {
    Button({ type: ButtonType.Circle }) { this.icon(symbol, 20, HM_TEXT) }
      .width(HM_ICON_BUTTON).height(HM_ICON_BUTTON).padding(0).backgroundColor(HM_FILL)
      .accessibilityText(label).onClick(run)
  }

  @Builder
  homeToolbar() {
    Column() {
      if (this.searching) {
        Row({ space: 12 }) {
          this.roundButton($r('sys.symbol.arrow_left'), $r('app.string.home_ui_close_search'), () => this.closeSearch())
          Search({ value: this.query, placeholder: $r('app.string.dm_search') })
            .layoutWeight(1).height(40).defaultFocus(true).accessibilityText($r('app.string.dm_search'))
            .backgroundColor(HM_FILL).onChange((value: string) => { this.query = value; this.fabHidden = false; })
        }.width('100%').height(HM_TITLE_BAR_HEIGHT)
      } else {
        Row({ space: 12 }) {
          Blank().layoutWeight(1)
          this.roundButton($r('sys.symbol.magnifyingglass'), $r('app.string.dm_search'), () => { this.searching = true; })
          this.roundButton($r('sys.symbol.gearshape'), $r('app.string.home_ui_settings'), () => this.openSettings())
        }.width('100%').height(HM_TITLE_BAR_HEIGHT)
        Column({ space: 2 }) {
          Text($r('app.string.home_ui_title')).fontSize(30).fontWeight(FontWeight.Bold).fontColor(HM_TEXT)
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          if (!this.loading && this.items.length > 0) {
            Text($r('app.string.home_ui_count', `${this.items.length}`)).fontSize(14).fontColor(HM_TEXT_SECONDARY)
          }
        }.width('100%').alignItems(HorizontalAlign.Start).padding({ bottom: 12 })
      }
    }.width('100%').padding({ left: 16, right: 16 }).backgroundColor(HM_BG)
  }

  @Builder
  deviceRow(item: DeviceItem) {
    Row({ space: 4 }) {
      Button({ type: ButtonType.Normal }) {
        Row({ space: 12 }) {
          Stack() { this.icon($r('sys.symbol.video_fill'), 22, HM_BRAND) }
            .width(44).height(44).borderRadius(14).backgroundColor(HM_BRAND_TINT)
          Column({ space: 4 }) {
            Text(item.name).fontSize(16).fontWeight(FontWeight.Medium).fontColor(HM_TEXT)
              .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(item.endpoint).fontSize(12).fontColor(HM_TEXT_SECONDARY)
              .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          }.layoutWeight(1).alignItems(HorizontalAlign.Start)
        }.width('100%').padding({ left: 12, top: 12, bottom: 12 })
      }.layoutWeight(1).height('auto').padding(0).borderRadius(20).backgroundColor(Color.Transparent)
        .accessibilityText($r('app.string.home_ui_play_camera', item.name, item.endpoint))
        .onClick(() => { if (!this.rowMenuId) this.play(item); })
        .gesture(LongPressGesture({ repeat: false }).onAction(() => { this.rowMenuId = item.id; }))
      Button({ type: ButtonType.Circle }) { this.icon($r('sys.symbol.more'), 20, HM_TEXT_SECONDARY) }
        .width(HM_ICON_BUTTON).height(HM_ICON_BUTTON).padding(0).backgroundColor(Color.Transparent).margin({ right: 8 })
        .accessibilityText($r('app.string.home_ui_camera_actions', item.name))
        .onClick(() => { this.rowMenuId = item.id; })
        .bindMenu(this.rowMenuId === item.id, this.rowActions(item), {
          onDisappear: () => { if (this.rowMenuId === item.id) this.rowMenuId = ''; }
        })
    }.width('100%').borderRadius(20).backgroundColor(HM_CARD)
  }

  @Builder
  listArea() {
    if (this.loading || this.loadFailed || this.matches().length === 0) {
      Scroll() {
        Column({ space: 12 }) {
          if (this.loading) {
            LoadingProgress().width(40).height(40).color(HM_BRAND)
            Text($r('app.string.dm_loading')).fontSize(14).fontColor(HM_TEXT_SECONDARY)
          } else if (this.loadFailed) {
            this.emptyIcon($r('sys.symbol.exclamationmark_circle'))
            Text($r('app.string.dm_store_error')).fontSize(16).textAlign(TextAlign.Center).fontColor(HM_TEXT)
            Button($r('app.string.dm_retry')).attributeModifier(hmSecondaryButton).padding({ left: 24, right: 24 })
              .onClick(() => this.refresh())
          } else if (this.items.length > 0) {
            this.emptyIcon($r('sys.symbol.magnifyingglass'))
            Text($r('app.string.dm_no_matches')).fontSize(16).textAlign(TextAlign.Center).fontColor(HM_TEXT)
            Text($r('app.string.dm_search_hint')).fontSize(14).textAlign(TextAlign.Center).fontColor(HM_TEXT_SECONDARY)
          } else {
            this.emptyIcon($r('sys.symbol.video'))
            Text($r('app.string.dm_empty')).fontSize(16).fontWeight(FontWeight.Medium).textAlign(TextAlign.Center)
              .fontColor(HM_TEXT)
            Text($r('app.string.home_ui_empty_hint')).fontSize(14).textAlign(TextAlign.Center).fontColor(HM_TEXT_SECONDARY)
          }
        }.width('100%').padding(32)
      }.width('100%').height('100%').align(Alignment.Center)
        .contentEndOffset(this.loadFailed ? FAB_SIZE + FAB_BOTTOM : 0)
    } else {
      List({ space: 12 }) {
        ForEach(this.matches(), (item: DeviceItem) => {
          ListItem() { this.deviceRow(item) }
        }, (item: DeviceItem) => JSON.stringify(item))
      }.width('100%').height('100%').padding({ left: 16, right: 16 }).edgeEffect(EdgeEffect.Spring)
        .contentStartOffset(4).contentEndOffset(FAB_SIZE + FAB_BOTTOM - SERVICE_HEIGHT + 8)
        .onScrollIndex((first: number) => this.onListPosition(first))
        .onScrollStop(() => { this.fabHidden = false; })
    }
  }

  @Builder
  emptyIcon(symbol: Resource) {
    Stack() { this.icon(symbol, 36, HM_BRAND) }.width(88).height(88).borderRadius(44).backgroundColor(HM_BRAND_TINT)
  }

  @Builder
  addChoice(label: Resource, symbol: Resource, available: boolean, action: () => void) {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 12 }) {
        this.icon(symbol, 20, HM_TEXT)
        Text(label).fontSize(16).fontColor(HM_TEXT).layoutWeight(1).maxLines(2)
      }.width('100%').padding({ left: 12, right: 12 }).constraintSize({ minHeight: 48 })
    }.width('100%').height('auto').padding(0).borderRadius(12).backgroundColor(Color.Transparent)
      .enabled(available).accessibilityText(label)
      .onClick(() => { this.adding = false; action(); })
  }

  @Builder
  addChoices() {
    Scroll() {
      Column() {
        this.addChoice($r('app.string.home_ui_add_onvif'), $r('sys.symbol.dot_radiowaves_left_and_right'), true,
          () => { this.open('pages/OnvifScan'); })
        this.addChoice($r('app.string.home_ui_add_ip'), $r('sys.symbol.square_and_pencil'), true,
          () => { this.startEditor('', { name: '', url: '' }); })
        this.addChoice(this.canScan ? $r('app.string.home_ui_scan_qr') : $r('app.string.home_ui_scan_unavailable'),
          $r('sys.symbol.qrcode'), this.canScan, () => { this.scan(); })
      }.width('100%').padding(4)
    }.scrollBar(BarState.Off)
  }

  @Builder
  fab() {
    Button({ type: ButtonType.Circle }) {
      this.icon(this.adding ? $r('sys.symbol.xmark') : $r('sys.symbol.plus'), 24, HM_ON_BRAND)
    }.width(FAB_SIZE).height(FAB_SIZE).padding(0).backgroundColor(HM_BRAND).shadow(ShadowStyle.OUTER_DEFAULT_MD)
      .margin({ right: FAB_RIGHT, bottom: FAB_BOTTOM })
      .accessibilityText(this.adding ? $r('app.string.home_ui_close_add') : $r('app.string.dm_add_device'))
      .onClick(() => { this.adding = !this.adding; })
      .bindPopup(this.adding, { builder: this.addChoices, placement: Placement.TopRight, targetSpace: 12,
        width: Math.max(1, Math.min(240, this.pageWidth - 32)), enableArrow: false, popupColor: HM_POPUP,
        backgroundBlurStyle: BlurStyle.NONE, radius: 20, mask: { color: HM_MASK }, focusable: true, autoCancel: true,
        onStateChange: (event) => { if (!event.isVisible) this.adding = false; } })
  }

  @Builder
  serviceBar() {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 12 }) {
        Stack() { this.icon($r('sys.symbol.camera_fill'), 20, HM_ON_BRAND) }
          .width(40).height(40).borderRadius(20).backgroundColor(HM_BRAND)
        Column({ space: 2 }) {
          Text($r('app.string.home_ui_local_service')).fontSize(16).fontWeight(FontWeight.Medium).fontColor(HM_TEXT)
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          if (this.pageWidth >= 320) {
            Text($r('app.string.home_ui_local_hint')).fontSize(12).fontColor(HM_TEXT_SECONDARY)
              .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
      }.width('100%').padding({ left: 16, right: FAB_RIGHT + FAB_SIZE + 6, top: 8, bottom: 8 })
    }.width('100%').height('auto').constraintSize({ minHeight: SERVICE_HEIGHT }).padding(0)
      .borderRadius({ topLeft: 24, topRight: 24 }).backgroundColor(HM_CARD).shadow(ShadowStyle.OUTER_DEFAULT_XS)
      .accessibilityText($r('app.string.home_ui_local_service')).onClick(() => this.open('pages/Index'))
  }

  build() {
    // Keep the default system/keyboard safe area. The 56vp FAB straddles the top edge of the
    // service bar; only trailing, unlabelled bar space is covered.
    Column() {
      if (this.editing) {
        Scroll() { this.editor() }.width('100%').height('100%').align(Alignment.TopStart)
      } else {
        this.homeToolbar()
        Stack({ alignContent: Alignment.BottomEnd }) {
          Column() {
            Stack() { this.listArea() }.layoutWeight(1).width('100%').clip(true)
            this.serviceBar()
          }.height('100%').width('100%')
          if (!this.fabHidden) { this.fab() }
        }.layoutWeight(1).width('100%')
      }
    }.width('100%').height('100%').backgroundColor(HM_BG).enabled(!this.busy)
      .onAreaChange((_old: Area, area: Area) => {
        this.pageWidth = Number(area.width);
      })
  }
}
