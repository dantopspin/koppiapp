import SwiftUI
import UIKit

enum Appearance: String, CaseIterable, Identifiable {
    case system, light, dark

    static let key = "appearance"
    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    var scheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

enum Haptics {
    static let key = "haptics"
}

extension View {
    /// `sensoryFeedback` that stays quiet when Haptics is off in Settings.
    func haptic<T: Equatable>(_ feedback: SensoryFeedback, trigger: T) -> some View {
        sensoryFeedback(trigger: trigger) { _, _ in
            UserDefaults.standard.object(forKey: Haptics.key) as? Bool ?? true ? feedback : nil
        }
    }
}

/// The lock sits in its own window, so it also covers any sheet that was open.
@MainActor
enum LockCover {
    private static var window: UIWindow?

    static func show(_ locked: Bool) {
        guard locked else {
            window?.isHidden = true
            window = nil
            return
        }
        guard window == nil,
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        let cover = UIWindow(windowScene: scene)
        cover.windowLevel = .alert + 1
        cover.rootViewController = UIHostingController(rootView: LockScreen())
        cover.makeKeyAndVisible()
        // Drawn before iOS takes its picture of the app.
        cover.layoutIfNeeded()
        window = cover
    }
}

private struct LockScreen: View {
    var body: some View {
        VStack(spacing: Space.l) {
            Image(systemName: "lock.fill")
                .font(.system(size: 40))
                .foregroundStyle(KoppiColor.accent)
            Text("Koppi is locked").font(.medeo(22, weight: .semibold, relativeTo: .title2))
            if let failure = AppLock.shared.failure {
                Text(failure.message)
                    .font(.medeo(15, relativeTo: .subheadline))
                    .foregroundStyle(KoppiColor.secondary)
                    .multilineTextAlignment(.center)
            }
            Button("Unlock") { Task { await AppLock.shared.unlock() } }
                .buttonStyle(.borderedProminent)
                .tint(KoppiColor.violet)
                .disabled(AppLock.shared.isBusy)
        }
        .padding(Space.xxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(KoppiColor.background)
        .foregroundStyle(KoppiColor.ink)
    }
}
