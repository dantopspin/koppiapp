import PhotosUI
import SwiftUI

/// Day, note and photo.
struct AddDetailsRow: View {
    @Bindable var model: AddPaymentModel
    @Binding var showCalendar: Bool

    @Environment(MoneyStore.self) private var store
    @State private var pickerItem: PhotosPickerItem?
    @State private var showPicker = false
    @State private var showCamera = false
    @State private var showPhoto = false
    @State private var thumbnail: UIImage?
    @State private var failure: String?

    init(model: AddPaymentModel, showCalendar: Binding<Bool>) {
        self.model = model
        _showCalendar = showCalendar
    }

    private var fill: Color { Color(light: 0xF4F4F5, dark: 0x1C1C1E) }

    var body: some View {
        HStack(spacing: Space.s) {
            day
            HStack(spacing: Space.xs) {
                TextField("Add a note", text: $model.note)
                    .font(.medeo(15, relativeTo: .subheadline))
                    .submitLabel(.done)
                photo
            }
            .padding(.leading, Space.l)
            .padding(.trailing, Space.xs)
            .frame(height: 44)
            .background(fill, in: Capsule())
        }
        .task(id: model.attachmentFilename) {
            guard let name = model.attachmentFilename else { thumbnail = nil; return }
            thumbnail = await AttachmentStore.loadImageAsync(filename: name)
        }
        .onChange(of: pickerItem) { _, item in
            guard let item else { return }
            showPicker = false
            Task {
                if let data = try? await item.loadTransferable(type: Data.self) {
                    await attach(data)
                } else {
                    failure = "Could not read that photo."
                }
                pickerItem = nil
            }
        }
        .alert("Photo not added", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: failure ?? "")
        }
    }

    private var day: some View {
        let today = store.startOfToday
        let yesterday = store.calendar.date(byAdding: .day, value: -1, to: today) ?? today
        let isToday = store.calendar.isDate(model.date, inSameDayAs: today)
        let isYesterday = store.calendar.isDate(model.date, inSameDayAs: yesterday)
        let title = isToday ? AppLanguage.localized("Today") : isYesterday ? AppLanguage.localized("Yesterday") : model.date.formatted(.dateTime.day().month(.abbreviated))
        return Menu {
            Button { model.selectToday(store.now) } label: {
                if isToday { Label("Today", systemImage: "checkmark") } else { Text("Today") }
            }
            Button { model.selectDate(store.calendar.date(byAdding: .day, value: -1, to: store.now) ?? store.now) } label: {
                if isYesterday { Label("Yesterday", systemImage: "checkmark") } else { Text("Yesterday") }
            }
            Button("Another day…") { showCalendar = true }
        } label: {
            HStack(spacing: Space.s) {
                Image(systemName: "calendar")
                Text(verbatim: title).font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
            }
            .foregroundStyle(KoppiColor.ink)
            .padding(.horizontal, Space.l)
            .frame(height: 44)
            .background(fill, in: Capsule())
        }
    }

    @ViewBuilder
    private var photo: some View {
        Group {
            if model.attachmentFilename == nil {
                Button { showPicker = true } label: {
                    Image(systemName: "paperclip").frame(width: 36, height: 36)
                }
                .accessibilityLabel(Text("Attach photo"))
            } else {
                Menu {
                    Button("View", systemImage: "eye") { showPhoto = true }
                    Button("Replace", systemImage: "arrow.triangle.2.circlepath") { showPicker = true }
                    Button("Remove", systemImage: "trash", role: .destructive) { model.attachmentFilename = nil }
                } label: {
                    Group {
                        if let thumbnail {
                            Image(uiImage: thumbnail).resizable().scaledToFill()
                        } else {
                            Image(systemName: "photo")
                        }
                    }
                    .frame(width: 36, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                }
                .accessibilityLabel(Text("Attached photo"))
            }
        }
        .foregroundStyle(KoppiColor.ink)
        .buttonStyle(.plain)
        .popover(isPresented: $showPicker) { picker }
        .fullScreenCover(isPresented: $showCamera) {
            CameraPicker { image in
                showCamera = false
                if let data = image?.jpegData(compressionQuality: 0.8) {
                    Task { await attach(data) }
                }
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showPhoto) {
            NavigationStack {
                Group {
                    if let thumbnail {
                        Image(uiImage: thumbnail).resizable().scaledToFit()
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close", systemImage: "xmark") { showPhoto = false }
                    }
                }
            }
        }
    }

    /// Apple's inline photo grid in a small popover, with the camera on top.
    private var picker: some View {
        PhotosPicker("Choose a photo", selection: $pickerItem, matching: .images)
            .photosPickerStyle(.inline)
            .photosPickerDisabledCapabilities(.selectionActions)
            .photosPickerAccessoryVisibility(.hidden)
            .frame(width: 320, height: 300)
            .overlay(alignment: .bottomTrailing) {
                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                    Button {
                        showPicker = false
                        showCamera = true
                    } label: {
                        Image(systemName: "camera")
                            .frame(width: 48, height: 48)
                            .background(.regularMaterial, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .padding(Space.m)
                    .accessibilityLabel(Text("Take photo"))
                }
            }
            .presentationCompactAdaptation(.popover)
    }

    private func attach(_ data: Data) async {
        do {
            model.attachmentFilename = try await AttachmentStore.saveImageDataAsync(data)
        } catch {
            failure = error.localizedDescription
        }
    }
}

private struct CameraPicker: UIViewControllerRepresentable {
    let done: (UIImage?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(done: done) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let done: (UIImage?) -> Void
        init(done: @escaping (UIImage?) -> Void) { self.done = done }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            done(info[.originalImage] as? UIImage)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            done(nil)
        }
    }
}

/// Apple's calendar for "Another day…". Days that haven't come are off.
struct AddCalendarSheet: View {
    let model: AddPaymentModel
    @Environment(MoneyStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    init(model: AddPaymentModel) {
        self.model = model
    }

    var body: some View {
        VStack(spacing: Space.l) {
            DatePicker("Day", selection: Binding(get: { model.date }, set: { model.selectDate($0) }),
                       in: ...max(store.now, model.date), displayedComponents: .date)
                .datePickerStyle(.graphical)
                .tint(KoppiColor.violet)
            Button { dismiss() } label: {
                Text("Done")
                    .font(.medeo(16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .background(KoppiColor.violet, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, Space.xl)
        .padding(.top, Space.xxl)
        .frame(maxHeight: .infinity, alignment: .top)
        .presentationDetents([.height(480)])
        .presentationDragIndicator(.visible)
        // Solid: the default glass lets the keypad and chips show through the days.
        .presentationBackground(KoppiColor.background)
    }
}
