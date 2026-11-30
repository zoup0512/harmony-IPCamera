import { HM_BG, HM_BRAND, HM_BRAND_TINT, HM_FILL, HM_ICON_BUTTON, HM_TEXT, HM_TITLE_BAR_HEIGHT } from './HarmonyTheme';

// HarmonyOS title bar icon: a 40vp circle with a light fill behind a 20vp symbol.
@Component
export struct MgrIcon {
  @Prop icon: Resource = $r('sys.symbol.arrow_left');
  @Prop label: Resource = $r('app.string.mgr_ui_options');
  @Prop enabledAction: boolean = true;
  action: () => void = () => {};
  build() {
    Button({ type: ButtonType.Circle }) {
      SymbolGlyph(this.icon).fontSize(20).fontColor([HM_TEXT])
    }.width(HM_ICON_BUTTON).height(HM_ICON_BUTTON).backgroundColor(HM_FILL).enabled(this.enabledAction)
    .opacity(this.enabledAction ? 1 : 0.4).accessibilityText(this.label).onClick(this.action)
  }
}

// Bind the menu to the focusable button itself, not to a wrapping row.
@Component
export struct MgrMore {
  @Prop enabledAction: boolean = true;
  @BuilderParam items: () => void;
  build() {
    Button({ type: ButtonType.Circle }) {
      SymbolGlyph($r('sys.symbol.dot_grid_2x2')).fontSize(20).fontColor([HM_TEXT])
    }.width(HM_ICON_BUTTON).height(HM_ICON_BUTTON).backgroundColor(HM_FILL).enabled(this.enabledAction)
      .opacity(this.enabledAction ? 1 : 0.4).accessibilityText($r('app.string.mgr_ui_options')).bindMenu(this.items)
  }
}

@Component
export struct MgrAction {
  @Prop label: Resource = $r('app.string.mgr_ui_options');
  @Prop enabledAction: boolean = true;
  action: () => void = () => {};
  build() {
    Button(this.label, { type: ButtonType.Capsule }).constraintSize({ minHeight: HM_ICON_BUTTON })
      .fontSize(14).fontWeight(FontWeight.Medium).fontColor(HM_BRAND).backgroundColor(HM_FILL)
      .padding({ left: 12, right: 12 }).enabled(this.enabledAction).onClick(this.action)
  }
}

@Component
export struct MgrToolbar {
  @Prop title: ResourceStr = '';
  @BuilderParam actions: () => void = this.noActions;
  @Builder noActions() {}
  build() {
    Row({ space: 8 }) {
      MgrIcon({ label: $r('app.string.mgr_ui_back'), action: () => this.getUIContext().getRouter().back() })
      Text(this.title).layoutWeight(1).fontColor(HM_TEXT).fontSize(20).fontWeight(FontWeight.Bold)
        .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).margin({ left: 4 })
      this.actions()
    }.width('100%').height(HM_TITLE_BAR_HEIGHT).padding({ left: 16, right: 16 }).backgroundColor(HM_BG)
  }
}

// The scanner has no fractional completion: animate a segment, not a percentage.
@Component
export struct MgrScanProgress {
  @State moving: boolean = false;
  build() {
    Stack() {
      Row().width('33%').height(3).borderRadius(1.5).backgroundColor(HM_BRAND)
        .position({ x: this.moving ? '100%' : '-33%', y: 0 })
    }.width('100%').height(3).clip(true).backgroundColor(HM_BRAND_TINT)
      .accessibilityText($r('app.string.scan_scanning'))
      .onAppear(() => {
        this.getUIContext().animateTo({ duration: 1100, curve: Curve.Linear, iterations: -1 }, () => { this.moving = true; });
      })
  }
}
