import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { BusinessError } from '@kit.BasicServicesKit';
import { curves } from '@kit.ArkUI';
import { scanBarcode, scanCore } from '@kit.ScanKit';
import { DeviceDraft, DeviceItem, deleteDevice, fitsDeviceStore, listDevices, publicEndpoint, readDevice,
  readDeviceQr, saveDevice } from '../util/DeviceStore';

import { HM_BG, HM_BRAND, HM_BRAND_TINT, HM_CARD, HM_FILL, HM_ICON_BUTTON, HM_ON_BRAND, HM_POPUP,
  HM_TEXT, HM_TEXT_SECONDARY, HM_TEXT_TERTIARY, HM_TITLE_BAR_HEIGHT, hmCard, hmInput, hmPrimaryButton,
  hmSecondaryButton } from '../components/HarmonyTheme';

// A process launch preference, not an on-resume or every-navigation preference.
let checkedAutoStart = false;
const FAB_SIZE = 56;
const FAB_MARGIN = 16;
const ADD_CHOICE_SIZE = 40;
const ADD_CHOICE_GAP = 14;
const ADD_CHOICE_PADDING = 4;
const ADD_CHOICE_COUNT = 3;
const ADD_CHOICE_STAGGER = 50;
const ADD_CHOICE_DURATION = 200;
const ADD_ROTATION_DURATION = 300;
const ADD_CHOICES_HEIGHT = ADD_CHOICE_COUNT * ADD_CHOICE_SIZE + (ADD_CHOICE_COUNT - 1) * ADD_CHOICE_GAP +
  2 * ADD_CHOICE_PADDING;
