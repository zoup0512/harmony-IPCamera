import { HM_BG, HM_BRAND, HM_BRAND_TINT, HM_FILL, HM_ICON_BUTTON, HM_POPUP, HM_TEXT, HM_TEXT_SECONDARY,
  HM_TEXT_TERTIARY, HM_TITLE_BAR_HEIGHT, HM_WARNING, HM_WARNING_TINT } from './HarmonyTheme';

@Component
export struct SettingsToolbar {
  title: ResourceStr = '';
  backLabel: Resource = $r('app.string.addon_delivery_back');
  @Prop canGoBack: boolean = true;

  build() {
    Row({ space: 12 }) {
      Button({ type: ButtonType.Circle }) {
        SymbolGlyph($r('sys.symbol.arrow_left')).fontSize(20).fontColor([HM_TEXT])
      }.width(HM_ICON_BUTTON).height(HM_ICON_BUTTON).backgroundColor(HM_FILL).accessibilityText(this.backLabel)
        .enabled(this.canGoBack).opacity(this.canGoBack ? 1 : 0.4)
        .onClick(() => { this.getUIContext().getRouter().back(); })
      Text(this.title).layoutWeight(1).fontSize(20).fontWeight(FontWeight.Bold).fontColor(HM_TEXT)
        .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
    }.width('100%').height(HM_TITLE_BAR_HEIGHT).padding({ left: 16, right: 16 }).backgroundColor(HM_BG)
  }
}

@Builder
export function SettingsWarning(message: ResourceStr) {
  Row({ space: 8 }) {
    SymbolGlyph($r('sys.symbol.exclamationmark_circle')).fontSize(18).fontColor([HM_WARNING]).accessibilityLevel('no')
    Text(message).fontSize(14).fontWeight(FontWeight.Medium).fontColor(HM_TEXT).layoutWeight(1)
  }.width('100%').padding(12).borderRadius(16).backgroundColor(HM_WARNING_TINT).alignItems(VerticalAlign.Top)
}

@Builder
export function SettingsSection(title: ResourceStr) {
  Text(title).fontSize(14).fontWeight(FontWeight.Medium).fontColor(HM_TEXT_SECONDARY)
    .width('100%').padding({ left: 12, top: 12 })
}

class FieldStyle implements AttributeModifier<TextInputAttribute> {
  applyNormalAttribute(field: TextInputAttribute): void {
    field.fontSize(16).fontColor(HM_TEXT).placeholderColor(HM_TEXT_TERTIARY).caretColor(HM_BRAND)
      .height(48).backgroundColor(HM_FILL).borderRadius(24);
  }
}
export const settingsField = new FieldStyle();

class ActionStyle implements AttributeModifier<ButtonAttribute> {
  applyNormalAttribute(button: ButtonAttribute): void {
    button.type(ButtonType.Capsule).fontSize(16).fontWeight(FontWeight.Medium).fontColor(HM_BRAND)
      .backgroundColor(HM_FILL).constraintSize({ minHeight: 40, maxWidth: '100%' }).labelStyle({ maxLines: 2 });
  }
}
export const settingsAction = new ActionStyle();

class SelectStyle implements AttributeModifier<SelectAttribute> {
  applyNormalAttribute(select: SelectAttribute): void {
    select.font({ size: 16 }).fontColor(HM_TEXT).backgroundColor(HM_FILL).width('100%').borderRadius(24)
      .menuBackgroundColor(HM_POPUP).optionBgColor(HM_POPUP).optionFontColor(HM_TEXT)
      .selectedOptionBgColor(HM_BRAND_TINT).selectedOptionFontColor(HM_BRAND);
  }
}
export const settingsSelect = new SelectStyle();
