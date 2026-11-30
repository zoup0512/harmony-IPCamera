import { HM_DIVIDER, HM_ROW_MIN_HEIGHT, HM_TEXT, HM_TEXT_SECONDARY, HM_TEXT_TERTIARY } from './HarmonyTheme';

// A HarmonyOS settings row: title on the left, current value and a chevron on the right.
// Place rows inside an `hmCard` column; the hairline separates consecutive rows.
@Component
export struct HmListRow {
  @Prop title: ResourceStr = '';
  @Prop summary: ResourceStr = '';
  @Prop available: boolean = true;
  @Prop showArrow: boolean = true;
  @Prop showDivider: boolean = true;

  build() {
    Column() {
      Row({ space: 8 }) {
        Text(this.title).fontSize(16).fontWeight(FontWeight.Medium).fontColor(HM_TEXT).layoutWeight(1)
        if (this.summary !== '') {
          Text(this.summary).fontSize(14).fontColor(HM_TEXT_SECONDARY).textAlign(TextAlign.End)
            .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis }).constraintSize({ maxWidth: '55%' })
        }
        if (this.showArrow && this.available) {
          SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(16).fontColor([HM_TEXT_TERTIARY])
            .accessibilityLevel('no')
        }
      }.width('100%').constraintSize({ minHeight: HM_ROW_MIN_HEIGHT }).padding({ top: 8, bottom: 8 })
        .opacity(this.available ? 1 : 0.4)
      if (this.showDivider) { Divider().color(HM_DIVIDER).strokeWidth(0.5) }
    }.width('100%')
  }
}
