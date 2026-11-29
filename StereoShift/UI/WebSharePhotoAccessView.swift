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
                .disabled(!webServer.isSharingPhotos && !PhotoWebShare.permitsBrowsing(permission))
            }
            if !PhotoWebShare.permitsBrowsing(permission) {
                Text("Allow Photos access to browse iPhone Photos on the shared webpage.")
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
    let server: GalleryWebServer
    @Binding var permission: PHAuthorizationStatus
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var selectedOnly: Bool
    @State private var picks: [PhotosPickerItem]
    @State private var requesting = false

    init(server: GalleryWebServer, permission: Binding<PHAuthorizationStatus>) {
        self.server = server
        _permission = permission
        _selectedOnly = State(initialValue: server.sharedPhotoIDs != nil)
        _picks = State(initialValue: (server.sharedPhotoIDs ?? []).map { PhotosPickerItem(itemIdentifier: $0) })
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
                        PhotosPicker(selection: $picks, matching: .any(of: [.images, .videos]), photoLibrary: .shared()) {
                            Text("Choose Photos & Videos")
                        }
                        .disabled(!PhotoWebShare.permitsBrowsing(permission))
                        Text("Selected items: \(picks.count)")
                    }
                } header: {
                    Text("Photos to share")
                } footer: {
                    if permission == .limited { Text("Only items allowed in iOS can appear on the webpage.") }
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
            .navigationTitle("Manage Shared Photos")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        server.setSharedPhotoIDs(selectedOnly ? picks.compactMap(\.itemIdentifier) : nil)
                        dismiss()
                    }
                }
            }
        }
    }

    // Apply a narrower selection before iOS restores access to an already-shared library.
    private func saveRestrictionBeforeGrantingAccess() {
        if server.isSharingPhotos && selectedOnly && !PhotoWebShare.permitsBrowsing(permission) {
            server.setSharedPhotoIDs(picks.compactMap(\.itemIdentifier))
        }
    }
}