const ADD_CHOICES_BOTTOM = FAB_MARGIN + FAB_SIZE + ADD_CHOICE_GAP - ADD_CHOICE_PADDING;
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
  @State homeHeight: number = 360;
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

  // FloatingActionMenu opens from the main button upward and closes from the top down.
  addChoiceDelay(index: number, opening: boolean): number {
    return (opening ? ADD_CHOICE_COUNT - index : index) * ADD_CHOICE_STAGGER;
  }

  chooseAddAction(action: () => void): void {
    if (!this.adding) return;
    this.adding = false;
    action();
  }

  addLabelTransition(index: number): TransitionEffect {
    const openDelay = this.addChoiceDelay(index, true);
    const closeDelay = this.addChoiceDelay(index, false);
    // Match the separate slide and fade timings in Android's fab_slide_*_right animations.
    const overshoot = curves.cubicBezierCurve(1 / 3, 5 / 3, 2 / 3, 1);
    const accelerate = curves.customCurve((time: number) => Math.pow(time, 5));
    return TransitionEffect.asymmetric(
      TransitionEffect.translate({ x: this.pageWidth * 0.15 })
        .animation({ duration: ADD_CHOICE_DURATION, delay: openDelay, curve: overshoot })
        .combine(TransitionEffect.opacity(0).animation({ duration: 300, delay: openDelay, curve: overshoot })),
      TransitionEffect.translate({ x: this.pageWidth * 0.30 })
        .animation({ duration: ADD_CHOICE_DURATION, delay: closeDelay, curve: accelerate })
        .combine(TransitionEffect.opacity(0).animation({ duration: 150, delay: closeDelay, curve: accelerate }))
    );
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
        .contentEndOffset(this.loadFailed ? FAB_SIZE + FAB_MARGIN : 0)
    } else {
      List({ space: 12 }) {
        ForEach(this.matches(), (item: DeviceItem) => {
          ListItem() { this.deviceRow(item) }
        }, (item: DeviceItem) => JSON.stringify(item))
      }.width('100%').height('100%').padding({ left: 16, right: 16 }).edgeEffect(EdgeEffect.Spring)
        .contentStartOffset(4).contentEndOffset(FAB_SIZE + FAB_MARGIN + 8)
        .onScrollIndex((first: number) => this.onListPosition(first))
        .onScrollStop(() => { this.fabHidden = false; })
    }
  }

  @Builder
  emptyIcon(symbol: Resource) {
    Stack() { this.icon(symbol, 36, HM_BRAND) }.width(88).height(88).borderRadius(44).backgroundColor(HM_BRAND_TINT)
  }

  @Builder
  addChoice(index: number, label: Resource, symbol: Resource, available: boolean, action: () => void) {
    Row({ space: 10 }) {
      if (this.adding) {
        Text(label).fontSize(14).fontColor(HM_TEXT).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
          .padding({ left: 8, right: 8, top: 4, bottom: 4 }).borderRadius(4).backgroundColor(HM_POPUP)
          .flexShrink(1).enabled(available).accessibilityLevel('no')
          .onClick(() => this.chooseAddAction(action)).transition(this.addLabelTransition(index))
      }
      Button({ type: ButtonType.Circle }) { this.icon(symbol, 20, HM_ON_BRAND) }
        .width(ADD_CHOICE_SIZE).height(ADD_CHOICE_SIZE).padding(0).flexShrink(0)
        .backgroundColor(HM_BRAND).shadow(ShadowStyle.OUTER_DEFAULT_XS)
        .enabled(available).focusable(this.adding && available).accessibilityText(label)
        .onClick(() => this.chooseAddAction(action))
        .scale({ x: this.adding ? 1 : 0, y: this.adding ? 1 : 0 })
        .animation({ duration: ADD_CHOICE_DURATION, delay: this.addChoiceDelay(index, this.adding),
          curve: this.adding ? curves.cubicBezierCurve(1 / 3, 5 / 3, 2 / 3, 1) :
            curves.customCurve((time: number) => Math.pow(time, 5)) })
    }.width('100%').height(ADD_CHOICE_SIZE).justifyContent(FlexAlign.End)
  }

  @Builder
  addDismissArea() {
    Column().width('100%').height('100%').backgroundColor(Color.Transparent).accessibilityLevel('no')
      .onClick(() => { this.adding = false; })
  }

  @Builder
  addChoices() {
    Scroll() {
      Stack() {
        if (this.adding) { this.addDismissArea() }
        Column({ space: ADD_CHOICE_GAP }) {
          this.addChoice(0, $r('app.string.home_ui_add_onvif'), $r('sys.symbol.dot_radiowaves_left_and_right'), true,
            () => { this.open('pages/OnvifScan'); })
          this.addChoice(1, $r('app.string.home_ui_add_ip'), $r('sys.symbol.square_and_pencil'), true,
            () => { this.startEditor('', { name: '', url: '' }); })
          this.addChoice(2, this.canScan ? $r('app.string.home_ui_scan_qr') : $r('app.string.home_ui_scan_unavailable'),
            $r('sys.symbol.qrcode'), this.canScan, () => { this.scan(); })
        }.width('100%').padding(ADD_CHOICE_PADDING)
      }.width('100%').height(ADD_CHOICES_HEIGHT)
    }.width(Math.max(1, Math.min(320, this.pageWidth - 2 * FAB_MARGIN)))
      .height(Math.max(0, Math.min(ADD_CHOICES_HEIGHT, this.homeHeight - ADD_CHOICES_BOTTOM)))
      .margin({ right: FAB_MARGIN + (FAB_SIZE - ADD_CHOICE_SIZE) / 2 - ADD_CHOICE_PADDING,
        bottom: ADD_CHOICES_BOTTOM })
      .scrollBar(BarState.Off)
      .hitTestBehavior(this.adding ? HitTestMode.Default : HitTestMode.BLOCK_DESCENDANTS)
      .accessibilityLevel(this.adding ? 'auto' : 'no-hide-descendants')
  }

  @Builder
  fab() {
    Button({ type: ButtonType.Circle }) {
      SymbolGlyph($r('sys.symbol.plus')).fontSize('24vp').fontColor([HM_ON_BRAND]).accessibilityLevel('no')
        .rotate({ z: 1, angle: this.adding ? -135 : 0 })
        .animation({ duration: ADD_ROTATION_DURATION, curve: this.adding ?
          curves.cubicBezierCurve(1 / 3, 5 / 3, 2 / 3, 1) : curves.cubicBezierCurve(1 / 3, 0, 2 / 3, -2 / 3) })
    }.width(FAB_SIZE).height(FAB_SIZE).padding(0).backgroundColor(HM_BRAND).shadow(ShadowStyle.OUTER_DEFAULT_MD)
      .margin({ right: FAB_MARGIN, bottom: FAB_MARGIN })
      .accessibilityText(this.adding ? $r('app.string.home_ui_close_add') : $r('app.string.dm_add_device'))
      .onClick(() => { this.adding = !this.adding; })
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
      }.width('100%').padding({ left: 16, right: 16, top: 8, bottom: 8 })
    }.width('100%').height('auto').constraintSize({ minHeight: SERVICE_HEIGHT }).padding(0)
      .borderRadius({ topLeft: 24, topRight: 24 }).backgroundColor(HM_CARD).shadow(ShadowStyle.OUTER_DEFAULT_XS)
      .accessibilityText($r('app.string.home_ui_local_service')).accessibilityLevel(this.adding ? 'no' : 'auto')
      .onClick(() => {
        if (this.adding) {
          this.adding = false;
        } else {
          this.open('pages/Index');
        }
      })
  }

  build() {
    Column() {
      if (this.editing) {
        Scroll() { this.editor() }.width('100%').height('100%').align(Alignment.TopStart)
      } else {
        Stack({ alignContent: Alignment.BottomEnd }) {
          Column() {
            this.homeToolbar()
            Stack() { this.listArea() }.layoutWeight(1).width('100%')
          }.width('100%').height('100%').accessibilityLevel(this.adding ? 'no-hide-descendants' : 'auto')
          if (this.adding) { this.addDismissArea() }
          if (!this.fabHidden) {
            this.addChoices()
            this.fab()
          }
        }.layoutWeight(1).width('100%').clip(true)
          .onAreaChange((_old: Area, area: Area) => { this.homeHeight = Number(area.height); })
        this.serviceBar()
      }
    }.width('100%').height('100%').backgroundColor(HM_BG).enabled(!this.busy)
      .onAreaChange((_old: Area, area: Area) => {
        this.pageWidth = Number(area.width);
      })
  }
}
