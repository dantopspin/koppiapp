import SwiftUI

/// A date in a form, with the calendar popping up from it. Apple's compact
/// picker ignores our colour in its pop-up, so this shows the inline one,
/// which takes it.
struct DateRow: View {
    let title: LocalizedStringKey
    @Binding var date: Date
    let range: ClosedRange<Date>
    @State private var picking = false

    init(_ title: LocalizedStringKey, selection: Binding<Date>, in range: ClosedRange<Date>) {
        self.title = title
        _date = selection
        self.range = range
    }

    init(_ title: LocalizedStringKey, selection: Binding<Date>, in range: PartialRangeFrom<Date>) {
        self.init(title, selection: selection, in: range.lowerBound...Date.distantFuture)
    }

    var body: some View {
        LabeledContent(title) {
            Button {
                // The keyboard would cover half the calendar.
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                                to: nil, from: nil, for: nil)
                picking = true
            } label: {
                Text(date, format: .dateTime.day().month(.abbreviated).year())
                    .foregroundStyle(picking ? KoppiColor.accent : KoppiColor.ink)
            }
            .buttonStyle(.bordered)
            .tint(.gray)
            .popover(isPresented: $picking) {
                DatePicker(title, selection: $date, in: range, displayedComponents: .date)
                    .datePickerStyle(.graphical)
                    .labelsHidden()
                    .tint(KoppiColor.violet)
                    .frame(width: 320)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(Space.s)
                    .presentationCompactAdaptation(.popover)
            }
        }
    }
}
