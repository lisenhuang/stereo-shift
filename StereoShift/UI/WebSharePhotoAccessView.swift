import PhotosUI
import SwiftUI

struct WebSharePhotoAccessView: View {
    @ObservedObject var webServer: GalleryWebServer
    @Environment(\.scenePhase) private var scenePhase
    @State private var permission = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @State private var managing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if webServer.isRunning {
                Toggle("Share iPhone Photos for this session", isOn: Binding(
                    get: { webServer.isSharingPhotos },
                    set: webServer.setPhotoSharing
                ))
                .accessibilityIdentifier("shareIPhonePhotos")
                .disabled(!webServer.isSharingPhotos && !PhotoWebShare.permitsBrowsing(permission) && webServer.pickedPhotoItems.isEmpty)
            }
            if !PhotoWebShare.permitsBrowsing(permission) && webServer.pickedPhotoItems.isEmpty {
                Text("You can choose individual photos and videos without granting library access.")
            } else if !webServer.isSharingPhotos {
                Text("Anyone with the link and PIN can view the converted items in your StereoShift gallery.")
            } else if webServer.sharedPhotoIDs != nil {
                Text("Sharing selected iPhone photos and videos")
            } else if permission == .limited {
                Text("Anyone with the link and PIN can browse the photos and videos you allow in iOS for this session.")
            } else {
                Text("With full access, anyone with the link and PIN can browse your photos and videos during this session. Hidden items are excluded.")
            }
            Button("Manage Shared Photos") { managing = true }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("manageSharedPhotos")
        }
        .font(.caption)
        .sheet(isPresented: $managing) {
            WebSharePhotoSettings(server: webServer, permission: $permission)
        }
        .onAppear { permission = PHPhotoLibrary.authorizationStatus(for: .readWrite) }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { permission = PHPhotoLibrary.authorizationStatus(for: .readWrite) }
        }
    }
}

private struct WebSharePhotoSettings: View {
    @ObservedObject var server: GalleryWebServer
    @Binding var permission: PHAuthorizationStatus
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var selectedOnly: Bool
    @State private var picks: [PhotosPickerItem]
    @State private var requesting = false
    @State private var preparationError: String?
    @State private var selectionLifetime: UUID

    init(server: GalleryWebServer, permission: Binding<PHAuthorizationStatus>) {
        self.server = server
        _selectionLifetime = State(initialValue: server.pickerLifetime)
        _permission = permission
        _selectedOnly = State(initialValue: server.sharedPhotoIDs != nil)
        let saved = server.sharedPhotoIDs ?? []
        let visible = PhotoWebShare.visibleIdentifiers(saved)
        _picks = State(initialValue: saved.filter(visible.contains).map { PhotosPickerItem(itemIdentifier: $0) }
                       + server.pickedPhotoItems.map(\.pickerItem))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Photos to share", selection: $selectedOnly) {
                        Text("All allowed photos and videos").tag(false)
                        Text("Selected photos and videos").tag(true)
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                    if selectedOnly {
                        PhotosPicker(selection: $picks, matching: .any(of: [.images, .videos]), preferredItemEncoding: .current, photoLibrary: .shared()) {
                            Text("Choose Photos & Videos")
                        }
                        Text("Selected items: \(picks.count)")
                        if let preparationError {
                            Text(preparationError).foregroundStyle(.red)
                        }
                    }
                } header: {
                    Text("Photos to share")
                } footer: {
                    if selectedOnly {
                        Text("Hidden items you choose are shared for this session only.")
                    } else if permission == .limited {
                        Text("Only items allowed in iOS can appear on the webpage.")
                    }
                }
                Section("iOS Photos permission") {
                    switch permission {
                    case .authorized: Text("Full library access")
                    case .limited: Text("Limited access")
                    case .notDetermined:
                        Button("Allow Library Access") {
                            saveRestrictionBeforeGrantingAccess()
                            requesting = true
                            Task { @MainActor in
                                permission = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
                                server.refreshPhotoAccess()
                                requesting = false
                            }
                        }.disabled(requesting)
                    default: Text("Photos access is off")
                    }
                    Button("Open Settings") {
                        saveRestrictionBeforeGrantingAccess()
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                }
            }
            .onChange(of: picks) { _, _ in preparationError = nil }
            .onChange(of: server.pickerLifetime) { _, lifetime in
                if lifetime != selectionLifetime { dismiss() }
            }
            .navigationTitle("Manage Shared Photos")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        guard server.pickerLifetime == selectionLifetime else { dismiss(); return }
                        do {
                            try applySelection()
                            dismiss()
                        } catch {
                            preparationError = error.localizedDescription
                        }
                    }
                }
            }
        }
    }

    private func applySelection() throws {
        if selectedOnly {
            let selection = try PreparedWebPhotoSelection(picks: picks, existing: server.pickedPhotoItems)
            server.setSharedPhotoIDs(selection.libraryIDs, picked: selection.items)
        } else {
            server.setSharedPhotoIDs(nil)
        }
    }

    // Apply a narrower selection before iOS restores access to an already-shared library.
    private func saveRestrictionBeforeGrantingAccess() {
        if server.pickerLifetime == selectionLifetime && server.isSharingPhotos && selectedOnly && !PhotoWebShare.permitsBrowsing(permission) {
            do { try applySelection() }
            catch { server.setSharedPhotoIDs([]) }
        }
    }
}

struct PreparedWebPhotoSelection {
    let libraryIDs: [String]
    let items: [WebSharePickedItem]

    init(picks: [PhotosPickerItem], existing: [WebSharePickedItem],
         makeItem: (PhotosPickerItem) throws -> WebSharePickedItem = WebSharePickedItem.init(pickerItem:)) throws {
        let visible = PhotoWebShare.visibleIdentifiers(picks.compactMap(\.itemIdentifier))
        var libraryIDs: [String] = []
        var items: [WebSharePickedItem] = []
        for pick in picks {
            try Task.checkCancellation()
            // Keep an existing session-only selection temporary if library access changes.
            if let retained = existing.first(where: { item in
                item.pickerItem == pick || (pick.itemIdentifier != nil && item.pickerItem.itemIdentifier == pick.itemIdentifier)
            }) {
                items.append(retained)
            } else if let id = pick.itemIdentifier, visible.contains(id) {
                libraryIDs.append(id)
            } else {
                items.append(try makeItem(pick))
            }
        }
        self.libraryIDs = libraryIDs
        self.items = items
    }
}
