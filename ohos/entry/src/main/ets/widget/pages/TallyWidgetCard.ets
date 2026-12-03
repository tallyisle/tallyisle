let storage: LocalStorage = new LocalStorage();

class CardActionParams {
  card_action: string = '';

  constructor(cardAction: string) {
    this.card_action = cardAction;
  }
}

class CardRouterAction {
  action: string = 'router';
  abilityName: string = 'EntryAbility';
  params: CardActionParams;

  constructor(cardAction: string) {
    this.params = new CardActionParams(cardAction);
  }
}

@Entry(storage)
@Component
struct TallyWidgetCard {
  @LocalStorageProp('kind') kind: string = 'quick_add';
  @LocalStorageProp('hasData') hasData: boolean = false;
  @LocalStorageProp('bookName') bookName: string = '';
  @LocalStorageProp('periodLabel') periodLabel: string = '';
  @LocalStorageProp('currencySymbol') currencySymbol: string = '';
  @LocalStorageProp('expenseFormatted') expenseFormatted: string = '';
  @LocalStorageProp('incomeFormatted') incomeFormatted: string = '';
  @LocalStorageProp('balanceFormatted') balanceFormatted: string = '';
  @LocalStorageProp('todayExpenseFormatted') todayExpenseFormatted: string = '';
  @LocalStorageProp('budgetRemainingFormatted') budgetRemainingFormatted: string = '';
  @LocalStorageProp('pendingDraftCount') pendingDraftCount: number = 0;

  private post(cardAction: string): void {
    postCardAction(this, new CardRouterAction(cardAction));
  }

  private headerTitle(): string {
    if (this.bookName.length > 0 && this.periodLabel.length > 0) {
      return this.bookName + ' · ' + this.periodLabel;
    }
    return this.periodLabel.length > 0 ? this.periodLabel : this.bookName;
  }

  private formatMoney(raw: string): string {
    if (raw.length === 0) {
      return '--';
    }
    if (raw === '****') {
      return '****';
    }
    const sym: string = this.currencySymbol.length > 0 ? this.currencySymbol : '¥';
    if (raw.startsWith('-')) {
      return '-' + sym + raw.substring(1);
    }
    return sym + raw;
  }

  @Builder
  ActionPill(label: Resource, cardAction: string) {
    Text(label)
      .fontSize('11vp')
      .fontColor($r('app.color.widget_primary'))
      .fontWeight(FontWeight.Medium)
      .maxLines(1)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
      .padding({ left: 8, right: 8, top: 3, bottom: 3 })
      .backgroundColor($r('app.color.widget_pill_bg'))
      .borderRadius(12)
      .onClick((): void => {
        this.post(cardAction);
      })
  }

