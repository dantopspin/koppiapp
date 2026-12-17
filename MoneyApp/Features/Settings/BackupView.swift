import SwiftUI
import UniformTypeIdentifiers

/// One file with everything in it, and a checked restore from that file.
struct BackupView: View {
    @Environment(MoneyStore.self) private var store
    @State private var file: LocalBackupFile?
    @State private var preview: LocalBackupPreview?
    @State private var working = false
    @State private var picking = false
    @State private var confirming = false
    @State private var restored = false
    @State private var problem: String?

    var body: some View {
        List {
            Section {
                if let file {
                    ShareLink(item: file, preview: SharePreview("Koppi backup")) {
                        row("Save backup file", "square.and.arrow.up")
                    }
                    .foregroundStyle(KoppiColor.ink)
                    .modifier(SettingsRowStyle())
                } else {
                    Button(action: create) { row("Create backup", "externaldrive") }
                        .foregroundStyle(KoppiColor.ink)
                        .disabled(working || store.isWriteBlocked)
                        .modifier(SettingsRowStyle())
                }
            } header: {
                Text("Back up")
            } footer: {
                Text("Includes cards, payments, bills, goals, categories, rules and receipt photos. The file isn't encrypted, so keep it somewhere private.")
            }

            Section {
                Button { picking = true } label: { row("Choose a backup file", "arrow.counterclockwise") }
                    .foregroundStyle(KoppiColor.ink)
                    .disabled(working || store.isWriteBlocked || store.sharing.isActive)
                    .modifier(SettingsRowStyle())
                Group {
                    if working {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                    }
                    if let preview {
                        LabeledContent("Created", value: preview.createdAt.formatted(date: .abbreviated, time: .shortened))
                        LabeledContent("Cards", value: "\(preview.cardCount)")
                        LabeledContent("Payments", value: "\(preview.paymentCount)")
                        LabeledContent("Bills", value: "\(preview.billCount)")
                        Button("Restore this backup", role: .destructive) { confirming = true }
                            .frame(maxWidth: .infinity)
                            .confirmationDialog("Replace all data?", isPresented: $confirming, titleVisibility: .visible) {
                                Button("Replace with backup", role: .destructive) { restore(preview) }
                            } message: {
                                Text("Everything in Koppi on this iPhone is replaced by what's in the file.")
                            }
                    }
                    if restored {
                        Label("Backup restored", systemImage: "checkmark.circle")
                            .foregroundStyle(KoppiColor.accent)
                    }
                }
                .modifier(SettingsRowStyle())
            } header: {
                Text("Restore")
            } footer: {
                Text("The file is checked before anything changes.")
            }
        }
        .settingsPage("Backup & restore")
        .fileImporter(isPresented: $picking, allowedContentTypes: [.json]) { open($0) }
        .alert("That didn't work", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: problem ?? "")
        }
        .onAppear { LocalBackupService.cleanupTemporaryBackups() }
    }

    private func row(_ title: LocalizedStringKey, _ icon: String) -> some View {
        Label {
            Text(title).font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
        } icon: {
            Image(systemName: icon).foregroundStyle(KoppiColor.accent)
        }
    }

    private func create() {
        working = true
        let snapshot = store.snapshot
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try LocalBackupService.createArchive(from: snapshot) }
            }.value
            working = false
            switch result {
            case .success(let data): file = LocalBackupFile(data: data)
            case .failure(let error): problem = error.localizedDescription
            }
        }
    }

    private func open(_ picked: Result<URL, any Error>) {
        guard case .success(let url) = picked else { return }
        working = true
        preview = nil
        restored = false
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                return Result { try LocalBackupService.inspect(LocalBackupService.readArchive(at: url)) }
            }.value
            working = false
            switch result {
            case .success(let value): preview = value
            case .failure(let error):
                problem = (error as? LocalBackupError)?.errorDescription
                    ?? "This file is not a valid Koppi backup."
            }
        }
    }

    private func restore(_ value: LocalBackupPreview) {
        working = true
        preview = nil
        Task {
            // Let the spinner reach the screen before the store starts working.
            try? await Task.sleep(for: .milliseconds(100))
            do {
                try store.restoreFromBackup(value)
                file = nil
                restored = true
            } catch {
                preview = value
                problem = error.localizedDescription
            }
            working = false
        }
    }
}
