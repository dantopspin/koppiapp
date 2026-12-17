import SwiftUI

/// Deleting everything can't be undone, so it takes a two-second hold.
/// VoiceOver, Switch Control and Voice Control get a normal confirmation instead.
struct EraseSheet: View {
    @Environment(MoneyStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var holding = false
    @State private var confirming = false
    @State private var problem: String?
    @State private var erased = 0

    private let holdSeconds = 2.0

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Space.m) {
                    Image(systemName: "trash")
                        .font(.system(size: 40, weight: .medium))
                        .foregroundStyle(.red)
                        .accessibilityHidden(true)
                    Text("Delete all data?")
                        .font(.medeo(22, weight: .bold, relativeTo: .title2))
                        .accessibilityAddTraits(.isHeader)
                    Text("Removes your financial records from this iPhone. It can't be undone.")
                        .font(.medeo(15, relativeTo: .subheadline))
                        .foregroundStyle(KoppiColor.secondary)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, Space.xl)
                .padding(.top, Space.s)
            }
            .scrollBounceBehavior(.basedOnSize)
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: Space.s) {
                    NavigationLink {
                        BackupView()
                    } label: {
                        Text("Back up first")
                            .font(.medeo(16, weight: .semibold))
                            .foregroundStyle(KoppiColor.ink)
                            .frame(maxWidth: .infinity, minHeight: 52)
                            .background(KoppiColor.tappable, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    holdButton
                }
                .padding(.horizontal, Space.xl)
                .padding(.vertical, Space.s)
            }
            .background(KoppiColor.background)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                        .tint(KoppiColor.accent)
                }
            }
            .alert("Couldn't delete", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(verbatim: problem ?? "")
            }
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(KoppiColor.background)
        .interactiveDismissDisabled(holding)
        .haptic(.selection, trigger: holding)
        .haptic(.warning, trigger: erased)
    }

    private var holdButton: some View {
        Text(holding ? "Keep holding" : "Hold to delete everything")
            .font(.medeo(16, weight: .semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(alignment: .leading) {
                // Fills over the length of the hold and falls back on release.
                Rectangle()
                    .fill(.black.opacity(0.25))
                    .scaleEffect(x: holding ? 1 : 0, anchor: .leading)
                    .animation(holding ? .linear(duration: holdSeconds) : .easeOut(duration: 0.2), value: holding)
            }
            .background(.red)
            .clipShape(Capsule())
            .contentShape(Capsule())
            .onLongPressGesture(minimumDuration: holdSeconds, maximumDistance: 40) {
                erase()
            } onPressingChanged: { holding = $0 }
            .accessibilityElement()
            .accessibilityLabel("Delete everything")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { confirming = true }
            .confirmationDialog("Delete all data?", isPresented: $confirming, titleVisibility: .visible) {
                Button("Delete everything", role: .destructive, action: erase)
            }
    }

    /// Closes only once the data is really gone.
    private func erase() {
        do {
            try store.deleteAll(appLock: .shared)
            // The demo store has no file, so it doesn't reset this itself.
            UserDefaults.standard.set(false, forKey: "hasFinishedOnboarding")
            erased += 1
            dismiss()
        } catch {
            problem = error.localizedDescription
        }
    }
}
