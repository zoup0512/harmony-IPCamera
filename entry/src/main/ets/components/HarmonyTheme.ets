// HarmonyOS design tokens. Colors resolve per system color mode
// (resources/base = light, resources/dark = dark), so every page follows the system theme.
export const HM_BG: ResourceColor = $r('app.color.hm_bg');
export const HM_CARD: ResourceColor = $r('app.color.hm_card');
export const HM_POPUP: ResourceColor = $r('app.color.hm_popup');
export const HM_TEXT: ResourceColor = $r('app.color.hm_text');
export const HM_TEXT_SECONDARY: ResourceColor = $r('app.color.hm_text_secondary');
export const HM_TEXT_TERTIARY: ResourceColor = $r('app.color.hm_text_tertiary');
export const HM_DIVIDER: ResourceColor = $r('app.color.hm_divider');
export const HM_FILL: ResourceColor = $r('app.color.hm_fill');
export const HM_BRAND: ResourceColor = $r('app.color.hm_brand');
export const HM_BRAND_TINT: ResourceColor = $r('app.color.hm_brand_tint');
export const HM_ON_BRAND: ResourceColor = $r('app.color.hm_on_brand');
export const HM_DANGER: ResourceColor = $r('app.color.hm_danger');
export const HM_DANGER_TINT: ResourceColor = $r('app.color.hm_danger_tint');
export const HM_SUCCESS: ResourceColor = $r('app.color.hm_success');
export const HM_WARNING: ResourceColor = $r('app.color.hm_warning');
export const HM_WARNING_TINT: ResourceColor = $r('app.color.hm_warning_tint');
export const HM_MASK: ResourceColor = $r('app.color.hm_mask');

// Media surfaces (camera preview, live viewer, playback) stay dark in both color modes.
export const HM_MEDIA_BG: string = '#000000';
export const HM_MEDIA_TEXT: string = '#FFFFFF';
export const HM_MEDIA_SECONDARY: string = '#B3FFFFFF';
export const HM_MEDIA_CONTROL: string = '#33FFFFFF';
export const HM_MEDIA_SCRIM: string = '#80000000';
export const HM_MEDIA_PANEL: string = '#CC1C1C1E';
export const HM_MEDIA_BRAND: string = '#317AF7';
export const HM_MEDIA_LIVE: string = '#E84026';
export const HM_MEDIA_OK: string = '#5BC85B';

export const HM_TITLE_BAR_HEIGHT: number = 56;
export const HM_MARGIN: number = 16;
export const HM_CARD_RADIUS: number = 20;
export const HM_ROW_MIN_HEIGHT: number = 56;
export const HM_ICON_BUTTON: number = 40;

// Rounded white (light) / graphite (dark) container used for grouped lists.
class CardStyle implements AttributeModifier<ColumnAttribute> {
  applyNormalAttribute(card: ColumnAttribute): void {
    card.width('100%').backgroundColor(HM_CARD).borderRadius(HM_CARD_RADIUS)
      .padding({ left: 12, right: 12, top: 4, bottom: 4 });
  }
}
export const hmCard = new CardStyle();

// Emphasized capsule: one per screen region, for the main action.
class PrimaryButtonStyle implements AttributeModifier<ButtonAttribute> {
  applyNormalAttribute(button: ButtonAttribute): void {
    button.type(ButtonType.Capsule).fontSize(16).fontWeight(FontWeight.Medium).fontColor(HM_ON_BRAND)
      .backgroundColor(HM_BRAND).constraintSize({ minHeight: 40, maxWidth: '100%' }).labelStyle({ maxLines: 2 });
  }
}
export const hmPrimaryButton = new PrimaryButtonStyle();

// Normal capsule: grey fill, brand label.
class SecondaryButtonStyle implements AttributeModifier<ButtonAttribute> {
  applyNormalAttribute(button: ButtonAttribute): void {
    button.type(ButtonType.Capsule).fontSize(16).fontWeight(FontWeight.Medium).fontColor(HM_BRAND)
      .backgroundColor(HM_FILL).constraintSize({ minHeight: 40, maxWidth: '100%' }).labelStyle({ maxLines: 2 });
  }
}
export const hmSecondaryButton = new SecondaryButtonStyle();

// Destructive capsule: grey fill, warning label.
class DangerButtonStyle implements AttributeModifier<ButtonAttribute> {
  applyNormalAttribute(button: ButtonAttribute): void {
    button.type(ButtonType.Capsule).fontSize(16).fontWeight(FontWeight.Medium).fontColor(HM_DANGER)
      .backgroundColor(HM_FILL).constraintSize({ minHeight: 40, maxWidth: '100%' }).labelStyle({ maxLines: 2 });
  }
}
export const hmDangerButton = new DangerButtonStyle();

class InputStyle implements AttributeModifier<TextInputAttribute> {
  applyNormalAttribute(field: TextInputAttribute): void {
    field.fontSize(16).fontColor(HM_TEXT).placeholderColor(HM_TEXT_TERTIARY).caretColor(HM_BRAND)
      .constraintSize({ minHeight: 40 }).backgroundColor(HM_FILL).borderRadius(20);
  }
}
export const hmInput = new InputStyle();

class SelectStyle implements AttributeModifier<SelectAttribute> {
  applyNormalAttribute(select: SelectAttribute): void {
    select.font({ size: 14 }).fontColor(HM_TEXT_SECONDARY).backgroundColor(Color.Transparent)
      .menuBackgroundColor(HM_POPUP).optionBgColor(HM_POPUP).optionFontColor(HM_TEXT)
      .selectedOptionBgColor(HM_BRAND_TINT).selectedOptionFontColor(HM_BRAND);
  }
}
export const hmSelect = new SelectStyle();

// Group header above a card, as in HarmonyOS Settings.
@Builder
export function HmGroupTitle(title: ResourceStr) {
  Text(title).fontSize(14).fontWeight(FontWeight.Medium).fontColor(HM_TEXT_SECONDARY)
    .width('100%').padding({ left: 12, right: 12, top: 20, bottom: 8 })
}

// Explanatory footnote under a card.
@Builder
export function HmFootnote(text: ResourceStr) {
  Text(text).fontSize(12).fontColor(HM_TEXT_TERTIARY).width('100%').padding({ left: 12, right: 12, top: 8 })
}

// Inline status banner. Errors and warnings use the warning tint; never a modal.
@Builder
export function HmBanner(message: ResourceStr) {
  Row({ space: 8 }) {
    SymbolGlyph($r('sys.symbol.exclamationmark_circle')).fontSize(18).fontColor([HM_WARNING])
      .accessibilityLevel('no')
    Text(message).fontSize(14).fontColor(HM_TEXT).layoutWeight(1)
  }.width('100%').padding(12).borderRadius(16).backgroundColor(HM_WARNING_TINT)
    .alignItems(VerticalAlign.Top)
}