  @Builder
  QuickAddLayout() {
    Column() {
      Text($r('app.string.widget_add_record'))
        .fontSize('14vp')
        .fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.widget_primary'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .padding({ left: 16, right: 16, top: 8, bottom: 8 })
        .backgroundColor($r('app.color.widget_pill_bg'))
        .borderRadius(20)
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .onClick((): void => {
      this.post('new_record');
    })
  }

  @Builder
  MonthSummaryLayout() {
    Column() {
      Row() {
        Row() {
          if (this.headerTitle().length > 0) {
            Text(this.headerTitle())
              .fontSize('11vp')
              .fontColor($r('app.color.widget_text_subtle'))
              .maxLines(1)
              .layoutWeight(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          } else {
            Text($r('app.string.EntryAbility_label'))
              .fontSize('11vp')
              .fontColor($r('app.color.widget_text_subtle'))
              .maxLines(1)
              .layoutWeight(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }
        .layoutWeight(1)
        .constraintSize({ minHeight: 22 })
        .alignItems(VerticalAlign.Center)
        .padding({ right: 4, top: 2, bottom: 2 })
        .onClick((): void => {
          this.post('home');
        })
        this.ActionPill($r('app.string.widget_add_record'), 'new_record')
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Column() {
        if (this.hasData) {
          Column() {
            Text($r('app.string.widget_expense'))
              .fontSize('11vp')
              .fontColor($r('app.color.widget_text_subtle'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(this.formatMoney(this.expenseFormatted))
              .fontSize('17vp')
              .fontWeight(FontWeight.Bold)
              .fontColor($r('app.color.widget_expense'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          Column({ space: 2 }) {
            Row() {
              Text($r('app.string.widget_income'))
                .fontSize('11vp')
                .fontColor($r('app.color.widget_text_subtle'))
                .maxLines(1)
                .constraintSize({ maxWidth: '50%' })
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .margin({ right: 4 })
              Text(this.formatMoney(this.incomeFormatted))
                .fontSize('11vp')
                .fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.widget_income'))
                .layoutWeight(1)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)

            if (this.budgetRemainingFormatted.length > 0) {
              Row() {
                Text($r('app.string.widget_budget_remaining'))
                  .fontSize('11vp')
                  .fontColor($r('app.color.widget_text_subtle'))
                  .maxLines(1)
                  .constraintSize({ maxWidth: '50%' })
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .margin({ right: 4 })
                Text(this.formatMoney(this.budgetRemainingFormatted))
                  .fontSize('11vp')
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('app.color.widget_text_primary'))
                  .layoutWeight(1)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
              .width('100%')
              .alignItems(VerticalAlign.Center)
            } else {
              Row() {
                Text($r('app.string.widget_balance'))
                  .fontSize('11vp')
                  .fontColor($r('app.color.widget_text_subtle'))
                  .maxLines(1)
                  .constraintSize({ maxWidth: '50%' })
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .margin({ right: 4 })
                Text(this.formatMoney(this.balanceFormatted))
                  .fontSize('11vp')
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('app.color.widget_text_primary'))
                  .layoutWeight(1)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
              .width('100%')
              .alignItems(VerticalAlign.Center)
            }
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
        } else {
          Text($r('app.string.widget_no_data'))
            .fontSize('12vp')
            .fontColor($r('app.color.widget_text_subtle'))
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }
      .width('100%')
      .layoutWeight(1)
      .padding({ top: 4 })
      .alignItems(HorizontalAlign.Start)
      .justifyContent(this.hasData ? FlexAlign.SpaceBetween : FlexAlign.Center)
      .onClick((): void => {
        this.post('home');
      })
    }
    .width('100%')
    .height('100%')
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  MonthBarLayout() {
    Column() {
      Row() {
        Row() {
          if (this.headerTitle().length > 0) {
            Text(this.headerTitle())
              .fontSize('12vp')
              .fontColor($r('app.color.widget_text_subtle'))
              .maxLines(1)
              .layoutWeight(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          } else {
            Text($r('app.string.EntryAbility_label'))
              .fontSize('12vp')
              .fontColor($r('app.color.widget_text_subtle'))
              .maxLines(1)
              .layoutWeight(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }
        .layoutWeight(1)
        .constraintSize({ minHeight: 22 })
        .alignItems(VerticalAlign.Center)
        .padding({ right: 6, top: 2, bottom: 2 })
        .onClick((): void => {
          this.post('home');
        })
        this.ActionPill($r('app.string.widget_add_record'), 'new_record')
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Column() {
        if (this.hasData) {
          Row() {
            Column() {
              Text($r('app.string.widget_expense'))
                .fontSize('11vp')
                .fontColor($r('app.color.widget_text_subtle'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              Text(this.formatMoney(this.expenseFormatted))
                .fontSize('15vp')
                .fontWeight(FontWeight.Bold)
                .fontColor($r('app.color.widget_expense'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)
            Column() {
              Text($r('app.string.widget_income'))
                .fontSize('11vp')
                .fontColor($r('app.color.widget_text_subtle'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              Text(this.formatMoney(this.incomeFormatted))
                .fontSize('15vp')
                .fontWeight(FontWeight.Bold)
                .fontColor($r('app.color.widget_income'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)
            Column() {
              Text($r('app.string.widget_today_expense'))
                .fontSize('11vp')
                .fontColor($r('app.color.widget_text_subtle'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              Text(this.formatMoney(this.todayExpenseFormatted))
                .fontSize('15vp')
                .fontWeight(FontWeight.Bold)
                .fontColor($r('app.color.widget_text_primary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)
          }
          .width('100%')
        } else {
          Text($r('app.string.widget_no_data'))
            .fontSize('12vp')
            .fontColor($r('app.color.widget_text_subtle'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }
      .width('100%')
      .layoutWeight(1)
      .padding({ top: 4 })
      .alignItems(HorizontalAlign.Start)
      .justifyContent(FlexAlign.Center)
      .onClick((): void => {
        this.post('home');
      })
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  SmartQuickLayout() {
    Column({ space: 5 }) {
      Row() {
        Text($r('app.string.widget_smart_title'))
          .fontSize('13vp')
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.widget_text_primary'))
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .padding({ right: 4, top: 2, bottom: 2 })
          .onClick((): void => {
            this.post('home');
          })
        if (this.pendingDraftCount > 0) {
          Text($r('app.string.widget_pending_count', this.pendingDraftCount))
            .fontSize('10vp')
            .fontColor(Color.White)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .padding({ left: 6, right: 6, top: 2, bottom: 2 })
            .backgroundColor($r('app.color.widget_expense'))
            .borderRadius(10)
            .onClick((): void => {
              this.post('drafts');
            })
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      this.ActionPill($r('app.string.widget_add_record'), 'new_record')
      this.ActionPill($r('app.string.widget_smart_bill'), 'smart_bill')
      this.ActionPill($r('app.string.widget_ocr_bill'), 'ocr_bill')
    }
    .width('100%')
    .height('100%')
    .alignItems(HorizontalAlign.Start)
    .justifyContent(FlexAlign.Center)
  }

  build() {
    Column() {
      if (this.kind === 'month_summary') {
        this.MonthSummaryLayout()
      } else if (this.kind === 'month_bar') {
        this.MonthBarLayout()
      } else if (this.kind === 'smart_quick') {
        this.SmartQuickLayout()
      } else {
        this.QuickAddLayout()
      }
    }
    .width('100%')
    .height('100%')
    .padding(10)
    .backgroundColor($r('app.color.widget_card_bg'))
  }
}
