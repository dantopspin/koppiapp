# Koppi — Tuesday UX Testing Playbook

Copy-paste-ready QA playbook for the destination Xcode app target (iOS 18.0+, EN & RU).
Use this alongside the 390+ unit/property/journey tests in `MoneyAppTests/`.

---

## 1. Maestro YAML Flow Drafts (`.maestro/`)

Save each flow under `.maestro/` and run via `maestro test .maestro/` against a booted iOS Simulator (`com.dantopspin.moneyapp`).

### 1a. First-Launch Onboarding (`.maestro/01_onboarding.yaml`)
```yaml
appId: com.dantopspin.moneyapp
---
- launchApp:
    clearState: true
- assertVisible: "Koppi"
- tapOn:
    text: "Get started|Start|Continue"
- inputText: "2000"
- tapOn:
    text: "Continue|Next|Done"
- assertVisible:
    text: "Today|To spend"
- assertVisible:
    text: "Plan"
- assertVisible:
    text: "History"
```

### 1b. Quick-Add Expense & Verify Today Updates (`.maestro/02_quick_add.yaml`)
```yaml
appId: com.dantopspin.moneyapp
---
- launchApp
- tapOn:
    text: "Type|Add"
- tapOn: "6"
- tapOn: "."
- tapOn: "5"
- tapOn: "0"
- tapOn:
    text: "Eating out|Coffee|Groceries"
- tapOn:
    text: "Save|Add|Done"
- assertVisible:
    text: "6.50|6,50"
- tapOn: "History"
- assertVisible:
    text: "6.50|6,50"
```

### 1c. Pay a Recurring Bill & Check History / Charts (`.maestro/03_pay_bill_and_charts.yaml`)
```yaml
appId: com.dantopspin.moneyapp
---
- launchApp
- tapOn: "Plan"
- tapOn:
    text: "Mark paid|Pay"
- tapOn:
    text: "Confirm|Mark paid"
- tapOn: "History"
- assertVisible:
    text: "Paid|Bill"
- tapOn: "Plan"
- assertVisible:
    text: "Spent|Reserved|Available"
```

### 1d. Switch Personal ↔ Family Space & Manage Members (`.maestro/04_family_space.yaml`)
```yaml
appId: com.dantopspin.moneyapp
---
- launchApp
- tapOn:
    id: "settings-button"
- tapOn: "Family"
- assertVisible:
    text: "Family spaces|Family membership"
- tapOn:
    text: "Create Family space|Refresh Family spaces"
- assertVisible:
    text: "Confirm Family action|Your Family space|No Family spaces yet"
- tapOn:
    text: "Cancel"
    optional: true
```

### 1e. Export Personal PDF Report (`.maestro/05_export_pdf.yaml`)
```yaml
appId: com.dantopspin.moneyapp
---
- launchApp
- tapOn:
    id: "settings-button"
- tapOn:
    text: "Import & Export|Export"
- assertVisible: "PDF financial report"
- tapOn: "Include transaction notes"
- tapOn: "Export PDF report"
- assertVisible:
    text: "Koppi financial report|Save to Files|Copy"
```

---

## 2. Plain-English User Goals for `awizemann/harness` (Unscripted AI User Testing)

Run these unscripted goals on iOS Simulator to catch navigation confusion, ambiguous copy, and tap-target friction in both **English (`en`)** and **Russian (`ru`)**:

### English (`en`) Goals
1. **First-time setup & daily check:** *"You just downloaded Koppi. Set a $2,000 monthly budget, log a $6.50 coffee, and figure out how much you can safely spend today."*
2. **Early bill payment confidence:** *"Add a $60 monthly Internet bill due at the end of the month, pay it early today, and check whether your daily safe-to-spend number dropped twice or stayed accurate."*
3. **Travel & multi-currency:** *"Add a EUR travel card, log a €30 dinner, and check History and Charts to see how it appears in your main currency."*
4. **Mistake recovery:** *"Log a $99 expense by mistake, edit its amount to $19, then delete it completely and verify your Today balance recovered."*
5. **Privacy & export:** *"Hide all financial amounts using the privacy eye, then open Settings and export a Personal PDF report for this month without transaction notes."*

### Russian (`ru`) Goals
6. **Настройка и первый расход:** *"Ты только что установил Koppi. Задай месячный бюджет, добавь трату на кофе и найди, сколько можно безопасно потратить сегодня."*
7. **Семейный доступ и приглашения:** *"Открой Настройки → Семья, проверь статус семейной подписки, посмотри список семейных пространств и проверь, что создание семейного пространства не копирует личные записи."*
8. **Проверка перерасхода и отложенной суммы:** *"Отложи часть бюджета на Плане, затем добавь крупную трату, превышающую дневной лимит, и проверь, понятно ли приложение объясняет оставшийся бюджет."*

---

## 3. Visual Snapshot Matrix Checklist (`swift-snapshot-testing`)

Capture deterministic SwiftUI snapshots across **2 Appearance × 2 Locales × 2 Dynamic Type = 8 variants per screen** (fixed `Date`, fixed `Calendar(identifier: .gregorian)`, fixed `MoneySnapshot` fixture, privacy eye both visible and hidden where relevant):

| # | Screen / Component | Light / Dark | EN / RU | Default / AX-XXL | Key Visual Checks |
|---|---|---|---|---|---|
| 1 | **Today** (active budget + 3-card stack + To spend case) | Light, Dark | EN, RU | Default, AX-XXL | No amount truncation (rule 17), violet primary only on case/icons (rules 3, 7), card count right-aligned. |
| 2 | **Today** (overspent state + privacy eye hidden) | Light, Dark | EN, RU | Default, AX-XXL | Calm negative indicator, zero amounts leaked when privacy eye is hidden (rule 24). |
| 3 | **Add Payment** (custom amount keypad + expression `12 + 4`) | Light, Dark | EN, RU | Default, AX-XXL | Keypad fits thumb reach with zero clipping; error state (`÷ 0`) clear. |
| 4 | **Plan** (`BudgetAllocationBar` + payday card + bills + set-aside) | Light, Dark | EN, RU | Default, AX-XXL | `ViewThatFits` switches HStack → VStack cleanly at AX-XXL; `Over budget` visible without clipping. |
| 5 | **History** (day sections + search + multi-currency rows) | Light, Dark | EN, RU | Default, AX-XXL | Currency shown only when differing from main (rule 20); clean dividers. |
| 6 | **Charts** (category slices + biggest payment + empty state) | Light, Dark | EN, RU | Default, AX-XXL | Stable slice order; Russian labels don't collide at AX-XXL. |
| 7 | **Family Management** (`FamilyManagementView` + `FamilyBillingSection`) | Light, Dark | EN, RU | Default, AX-XXL | `ContentUnavailableView` states, `.borderless` invitation buttons, `.unresolved` hides paywall & "Stop sharing", `Shared via Apple Family` hides Manage button. |
| 8 | **Personal PDF Export** (`PersonalPDFReportSection` + rendered PDF page 1) | Light, Dark | EN, RU | Default, AX-XXL | Native `ShareLink` row, Cyrillic/Unicode rendering, right-aligned columns, zero clipped lines. |
