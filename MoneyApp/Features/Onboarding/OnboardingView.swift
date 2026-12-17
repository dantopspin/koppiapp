import SwiftUI

/// First run: the showcase, then setup.
struct OnboardingView: View {
    let done: () -> Void

    @State private var settingUp = false

    var body: some View {
        if settingUp {
            SetupView(done: done)
                .transition(.opacity)
        } else {
            ShowcaseView {
                withAnimation(.easeInOut(duration: 0.25)) { settingUp = true }
            }
            .transition(.opacity)
        }
    }
}
