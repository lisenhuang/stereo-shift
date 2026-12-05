import AVFoundation
import Combine
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Network
import Photos
import os
import Security

#if canImport(Darwin)
import Darwin
#endif

#if canImport(UIKit)
import UIKit
#endif

final class GalleryWebServer: ObservableObject {
    var supportsPhotoSharing: Bool { queue.sync { galleryPhotos != nil } }
    @Published private(set) var isSharingPhotos = false
    @Published private(set) var sharedPhotoIDs: [String]?
    @Published private(set) var pickerLifetime = UUID()
    private(set) var pickedPhotoItems: [WebSharePickedItem] = []
    private let photoPreferences: UserDefaults
    private static let sharedPhotoIDsKey = "webShareSelectedPhotoIdentifiers"
    private var photoScopeVersion = UUID()
    @Published private(set) var isSharingLiveVideo = false
    @Published private(set) var isRunning = false
    @Published private(set) var hostAddress: String?
    @Published private(set) var publicLink: WebShareLinkState = .off
    @Published private(set) var accessPIN: String = GalleryWebServer.loadOrCreateAccessPIN()
    @Published var errorMessage: String?

    private var httpListener: NWListener?
    private var httpsListener: NWListener?
    private var shareSessionID: UUID?
    private let runTunnel: GalleryQuickTunnel.Runner
    private var tunnelOrigin: NWListener?
    private let localAddress: () -> String?
    private var tunnelTask: Task<Void, Never>?
    private var tunnelAttempt: UUID?
    private var listenerAddress: String?
    private var localRecoveryTask: Task<Void, Never>?
    // These fields and the PIN attempt/token collections are confined to queue.
    private var servingID: UUID?
    private var localGeneration: UUID?
    private var tunnelGeneration: UUID?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var tunnelConnections: Set<ObjectIdentifier> = []
    // Live selection, scope and encoder ownership are confined to the same queue as PIN authentication.
    private var liveVideo: LiveWebVideo?
    private var liveOnly = false
    private var galleryPhotos: PhotoWebShare?
    // Only this reference grants web requests access to the iOS Photos library.
    private var photos: PhotoWebShare?
    private var photoObserver: PhotoWebLibraryObserver?
    private var hasWebShareAccess = false
    private var awaitingRenewal = false // Confined to queue.
    private var photoTasks: [ObjectIdentifier: (assetID: UUID, task: Task<Void, Never>)] = [:]
    private var galleryImageTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private lazy var galleryDepthEstimator = DepthEstimator()
    private lazy var galleryPreviews = PhotoWebShare(depthEstimator: galleryDepthEstimator, strength: 0.8, options: Stereo3DOptions())
    private var livePhotoID: UUID?
    private var liveViewerCookie: String?
    private var liveConnection: NWConnection?
    private var liveTask: Task<Void, Never>?
    private var servingPIN = ""
    private let queue = DispatchQueue(label: "com.stereoshift.gallery-web-server", qos: .utility)
    private let pathMonitor = NWPathMonitor()
    private var holdsScreenAwakeLock = false
    private var memoryWarningObserver: NSObjectProtocol?
    private var failedAuthAttempts = 0
    private var authorizedSessionTokens: Set<String> = []

    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.huanglisen.StereoShift", category: "GalleryWebServer")
    private static let identityFilename = "WebShareIdentity"
    private static let identityExtension = "p12"
    private static let identityPassword = "StereoShiftLocalWebShare"
    private static let accessPINDefaultsKey = "galleryWebShareAccessPIN"
    private static let authCookieName = "stereoshift_session"
    private static let authPath = "/session-auth"
    private static let legacyAuthPath = "/auth"
    private static let maxFailedAuthAttempts = 10

    init(runTunnel: @escaping GalleryQuickTunnel.Runner = GalleryQuickTunnel.run, localAddress: @escaping () -> String? = GalleryWebServer.localShareIPv4Address, photoPreferences: UserDefaults = .standard) {
        // Earlier builds kept session copies here. Remove leftovers from interrupted sessions.
        let oldPickerDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("WebSharePicker", isDirectory: true)
        try? FileManager.default.removeItem(at: oldPickerDirectory)
        self.photoPreferences = photoPreferences
        self.sharedPhotoIDs = photoPreferences.stringArray(forKey: Self.sharedPhotoIDsKey)
        self.runTunnel = runTunnel
        self.localAddress = localAddress
#if canImport(UIKit)
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.logMemoryFootprint("System memory warning received")
        }
#endif
        configureNetworkMonitor()
        refreshShareNetworkStatus()
    }

    deinit {
        if let photoObserver { PHPhotoLibrary.shared().unregisterChangeObserver(photoObserver) }
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
        liveTask?.cancel()
        localRecoveryTask?.cancel()
        pathMonitor.cancel()
        tunnelOrigin?.cancel()
        tunnelTask?.cancel()
        httpListener?.cancel()
        httpsListener?.cancel()
        for connection in connections.values { connection.cancel() }
        releaseScreenAwakeLockIfNeeded()
    }

    func refreshNetworkStatus() {
        refreshShareNetworkStatus()
    }

    func restoreLocalSharingAfterBackground() {
        guard isRunning else { return }
        localRecoveryTask?.cancel()
        localRecoveryTask = nil
        refreshShareNetworkStatus(rebind: true)
        scheduleLocalRecovery()
    }

    private func scheduleLocalRecovery() {
        guard isRunning, localRecoveryTask == nil else { return }
        localRecoveryTask = Task { @MainActor [weak self] in
            var delay = 1
            while true {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard let self, self.isRunning else { return }
                if self.hostAddress != nil { self.localRecoveryTask = nil; return }
                self.refreshShareNetworkStatus(rebind: true)
                delay = min(delay * 2, 30)
            }
        }
    }

    func resetAccessPIN() {
        let newPIN = Self.generateAccessPIN()
        Self.saveAccessPIN(newPIN)
        accessPIN = newPIN
        queue.sync {
            self.cancelLivePlayback()
            self.cancelPhotoRequests()
            for connection in connections.values { connection.cancel() }
            connections.removeAll()
            tunnelConnections.removeAll()
            self.servingPIN = newPIN
            self.failedAuthAttempts = 0
            self.authorizedSessionTokens.removeAll()
        }
    }

    @MainActor
    func shareLiveVideo(_ source: LiveWebVideo) {
        guard hasWebShareAccess else { return }
        let startingNewShare = !isRunning
        queue.sync {
            cancelLivePlayback()
            if startingNewShare { liveOnly = true }
            liveVideo = source
        }
        isSharingLiveVideo = true
        if startingNewShare { start() }
    }

    func startGallery(photos library: PhotoWebShare? = nil) {
        guard hasWebShareAccess, !isRunning else { return }
        queue.sync {
            library?.selectedIDs = sharedPhotoIDs.map(Set.init)
            library?.pickedItems = pickedPhotoItems
            galleryPhotos = library
        }
        start()
    }

    func setPhotoSharing(_ enabled: Bool) {
        guard isRunning, supportsPhotoSharing, enabled != isSharingPhotos else { return }
        guard !enabled || hasWebShareAccess else { return }
        queue.sync {
            photos = enabled ? galleryPhotos : nil
            photoScopeVersion = UUID()
            if !enabled {
                cancelPhotoRequests()
                if livePhotoID != nil { cancelLivePlayback() }
            }
        }
        if !enabled {
            pickerLifetime = UUID()
            setSharedPhotoIDs(sharedPhotoIDs)
        }
        isSharingPhotos = enabled
        if enabled {
            refreshPhotoAccess()
        } else if let observer = photoObserver {
            PHPhotoLibrary.shared().unregisterChangeObserver(observer)
            photoObserver = nil
        }
    }

    func setSharedPhotoIDs(_ ids: [String]?, picked: [WebSharePickedItem] = []) {
        let sessionItems = ids == nil ? [] : picked
        guard ids != sharedPhotoIDs || sessionItems.map(\.id) != pickedPhotoItems.map(\.id) else { return }
        let allowed = ids.map(Set.init)
        queue.sync {
            galleryPhotos?.selectedIDs = allowed
            galleryPhotos?.pickedItems = sessionItems
            photoScopeVersion = UUID()
            cancelPhotoRequests()
            checkPhotoRequests()
        }
        photoPreferences.set(ids, forKey: Self.sharedPhotoIDsKey)
        pickedPhotoItems = sessionItems
        sharedPhotoIDs = ids
    }

    func updateWebShareAccess(_ allowed: Bool?) {
        hasWebShareAccess = allowed == true
        queue.sync {
            let pending = allowed == nil
            guard awaitingRenewal != pending else { return }
            awaitingRenewal = pending
            if pending {
                cancelPhotoRequests()
                cancelLivePlayback()
                for task in galleryImageTasks.values { task.cancel() }
                galleryImageTasks.removeAll()
                for connection in connections.values { connection.cancel() }
            }
        }
        if allowed == false {
            if isRunning {
                stop()
            } else {
                // Settings can hold a picker selection before the gallery server starts.
                pickerLifetime = UUID()
                setSharedPhotoIDs(sharedPhotoIDs)
            }
        }
    }

    func refreshPhotoAccess() {
        guard isSharingPhotos else { return }
        if photoObserver == nil, PhotoWebShare.permitsBrowsing(PHPhotoLibrary.authorizationStatus(for: .readWrite)) {
            let observer = PhotoWebLibraryObserver { [weak self] in
                self?.queue.async { [weak self] in
                    // Hiding an ordinary asset also changes the share under full library access.
                    self?.photoScopeVersion = UUID()
                    self?.checkPhotoRequests()
                }
            }
            photoObserver = observer
            PHPhotoLibrary.shared().register(observer)
        }
        queue.async { self.checkPhotoRequests() }
    }

    private func checkPhotoRequests() {
        guard let photos else { return }
        for (key, request) in photoTasks where photos.sharedItem(request.assetID) == nil {
            cancelPhotoRequest(key)
        }
        if let id = livePhotoID, photos.sharedItem(id) == nil { cancelLivePlayback() }
    }

    private func cancelPhotoRequests() {
        for key in photoTasks.keys { cancelPhotoRequest(key) }
    }

    private func cancelPhotoRequest(_ key: ObjectIdentifier) {
        photoTasks.removeValue(forKey: key)?.task.cancel()
        connections.removeValue(forKey: key)?.cancel()
    }

    func removeLiveVideo() {
        guard isSharingLiveVideo else { return }
        let shouldStop = queue.sync {
            cancelLivePlayback()
            liveVideo = nil
            return liveOnly
        }
        isSharingLiveVideo = false
        if shouldStop { stop() }
    }

    private func cancelLivePlayback() {
        liveTask?.cancel()
        livePhotoID = nil
        liveViewerCookie = nil
        if let liveConnection {
            photoTasks.removeValue(forKey: ObjectIdentifier(liveConnection))?.task.cancel()
            liveConnection.cancel()
        }
        liveConnection = nil
    }

    private func start() {
        guard !isRunning else { return }
        let id = UUID()
        let pin = Self.loadOrCreateAccessPIN()
        accessPIN = pin
        errorMessage = nil
        shareSessionID = id
        queue.async {
            self.servingID = id
            self.servingPIN = pin
            self.failedAuthAttempts = 0
            self.authorizedSessionTokens.removeAll()
        }
        isRunning = true
        acquireScreenAwakeLockIfNeeded()
        refreshShareNetworkStatus()
        scheduleLocalRecovery()
    }

    func enablePublicLink() {
        guard let id = shareSessionID, publicLink == .off || publicLink == .unavailable else { return }
        let attempt = UUID()
        tunnelAttempt = attempt
        publicLink = .connecting
        let key = UUID().uuidString
        do {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            let listener = try NWListener(using: parameters)
            queue.sync { tunnelGeneration = attempt }
            tunnelOrigin = listener
            listener.newConnectionHandler = { [weak self] connection in
                guard let self, self.servingID == id, self.tunnelGeneration == attempt else { connection.cancel(); return }
                self.handle(connection: connection, publicShare: true) { request in
                    guard self.servingID == id, self.tunnelGeneration == attempt, request.headers["x-stereoshift-origin"] == key else {
                        return GalleryHTTPResponse(403)
                    }
                    return self.route(request, publicShare: true)
                }
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                DispatchQueue.main.async {
                    guard let self, self.tunnelAttempt == attempt else { return }
                    switch state {
                    case .ready:
                        guard let port = listener?.port else { self.publicLinkFailed(); return }
                        let run = self.runTunnel
                        self.tunnelTask = Task { @MainActor [weak self] in
                            do {
                                try await run(port.rawValue, key) { [weak self] url in
                                    guard self?.tunnelAttempt == attempt else { return }
                                    self?.publicLink = .ready(url)
                                }
                            } catch {}
                            if self?.tunnelAttempt == attempt { self?.publicLinkFailed() }
                        }
                    case .failed: self.publicLinkFailed()
                    default: break
                    }
                }
            }
            listener.start(queue: queue)
        } catch {
            publicLinkFailed()
        }
    }

    func disablePublicLink() {
        stopTunnel()
        publicLink = .off
    }

    private func publicLinkFailed() {
        stopTunnel()
        publicLink = .unavailable
    }

    private func stopTunnel() {
        tunnelAttempt = nil
        tunnelTask?.cancel()
        tunnelTask = nil
        tunnelOrigin?.cancel()
        tunnelOrigin = nil
        queue.sync {
            tunnelGeneration = nil
            for key in tunnelConnections { connections.removeValue(forKey: key)?.cancel() }
            tunnelConnections.removeAll()
        }
    }

    func stop() {
        if let observer = photoObserver {
            PHPhotoLibrary.shared().unregisterChangeObserver(observer)
            photoObserver = nil
        }
        localRecoveryTask?.cancel()
        localRecoveryTask = nil
        disablePublicLink()
        shareSessionID = nil
        stopLocalListeners()
        // Take this barrier before returning so late requests cannot use the old session.
        queue.sync {
            servingID = nil
            for task in galleryImageTasks.values { task.cancel() }
            galleryImageTasks.removeAll()
            cancelPhotoRequests()
            photos = nil
            galleryPhotos?.pickedItems.removeAll()
            galleryPhotos = nil
            cancelLivePlayback()
            liveVideo = nil
            liveOnly = false
            authorizedSessionTokens.removeAll()
        }
        pickerLifetime = UUID()
        pickedPhotoItems.removeAll()
        isRunning = false
        isSharingPhotos = false
        isSharingLiveVideo = false
        releaseScreenAwakeLockIfNeeded()
    }

    private func stopLocalListeners(keepConnections: Bool = false) {
        httpListener?.cancel()
        httpsListener?.cancel()
        httpListener = nil
        httpsListener = nil
        listenerAddress = nil
        hostAddress = nil
        queue.sync {
            localGeneration = nil
            guard !keepConnections else { return }
            for key in Array(connections.keys) where !tunnelConnections.contains(key) {
                connections.removeValue(forKey: key)?.cancel()
            }
        }
    }

    private func configureNetworkMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] _ in
            guard let self else { return }
            DispatchQueue.main.async {
                self.refreshShareNetworkStatus()
            }
        }
        pathMonitor.start(queue: queue)
    }

    private func refreshShareNetworkStatus(rebind: Bool = false) {
        guard isRunning else { return }
        let address = localAddress()
        guard rebind || address != listenerAddress else { return }
        // Replacing the listening sockets after foregrounding does not require
        // disconnecting an authenticated video already streaming on the same interface.
        stopLocalListeners(keepConnections: rebind && address != nil && address == listenerAddress)
        guard let address else { scheduleLocalRecovery(); return }
        do {
            let generation = UUID()
            let https = try Self.makeHTTPSParameters()
            let http = NWParameters.tcp
            http.allowLocalEndpointReuse = true
            // iOS permits these well-known ports on wildcard listeners. Only advertise
            // while a LAN address exists, and exclude cellular from inbound connections.
            http.prohibitedInterfaceTypes = [.cellular]
            https.prohibitedInterfaceTypes = [.cellular]
            httpsListener = try NWListener(using: https, on: 443)
            httpListener = try NWListener(using: http, on: 80)
            listenerAddress = address
            queue.sync { localGeneration = generation }
            for (listener, isTLS) in [(httpsListener, true), (httpListener, false)] {
                guard let listener else { continue }
                listener.stateUpdateHandler = { [weak self, weak listener] state in
                    DispatchQueue.main.async { [weak self, weak listener] in
                        guard let self, let listener,
                              listener === (isTLS ? self.httpsListener : self.httpListener) else { return }
                        switch state {
                        case .ready:
                            if self.httpsListener?.state == .ready && self.httpListener?.state == .ready {
                                self.hostAddress = address
                            }
                        case .waiting:
                            self.hostAddress = nil
                            self.scheduleLocalRecovery()
                        case .failed(let error):
                            self.localListenersFailed(error)
                        default: break
                        }
                    }
                }
                listener.newConnectionHandler = { [weak self] connection in
                    guard let self, self.localGeneration == generation else { connection.cancel(); return }
                    self.handle(connection: connection, publicShare: false) { request in
                        // Existing connections survive a rebind on the same interface.
                        // A stop or address change removes them before another request is read.
                        if isTLS { return self.route(request) }
                        let url = "https://\(address)\(request.pathAndQuery)"
                        return GalleryHTTPResponse(200, Self.httpUpgradeHTML(httpsURL: url),
                                                   headers: ["Content-Type": "text/html; charset=utf-8"])
                    }
                }
                listener.start(queue: queue)
            }
        } catch {
            localListenersFailed(error)
        }
    }

    private func localListenersFailed(_ error: Error) {
        stopLocalListeners()
        Self.logger.notice("Local listener interrupted: \(error.localizedDescription, privacy: .public)")
        scheduleLocalRecovery()
    }

    private func handle(connection: NWConnection, publicShare: Bool, respond: @escaping (GalleryHTTPRequest) -> GalleryHTTPResponse) {
        let key = ObjectIdentifier(connection)
        connections[key] = connection
        if publicShare { tunnelConnections.insert(key) }
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                if let active = self?.liveConnection, ObjectIdentifier(active) == key { self?.cancelLivePlayback() }
                self?.galleryImageTasks.removeValue(forKey: key)?.cancel()
                self?.photoTasks.removeValue(forKey: key)?.task.cancel()
                self?.connections.removeValue(forKey: key)
                self?.tunnelConnections.remove(key)
            default: break
            }
        }
        connection.start(queue: queue)
        var received = Data()
        let delimiter = Data("\r\n\r\n".utf8)

        // Reuse local HTTPS connections for thumbnails and full photos. Starting a new
        // certificate handshake on every image is particularly costly on headset browsers.
        var requestsServed = 0
        func readRequest() {
            guard self.connections[key] != nil else { connection.cancel(); return }
            if let range = received.range(of: delimiter) {
                let header = Data(received[..<range.upperBound])
                received.removeSubrange(..<range.upperBound)
                guard let request = GalleryHTTPRequest.parse(data: header) else {
                    self.send(GalleryHTTPResponse(400), headOnly: false, on: connection)
                    return
                }
                guard request.method == "GET" || request.method == "HEAD" else {
                    self.send(GalleryHTTPResponse(405), headOnly: false, on: connection)
                    return
                }
                requestsServed += 1
                let reuse = !publicShare && request.isHTTP11 && requestsServed < 32 &&
                    request.headers["connection"]?.lowercased().contains("close") != true &&
                    request.headers["transfer-encoding"] == nil && (request.headers["content-length"] ?? "0") == "0"
                self.send(respond(request), headOnly: request.method == "HEAD", on: connection,
                          viewerCookie: request.headers["cookie"], nextRequest: reuse ? readRequest : nil)
                return
            }
            guard received.count < 128 * 1024 else { connection.cancel(); return }
            let timeout = DispatchWorkItem { [weak connection] in connection?.cancel() }
            self.queue.asyncAfter(deadline: .now() + 20, execute: timeout)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, _, error in
                timeout.cancel()
                guard let self, self.connections[key] != nil, error == nil, let data, !data.isEmpty else {
                    connection.cancel()
                    return
                }
                received.append(data)
                readRequest()
            }
        }

        readRequest()
    }

    private func route(_ request: GalleryHTTPRequest, publicShare: Bool = false) -> GalleryHTTPResponse {
        guard servingID != nil else { return GalleryHTTPResponse(410) }
        if awaitingRenewal {
            return GalleryHTTPResponse(503, "Checking the renewed subscription.", headers: ["Retry-After": "2"])
        }
        if request.path == Self.authPath || request.path == Self.legacyAuthPath {
            return handlePINAttempt(request.queryItems["pin"] ?? "", publicShare: publicShare)
        }
        if let code = request.queryItems["code"], !code.isEmpty, !isAuthorized(request: request) {
            return handlePINAttempt(code, publicShare: publicShare)
        }
        guard isAuthorized(request: request) else {
            if request.path == "/" { return pinPage(publicShare: publicShare) }
            return GalleryHTTPResponse(302, headers: ["Location": "/", "Set-Cookie": Self.clearAuthenticationCookieHeader(secure: true)])
        }
        switch request.path {
        case "/":
            let html = Self.galleryHTML(offersPhotos: photos != nil, showPhotos: photos != nil && request.queryItems["source"] == "photos", liveOnly: liveOnly)
            return GalleryHTTPResponse(200, html, headers: ["Content-Type": "text/html; charset=utf-8"])
        case "/api/photos-access":
            guard photos != nil else { return GalleryHTTPResponse(204) }
            return GalleryHTTPResponse(200, photoAccessVersion())
        case "/api/items":
            return itemsJSON(request)
        default:
            if request.path.hasPrefix("/photos/") {
                guard let photos, photos.isAvailable else { return GalleryHTTPResponse(403) }
                let parts = request.path.split(separator: "/", omittingEmptySubsequences: false)
                guard parts.count == 4, parts[2] == "thumb" || parts[2] == "media",
                      let id = UUID(uuidString: String(parts[3])), let item = photos.sharedItem(id) else {
                    return GalleryHTTPResponse(404)
                }
                let thumbnail = parts[2] == "thumb"
                if request.method == "HEAD" {
                    return GalleryHTTPResponse(photoHeadContentType: !thumbnail && item.mediaType == .video ? "video/mp4" : "image/jpeg")
                }
                return GalleryHTTPResponse(photoRequest: .init(id: id, item: item, thumbnail: thumbnail, request: request))
            }
            if request.path.hasPrefix("/live/") {
                guard let liveVideo, request.path == liveVideo.path else { return GalleryHTTPResponse(404) }
                return GalleryHTTPResponse(liveVideo: liveVideo, startSeconds: request.playbackStart, resolution: request.videoResolution)
            }
            guard !liveOnly else { return GalleryHTTPResponse(404) }
            let isThumb = request.path.hasPrefix("/thumb/")
            guard isThumb || request.path.hasPrefix("/media/"),
                  let item = item(forPath: request.path, prefix: isThumb ? "/thumb/" : "/media/") else { return GalleryHTTPResponse(404) }
            if isThumb {
                guard let cover = AppGalleryLibrary.leftEyeThumbnail(for: item, rebuild: request.queryItems["rebuild"] == "1"),
                      let jpeg = try? AppGalleryLibrary.jpegData(for: cover) else { return GalleryHTTPResponse(404) }
                return byteResponse(request, size: Int64(jpeg.count), contentType: "image/jpeg") { offset, length in
                    let bytes = offset == 0 && length == jpeg.count ? jpeg : jpeg.subdata(in: Int(offset)..<Int(offset + length))
                    return GalleryResponseBody(bytes)
                }
            }
            if item.type == .video, request.queryItems["resolution"] != nil {
                let video = LiveWebVideo(asset: AVURLAsset(url: item.url), layout: .sideBySide,
                                         strength: 0, options: Stereo3DOptions(), depthEstimator: galleryDepthEstimator)
                return GalleryHTTPResponse(liveVideo: video, startSeconds: request.playbackStart, resolution: request.videoResolution)
            }
            if item.type == .image,
               let source = CGImageSourceCreateWithURL(item.url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
               let identifier = CGImageSourceGetType(source) as String?, let type = UTType(identifier) {
                // Existing imports can have a JPEG extension even when Photos supplied HEIC bytes.
                if type == .jpeg || type == .png {
                    let preview = request.queryItems["preview"]
                    let eyeLimit = preview == "compact" ? PhotoWebShare.compactEyeLimit : PhotoWebShare.previewEyeLimit
                    let size = PhotoWebShare.uprightPixelSize(source, at: 0)
                    let limit = PhotoWebShare.previewPixelLimit(for: size, eyeLimit: eyeLimit, packed: true)
                    if preview != "compact" && (preview != "screen" || max(size.width, size.height) <= CGFloat(limit)) {
                        return fileResponse(item.url, request: request, mime: type.preferredMIMEType)
                    }
                    if request.method == "HEAD" { return GalleryHTTPResponse(photoHeadContentType: "image/jpeg") }
                    return GalleryHTTPResponse(galleryImage: item.url, request: request, packedPreviewLimit: limit)
                }
                if request.method == "HEAD" { return GalleryHTTPResponse(photoHeadContentType: "image/jpeg") }
                return GalleryHTTPResponse(galleryImage: item.url, request: request)
            }
            return fileResponse(item.url, request: request)
        }
    }

    private func pinPage(_ message: String? = nil, publicShare: Bool) -> GalleryHTTPResponse {
        let html = Self.accessPINHTML(message: message, remainingAttempts: Self.maxFailedAuthAttempts - failedAuthAttempts, publicShare: publicShare)
        return GalleryHTTPResponse(200, html, headers: ["Content-Type": "text/html; charset=utf-8",
                                                        "Set-Cookie": Self.clearAuthenticationCookieHeader(secure: true)])
    }

    private func handlePINAttempt(_ raw: String, publicShare: Bool) -> GalleryHTTPResponse {
        let pin = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard pin.count == 4, pin.allSatisfy(\.isNumber) else { return pinPage("Enter a valid 4-digit PIN.", publicShare: publicShare) }
        guard pin == servingPIN else {
            failedAuthAttempts += 1
            let remaining = Self.maxFailedAuthAttempts - failedAuthAttempts
            guard remaining > 0 else {
                let id = servingID
                servingID = nil
                cancelPhotoRequests()
                cancelLivePlayback()
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.shareSessionID == id else { return }
                    self.stop()
                    self.errorMessage = NSLocalizedString("Web Share stopped after 10 incorrect PIN attempts.", comment: "")
                }
                return GalleryHTTPResponse(403, "Too many incorrect PIN attempts. Web Share has stopped.")
            }
            return pinPage("Incorrect PIN. \(remaining) attempts remaining.", publicShare: publicShare)
        }
        failedAuthAttempts = 0
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        authorizedSessionTokens.insert(token)
        return GalleryHTTPResponse(303, headers: ["Location": "/", "Set-Cookie": Self.authenticationCookieHeader(for: token, secure: true)])
    }

    private func isAuthorized(request: GalleryHTTPRequest) -> Bool {
        guard let cookieHeader = request.headers["cookie"] else {
            return false
        }

        var hasSessionCookie = false
        for cookie in cookieHeader.split(separator: ";") {
            let trimmedCookie = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let separator = trimmedCookie.firstIndex(of: "=") else { continue }

            let name = trimmedCookie[..<separator]
            let value = trimmedCookie[trimmedCookie.index(after: separator)...]
            if name == Self.authCookieName {
                hasSessionCookie = true
                if authorizedSessionTokens.contains(String(value)) {
                    return true
                }
            }
        }

        if hasSessionCookie {
            Self.logger.debug("Session cookie present but no active token matched; treating request as unauthorized")
        }
        return false
    }

    private func photoAccessVersion() -> String {
        photoScopeVersion.uuidString + "-" + String(PHPhotoLibrary.authorizationStatus(for: .readWrite).rawValue)
    }

    private func itemsJSON(_ request: GalleryHTTPRequest) -> GalleryHTTPResponse {
        let offset = max(Int(request.queryItems["offset"] ?? "") ?? 0, 0)
        let limit = min(max(Int(request.queryItems["limit"] ?? "") ?? 200, 1), 500)

        let kind = request.queryItems["kind"].flatMap(GalleryMediaType.init(rawValue:))
        do {
            if request.queryItems["source"] == "photos" {
                guard let photos else { return GalleryHTTPResponse(403) }
                guard photos.isAvailable else {
                    return GalleryHTTPResponse(403, headers: ["X-Photo-Access-Version": photoAccessVersion()])
                }
                let page = photos.page(offset: offset, limit: limit, kind: kind)
                let payload = GalleryPayload(liveVideoPath: nil, liveOnly: false, photos: true, photoAccessVersion: photoAccessVersion(), items: page.items, hasMore: page.hasMore)
                return GalleryHTTPResponse(200, ["Content-Type": "application/json; charset=utf-8"],
                                           body: GalleryResponseBody(try JSONEncoder().encode(payload)))
            }
            let savedItems = liveOnly ? [] : try AppGalleryLibrary.loadItemsForWeb()
            let allItems = kind.map { type in savedItems.filter { $0.type == type } } ?? savedItems
            let slice = allItems.dropFirst(offset).prefix(limit)
            var payloadItems: [GalleryPayloadItem] = []
            payloadItems.reserveCapacity(slice.count)

            let formatter = ISO8601DateFormatter()

            for item in slice {
                let encodedID = Self.encodedPathComponent(item.id)

                payloadItems.append(
                    GalleryPayloadItem(
                        id: item.id,
                        type: item.type.rawValue,
                        createdAt: formatter.string(from: item.createdAt),
                        mediaPath: "/media/\(encodedID)",
                        thumbnailPath: "/thumb/\(encodedID)"
                    )
                )
            }

            let payload = GalleryPayload(liveVideoPath: liveVideo?.path, liveOnly: liveOnly, offersPhotos: photos != nil, items: payloadItems,
                                         hasMore: offset + payloadItems.count < allItems.count)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            let body = try encoder.encode(payload)

            return GalleryHTTPResponse(200, ["Content-Type": "application/json; charset=utf-8"], body: GalleryResponseBody(body))
        } catch {
            return GalleryHTTPResponse(500, "Failed to load gallery.")
        }
    }

    private func item(forPath path: String, prefix: String) -> GalleryItem? {
        let encodedID = String(path.dropFirst(prefix.count))
        let decodedID = encodedID.removingPercentEncoding ?? encodedID

        return AppGalleryLibrary.itemForWeb(named: decodedID)
    }

    private func fileResponse(_ url: URL, request: GalleryHTTPRequest, mime: String? = nil) -> GalleryHTTPResponse {
        do {
            // Measure and stream the same open file.
            let file = try FileHandle(forReadingFrom: url)
            let size = Int64(try file.seekToEnd())
            return try byteResponse(request, size: size, contentType: mime ?? Self.contentType(for: url) ?? "application/octet-stream") {
                try GalleryResponseBody(file: file, offset: $0, length: $1)
            }
        } catch {
            return GalleryHTTPResponse(500, "Failed to read file.")
        }
    }

    private func byteResponse(_ request: GalleryHTTPRequest, size: Int64, contentType: String,
                              makeBody: (Int64, Int64) throws -> GalleryResponseBody) rethrows -> GalleryHTTPResponse {
        var headers = ["Content-Type": contentType, "Accept-Ranges": "bytes"]
        var offset: Int64 = 0
        var length = size
        var status = 200
        if let header = request.headers["range"] {
            guard let range = Self.byteRange(from: header, fileSize: size) else {
                return GalleryHTTPResponse(416, headers: ["Content-Range": "bytes */\(size)", "Accept-Ranges": "bytes"])
            }
            offset = range.lowerBound
            length = range.upperBound - offset + 1
            status = 206
            headers["Content-Range"] = "bytes \(offset)-\(range.upperBound)/\(size)"
        }
        let body = request.method == "HEAD" ? GalleryResponseBody(Data()) : try makeBody(offset, length)
        return GalleryHTTPResponse(status, headers, body: body, length: length)
    }

    private func send(_ response: GalleryHTTPResponse, headOnly: Bool, on connection: NWConnection, viewerCookie: String? = nil, nextRequest: (() -> Void)? = nil) {
        if let image = response.galleryImage {
            let key = ObjectIdentifier(connection)
            guard galleryImageTasks.count < 2 else {
                send(GalleryHTTPResponse(503, headers: ["Retry-After": "1"]), headOnly: false, on: connection)
                return
            }
            let previews = galleryPhotos ?? galleryPreviews
            galleryImageTasks[key] = Task.detached(priority: .userInitiated) { [weak self] in
                let result: GalleryHTTPResponse
                do {
                    let preview: CGImage
                    if let limit = image.packedPreviewLimit {
                        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: limit]
                        guard let source = CGImageSourceCreateWithURL(image.url as CFURL, nil),
                              let scaled = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                            throw StereoPipelineError.photoDecodingFailed
                        }
                        preview = scaled
                    } else {
                        let input = try Data(contentsOf: image.url, options: .mappedIfSafe)
                        preview = try await previews.previewImage(data: input, filename: image.url.lastPathComponent,
                            spatial: false, input: .auto, eyeLimit: image.request.queryItems["preview"] == "compact" ? PhotoWebShare.compactEyeLimit : PhotoWebShare.previewEyeLimit)
                    }
                    let jpeg = try AppGalleryLibrary.jpegData(for: preview)
                    result = GalleryHTTPResponse(200, ["Content-Type": "image/jpeg"], body: GalleryResponseBody(jpeg))
                } catch { result = GalleryHTTPResponse(422, "The iPhone could not prepare this image.") }
                guard let self, !Task.isCancelled else { return }
                self.queue.async {
                    guard self.galleryImageTasks.removeValue(forKey: key) != nil, self.connections[key] != nil,
                          self.servingID != nil, self.isAuthorized(request: image.request),
                          AppGalleryLibrary.itemForWeb(named: image.url.lastPathComponent) != nil else { connection.cancel(); return }
                    self.send(result, headOnly: false, on: connection, nextRequest: nextRequest)
                }
            }
            return
        }
        if let selection = response.photoRequest, let photos {
            let key = ObjectIdentifier(connection)
            guard photoTasks.count < 8 else {
                send(GalleryHTTPResponse(503, headers: ["Retry-After": "1"]), headOnly: false, on: connection)
                return
            }
            // Reserve the encoder before an iCloud download. A slow older selection
            // must not replace the newer video when its asset eventually arrives.
            if !selection.thumbnail && selection.item.mediaType == .video,
               !claimLivePlayback(on: connection, viewerCookie: viewerCookie, photoID: selection.id) { return }
            let task = Task.detached(priority: .userInitiated) { [weak self] in
                let resolved: GalleryHTTPResponse
                do {
                    let query = selection.request.queryItems
                    resolved = try await photos.response(for: selection.item, thumbnail: selection.thumbnail,
                        input: WebStereoInput(rawValue: query["layout"] ?? "") ?? .auto, compact: query["preview"] == "compact")
                }
                catch {
                    Self.logger.notice("Web Share media preparation failed: \(error.localizedDescription, privacy: .private)")
                    let message: String
                    if let issue = error as? StereoPipelineError, selection.item.mediaType == .image {
                        switch issue {
                        case .spatialImagePairUnavailable: message = "The spatial photo has no readable left and right views."
                        case .photoDecodingFailed, .mediaDecodingFailed: message = "Photos could not supply a readable image for this preview."
                        default: message = "The iPhone could not render a stereo preview of this photo."
                        }
                    } else {
                        message = "The iPhone could not prepare this item."
                    }
                    resolved = GalleryHTTPResponse(422, message)
                }
                guard let self, !Task.isCancelled else { return }
                self.queue.async {
                    guard self.photoTasks[key] != nil, self.connections[key] != nil,
                          self.servingID != nil, self.photos === photos, self.isAuthorized(request: selection.request),
                          photos.sharedItem(selection.id) != nil else { connection.cancel(); return }
                    if let video = resolved.liveVideo {
                        self.photoTasks.removeValue(forKey: key)
                        self.sendLiveVideo(video, headOnly: false, on: connection, viewerCookie: viewerCookie, photoID: selection.id,
                                           startSeconds: selection.request.playbackStart, resolution: selection.request.videoResolution)
                    } else {
                        if self.liveConnection === connection {
                            // Video preparation failed. Release the encoder slot while returning the error.
                            self.liveConnection = nil
                            self.liveViewerCookie = nil
                            self.livePhotoID = nil
                        }
                        self.send(resolved, headOnly: false, on: connection, nextRequest: nextRequest)
                    }
                }
            }
            photoTasks[key] = (selection.id, task)
            return
        }
        if let video = response.liveVideo {
            sendLiveVideo(video, headOnly: headOnly, on: connection, viewerCookie: viewerCookie, startSeconds: response.startSeconds, resolution: response.resolution)
            return
        }
        var headers = response.headers
        if !response.omitContentLength && response.status != 204 { headers["Content-Length"] = String(response.length) }
        headers["Connection"] = nextRequest == nil ? "close" : "keep-alive"
        let lines = headers.map { "\($0.key): \($0.value)" }.joined(separator: "\r\n")
        let head = "HTTP/1.1 \(response.status) \(HTTPURLResponse.localizedString(forStatusCode: response.status))\r\n\(lines)\r\n\r\n"
        func sendNext(_ error: NWError?) {
            guard error == nil, connections[ObjectIdentifier(connection)] != nil else { connection.cancel(); return }
            if headOnly || response.body.remaining == 0 {
                // Keep a Photos transfer cancellable through its final write, before reusing the connection.
                photoTasks.removeValue(forKey: ObjectIdentifier(connection))
                if let nextRequest { nextRequest(); return }
                connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                                completion: .contentProcessed { _ in connection.cancel() })
                return
            }
            guard let data = try? response.body.read() else { connection.cancel(); return }
            connection.send(content: data, completion: .contentProcessed(sendNext))
        }
        connection.send(content: Data(head.utf8), completion: .contentProcessed(sendNext))
    }

    private func claimLivePlayback(on connection: NWConnection, viewerCookie: String?, photoID: UUID?) -> Bool {
        if let active = liveConnection, active !== connection {
            guard let viewerCookie, viewerCookie == liveViewerCookie else {
                send(GalleryHTTPResponse(409, "A viewer is already watching a video."), headOnly: false, on: connection)
                return false
            }
            cancelLivePlayback()
        }
        liveViewerCookie = viewerCookie
        liveConnection = connection
        livePhotoID = photoID
        return true
    }

    private func sendLiveVideo(_ video: LiveWebVideo, headOnly: Bool, on connection: NWConnection, viewerCookie: String?, photoID: UUID? = nil,
                               startSeconds: Double, resolution: WebVideoResolution) {
        if !headOnly, !claimLivePlayback(on: connection, viewerCookie: viewerCookie, photoID: photoID) { return }
        func headers(contentType: String, duration: Double? = nil) -> Data {
            let timeline = duration.map { "X-Video-Duration: \($0)\r\n" } ?? ""
            return Data("HTTP/1.1 200 OK\r\nContent-Type: \(contentType)\r\n\(timeline)Cache-Control: private, no-store\r\nAccept-Ranges: none\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n".utf8)
        }
        if headOnly {
            Task {
                let duration = try? await video.asset.load(.duration).seconds
                connection.send(content: headers(contentType: "video/mp4", duration: duration),
                                completion: .contentProcessed { _ in connection.cancel() })
            }
            return
        }
        // A seek or another selection can arrive while the old decoder and writer are
        // draining. Keep one conversion alive at a time, including across stop/start.
        let previous = liveTask
        liveTask = Task.detached(priority: .userInitiated) {
            defer { connection.cancel() }
            await previous?.value
            do {
                try Task.checkCancellation()
                let duration = try await video.asset.load(.duration).seconds
                guard startSeconds.isFinite, startSeconds >= 0, startSeconds < duration else {
                    try await Self.write(Data("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8), on: connection)
                    return
                }
                let audio = try await video.asset.loadTracks(withMediaType: .audio).first
                let codecs = resolution.encoding.codec + (audio == nil ? "" : ",mp4a.40.2")
                try await Self.write(headers(contentType: "video/mp4; codecs=\"\(codecs)\"", duration: duration), on: connection)
                try Task.checkCancellation()
                let encoder = LiveWebEncoder()
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { await encoder.produce(video, from: startSeconds, resolution: resolution) }
                    defer { group.cancelAll() }
                    for try await fragment in encoder.fragments {
                        try Task.checkCancellation()
                        var chunk = Data((String(fragment.count, radix: 16) + "\r\n").utf8)
                        chunk.append(fragment)
                        chunk.append(contentsOf: "\r\n".utf8)
                        try await Self.write(chunk, on: connection)
                        encoder.didSend(fragment.count)
                    }
                }
                try Task.checkCancellation()
                try await Self.write(Data("0\r\n\r\n".utf8), on: connection)
            } catch {
                // Closing without the final chunk signals an interrupted conversion to the player.
                if !Task.isCancelled { Self.logger.debug("Live Web Share ended: \(error.localizedDescription, privacy: .public)") }
            }
        }
    }

    private static func write(_ data: Data, on connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }

    private func logMemoryFootprint(_ label: String) {
        guard let bytes = Self.currentMemoryFootprintBytes() else {
            Self.logger.debug("\(label, privacy: .public) | memory footprint unavailable")
            return
        }

        let mbString = String(format: "%.1f", Double(bytes) / 1_048_576)
        Self.logger.notice("\(label, privacy: .public) | app footprintMB=\(mbString, privacy: .public)")
    }

    private static func currentMemoryFootprintBytes() -> UInt64? {
#if canImport(Darwin)
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kerr: kern_return_t = withUnsafeMutablePointer(to: &info) { infoPointer in
            infoPointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPointer in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPointer, &count)
            }
        }

        guard kerr == KERN_SUCCESS else {
            return nil
        }
        return info.phys_footprint
#else
        return nil
#endif
    }

    private func acquireScreenAwakeLockIfNeeded() {
        guard !holdsScreenAwakeLock else { return }
        holdsScreenAwakeLock = true
        ScreenAwakeManager.shared.acquire()
    }

    private func releaseScreenAwakeLockIfNeeded() {
        guard holdsScreenAwakeLock else { return }
        holdsScreenAwakeLock = false
        ScreenAwakeManager.shared.release()
    }

    private static func loadOrCreateAccessPIN() -> String {
        let defaults = UserDefaults.standard
        if let existingPIN = defaults.string(forKey: accessPINDefaultsKey),
           existingPIN.count == 4,
           existingPIN.allSatisfy(\.isNumber) {
            return existingPIN
        }

        let generatedPIN = generateAccessPIN()
        defaults.set(generatedPIN, forKey: accessPINDefaultsKey)
        return generatedPIN
    }

    private static func saveAccessPIN(_ pin: String) {
        UserDefaults.standard.set(pin, forKey: accessPINDefaultsKey)
    }

    private static func generateAccessPIN() -> String {
        String(format: "%04d", Int.random(in: 0...9999))
    }

    private static func authenticationCookieHeader(for token: String, secure: Bool) -> String {
        var attributes = "\(authCookieName)=\(token); Path=/; HttpOnly; SameSite=Lax"
        if secure {
            attributes += "; Secure"
        }
        return attributes
    }

    private static func clearAuthenticationCookieHeader(secure: Bool) -> String {
        var attributes = "\(authCookieName)=; Path=/; HttpOnly; SameSite=Lax; Max-Age=0"
        if secure {
            attributes += "; Secure"
        }
        return attributes
    }

    private static func makeHTTPSParameters() throws -> NWParameters {
        let identity = try loadTLSIdentity()
        let tlsOptions = NWProtocolTLS.Options()

        sec_protocol_options_set_min_tls_protocol_version(tlsOptions.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_local_identity(tlsOptions.securityProtocolOptions, identity)

        let parameters = NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
        parameters.allowLocalEndpointReuse = true
        parameters.includePeerToPeer = true
        return parameters
    }

    private static func loadTLSIdentity() throws -> sec_identity_t {
        guard let p12URL = Bundle.main.url(forResource: identityFilename, withExtension: identityExtension) else {
            throw NSError(
                domain: "GalleryWebServer",
                code: 1001,
                userInfo: [NSLocalizedDescriptionKey: "Missing bundled TLS identity."]
            )
        }

        let p12Data = try Data(contentsOf: p12URL)
        let options: [String: Any] = [
            kSecImportExportPassphrase as String: identityPassword
        ]

        var importedItems: CFArray?
        let status = SecPKCS12Import(p12Data as CFData, options as CFDictionary, &importedItems)

        guard status == errSecSuccess,
              let importedItems,
              let item = (importedItems as? [[String: Any]])?.first,
              let identityValue = item[kSecImportItemIdentity as String] else {
            throw NSError(
                domain: "GalleryWebServer",
                code: 1002,
                userInfo: [NSLocalizedDescriptionKey: "Could not load TLS identity from bundle."]
            )
        }

        let identity = identityValue as! SecIdentity
        return sec_identity_create(identity)! // swiftlint:disable:this force_unwrapping
    }

    private static func describe(error: Error) -> String {
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain {
            switch nsError.code {
            case 13:
                return "Permission denied while binding server ports 80/443."
            case 48:
                return "Ports 80/443 are already in use by another app."
            default:
                break
            }
        }

        return error.localizedDescription
    }

    private static func byteRange(from header: String, fileSize: Int64) -> ClosedRange<Int64>? {
        guard fileSize > 0 else {
            return nil
        }

        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("bytes=") else {
            return nil
        }

        let value = String(trimmed.dropFirst("bytes=".count))
        guard let firstRange = value.split(separator: ",").first else {
            return nil
        }

        let parts = firstRange.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else {
            return nil
        }

        if parts[0].isEmpty {
            guard let suffixLength = Int64(parts[1]), suffixLength > 0 else {
                return nil
            }

            let length = min(suffixLength, fileSize)
            let start = fileSize - length
            return start...(fileSize - 1)
        }

        guard let start = Int64(parts[0]), start >= 0, start < fileSize else {
            return nil
        }

        let end: Int64
        if parts[1].isEmpty {
            end = fileSize - 1
        } else {
            guard let parsedEnd = Int64(parts[1]), parsedEnd >= start else {
                return nil
            }
            end = min(parsedEnd, fileSize - 1)
        }

        return start...end
    }

    private static func contentType(for fileURL: URL) -> String? {
        let fileExtension = fileURL.pathExtension.lowercased()

        switch fileExtension {
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "heic", "heif": return "image/heic"
        case "webp": return "image/webp"
        case "mp4": return "video/mp4"
        case "mov": return "video/quicktime"
        case "m4v": return "video/x-m4v"
        default: return nil
        }
    }

    private static func encodedPathComponent(_ raw: String) -> String {
        raw.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? raw
    }

    /// Interfaces Web Share can bind to. `en0`-`en2` cover a normal Wi-Fi LAN; `bridge*`
    /// (usually `bridge100`) covers Personal Hotspot, where the phone is the router at
    /// 172.20.10.1 and `en0` carries no IPv4 address because it is enslaved to the bridge.
    /// Cellular (`pdp_ip*`) is excluded — it is not a local network.
    private static func isShareableInterfaceName(_ name: String) -> Bool {
        name == "en0" || name == "en1" || name == "en2" || name.hasPrefix("bridge")
    }

    static func localShareIPv4Address() -> String? {
#if canImport(Darwin)
        var ifaddrPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPointer) == 0, let firstAddress = ifaddrPointer else {
            return nil
        }
        defer {
            freeifaddrs(ifaddrPointer)
        }

        let preferredInterfaces = ["en0", "en1", "en2"]
        var candidates: [(name: String, ip: String)] = []

        var pointer = firstAddress
        while true {
            let interface = pointer.pointee
            guard let addressPointer = interface.ifa_addr else {
                if let next = interface.ifa_next {
                    pointer = next
                    continue
                }
                break
            }

            let family = addressPointer.pointee.sa_family
            let flags = Int32(interface.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isRunning = (flags & IFF_RUNNING) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0

            if family == UInt8(AF_INET), isUp, isRunning, !isLoopback, let nameCString = interface.ifa_name {
                let name = String(cString: nameCString)
                if isShareableInterfaceName(name) {
                    var address = addressPointer.pointee
                    var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))

                    let result = getnameinfo(
                        &address,
                        socklen_t(addressPointer.pointee.sa_len),
                        &hostBuffer,
                        socklen_t(hostBuffer.count),
                        nil,
                        0,
                        NI_NUMERICHOST
                    )

                    if result == 0 {
                        let ipAddress = String(cString: hostBuffer)
                        if ipAddress != "127.0.0.1", !ipAddress.hasPrefix("169.254.") {
                            candidates.append((name: name, ip: ipAddress))
                        }
                    }
                }
            }

            guard let next = interface.ifa_next else {
                break
            }
            pointer = next
        }

        if candidates.isEmpty {
            return nil
        }

        // Prefer a Wi-Fi LAN: a router-assigned private address is what other devices on the
        // same network expect to reach.
        for interfaceName in preferredInterfaces {
            if let match = candidates.first(where: { $0.name == interfaceName && isPrivateIPv4($0.ip) }) {
                return match.ip
            }
        }

        // Still prefer Wi-Fi when its address is outside RFC1918 (CGNAT 100.64/10 on some
        // carrier and venue networks), so an active LAN wins over the hotspot either way.
        for interfaceName in preferredInterfaces {
            if let match = candidates.first(where: { $0.name == interfaceName }) {
                return match.ip
            }
        }

        // Then Personal Hotspot, where clients joined to the phone reach the listener on the
        // bridge address. Tethering over USB/Bluetooth can leave Wi-Fi associated at the same
        // time, which is why this is ranked last rather than merged into the tiers above.
        return candidates.first(where: { isPrivateIPv4($0.ip) })?.ip ?? candidates.first?.ip
#else
        return nil
#endif
    }

    private static func isPrivateIPv4(_ address: String) -> Bool {
        let parts = address.split(separator: ".")
        guard parts.count == 4 else {
            return false
        }

        guard
            let first = Int(parts[0]),
            let second = Int(parts[1])
        else {
            return false
        }

        if first == 10 {
            return true
        }

        if first == 172, (16...31).contains(second) {
            return true
        }

        if first == 192, second == 168 {
            return true
        }

        return false
    }

    private static func accessPINHTML(message: String?, remainingAttempts: Int, publicShare: Bool) -> String {
        let sanitizedMessage = escapeHTML(message ?? "")
        let messageHTML: String
        if sanitizedMessage.isEmpty {
            messageHTML = ""
        } else {
            messageHTML = "<p class=\"message\">\(sanitizedMessage)</p>"
        }

        return """
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width,initial-scale=1" />
  <title>StereoShift Web Share</title>
  <style>
    :root {
      --bg: #060b1a;
      --bg2: #0c1630;
      --card: rgba(16, 26, 52, 0.86);
      --card-border: rgba(130, 165, 255, 0.26);
      --text: #eef3ff;
      --muted: #a9bbe7;
      --accent: #43d0ff;
      --accent2: #8d6bff;
      --danger: #ff8297;
      --shadow: 0 18px 42px rgba(0, 0, 0, 0.38);
    }

    @media (prefers-color-scheme: light) {
      :root {
        --bg: #eef4ff;
        --bg2: #dfe9ff;
        --card: rgba(255, 255, 255, 0.92);
        --card-border: rgba(79, 110, 180, 0.25);
        --text: #13213f;
        --muted: #4e648f;
        --accent: #2a96ff;
        --accent2: #6158ff;
        --danger: #df2f4d;
        --shadow: 0 14px 32px rgba(36, 62, 118, 0.16);
      }
    }

    :root[data-theme="dark"] {
      --bg: #060b1a;
      --bg2: #0c1630;
      --card: rgba(16, 26, 52, 0.86);
      --card-border: rgba(130, 165, 255, 0.26);
      --text: #eef3ff;
      --muted: #a9bbe7;
      --accent: #43d0ff;
      --accent2: #8d6bff;
      --danger: #ff8297;
      --shadow: 0 18px 42px rgba(0, 0, 0, 0.38);
    }

    :root[data-theme="light"] {
      --bg: #eef4ff;
      --bg2: #dfe9ff;
      --card: rgba(255, 255, 255, 0.92);
      --card-border: rgba(79, 110, 180, 0.25);
      --text: #13213f;
      --muted: #4e648f;
      --accent: #2a96ff;
      --accent2: #6158ff;
      --danger: #df2f4d;
      --shadow: 0 14px 32px rgba(36, 62, 118, 0.16);
    }

    * { box-sizing: border-box; }

    body {
      margin: 0;
      min-height: 100vh;
      display: grid;
      place-items: center;
      padding: 18px;
      color: var(--text);
      font-family: "SF Pro Text", "Segoe UI", -apple-system, BlinkMacSystemFont, sans-serif;
      background: radial-gradient(circle at 18% 10%, rgba(26, 42, 86, 0.8) 0%, transparent 36%),
                  radial-gradient(circle at 80% 0%, rgba(28, 23, 66, 0.8) 0%, transparent 34%),
                  linear-gradient(180deg, var(--bg) 0%, var(--bg2) 100%);
    }

    .card {
      width: min(460px, 100%);
      padding: 24px;
      border-radius: 18px;
      border: 1px solid var(--card-border);
      background: var(--card);
      box-shadow: var(--shadow);
      backdrop-filter: blur(12px);
    }

    h1 {
      margin: 0 0 8px;
      font-size: clamp(22px, 3vw, 30px);
      font-weight: 760;
      letter-spacing: 0.2px;
    }

    p {
      margin: 0;
      line-height: 1.45;
    }

    .subtitle {
      color: var(--muted);
      margin-bottom: 16px;
      font-size: 14px;
    }

    form {
      display: grid;
      gap: 10px;
    }

    label {
      font-size: 13px;
      color: #dce7ff;
    }

    input {
      width: 100%;
      padding: 12px 14px;
      border-radius: 12px;
      border: 1px solid rgba(146, 175, 247, 0.34);
      background: rgba(11, 17, 35, 0.72);
      color: var(--text);
      font-size: 22px;
      letter-spacing: 0.28em;
      text-align: center;
      outline: none;
    }

    input:focus {
      border-color: rgba(108, 202, 255, 0.72);
      box-shadow: 0 0 0 3px rgba(67, 208, 255, 0.2);
    }

    button {
      appearance: none;
      border: 0;
      border-radius: 12px;
      padding: 12px 16px;
      color: var(--text);
      font-size: 15px;
      font-weight: 650;
      cursor: pointer;
      background: linear-gradient(130deg, #1fb5ff 0%, #7664ff 100%);
      box-shadow: 0 8px 24px rgba(31, 181, 255, 0.34);
    }

    .hint {
      margin-top: 14px;
      font-size: 13px;
      color: var(--muted);
    }

    .message {
      margin-top: 14px;
      color: var(--danger);
      background: rgba(159, 19, 51, 0.28);
      border: 1px solid rgba(255, 115, 140, 0.44);
      padding: 10px 12px;
      border-radius: 10px;
      font-size: 13px;
    }

    .topbar {
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 12px;
      margin-bottom: 8px;
    }

    .theme {
      display: inline-flex;
      align-items: center;
      gap: 8px;
      font-size: 13px;
      color: var(--muted);
      user-select: none;
    }

    select {
      appearance: none;
      border: 1px solid rgba(146, 175, 247, 0.34);
      background: rgba(11, 17, 35, 0.12);
      color: var(--text);
      padding: 8px 12px;
      border-radius: 12px;
      font-size: 13px;
      cursor: pointer;
      outline: none;
    }

    select:focus {
      border-color: rgba(108, 202, 255, 0.72);
      box-shadow: 0 0 0 3px rgba(67, 208, 255, 0.2);
    }
  </style>
</head>
<body>
  <script>
    (function initTheme() {
      try {
        const key = 'stereoshift_theme_auth';
        const saved = localStorage.getItem(key) || 'system';
        const select = document.getElementById('theme');
        if (select) {
          select.value = saved;
          select.addEventListener('change', () => {
            const value = select.value || 'system';
            localStorage.setItem(key, value);
            apply(value);
          });
        }
        apply(saved);

        function apply(value) {
          if (value === 'system') {
            document.documentElement.removeAttribute('data-theme');
            return;
          }
          document.documentElement.setAttribute('data-theme', value);
        }
      } catch (_) {}
    })();
  </script>
  <section class="card">
    <div class="topbar">
      <h1>StereoShift Web Share</h1>
      <div class="theme">
        <span>Theme</span>
        <select id="theme" aria-label="Theme">
          <option value="system">System</option>
          <option value="dark">Dark</option>
          <option value="light">Light</option>
        </select>
      </div>
    </div>
    <p class="subtitle">Enter the 4-digit PIN shown in the app to continue.</p>
    <form method="\(publicShare ? "post" : "get")" action="\(authPath)" autocomplete="off">
      <label for="pin">Access PIN</label>
      <input id="pin" name="pin" inputmode="numeric" pattern="[0-9]{4}" maxlength="4" minlength="4" placeholder="0000" autofocus required />
      <button type="submit">Unlock</button>
    </form>
    <p class="hint">\(remainingAttempts) attempts remaining before Web Share stops.</p>
    \(messageHTML)
  </section>
</body>
</html>
"""
    }

    private static func httpUpgradeHTML(httpsURL: String) -> String {
        let safeURL = escapeHTML(httpsURL)
        return """
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width,initial-scale=1" />
  <title>StereoShift Web Share</title>
  <style>
    :root {
      --bg: #0b0f1a;
      --card: rgba(18, 24, 40, 0.92);
      --border: rgba(255, 255, 255, 0.16);
      --text: #eef3ff;
      --muted: rgba(238, 243, 255, 0.72);
      --accent: #43d0ff;
      --shadow: 0 18px 44px rgba(0, 0, 0, 0.44);
    }
    @media (prefers-color-scheme: light) {
      :root {
        --bg: #f2f6ff;
        --card: rgba(255, 255, 255, 0.96);
        --border: rgba(42, 63, 106, 0.18);
        --text: #13213f;
        --muted: rgba(19, 33, 63, 0.68);
        --accent: #2a96ff;
        --shadow: 0 16px 36px rgba(36, 62, 118, 0.16);
      }
    }
    * { box-sizing: border-box; }
    body {
      margin: 0;
      min-height: 100vh;
      display: grid;
      place-items: center;
      padding: 18px;
      font-family: "SF Pro Text", "Segoe UI", -apple-system, BlinkMacSystemFont, sans-serif;
      color: var(--text);
      background: radial-gradient(circle at 18% 10%, rgba(67, 208, 255, 0.18) 0%, transparent 40%),
                  radial-gradient(circle at 78% 0%, rgba(141, 107, 255, 0.16) 0%, transparent 38%),
                  linear-gradient(180deg, var(--bg) 0%, rgba(2, 6, 16, 1) 100%);
    }
    .card {
      width: min(720px, 100%);
      padding: 22px;
      border-radius: 18px;
      border: 1px solid var(--border);
      background: var(--card);
      box-shadow: var(--shadow);
      backdrop-filter: blur(12px);
    }
    h1 {
      margin: 0 0 10px;
      font-size: clamp(20px, 2.8vw, 28px);
      font-weight: 760;
      letter-spacing: 0.2px;
    }
    p { margin: 0; line-height: 1.5; color: var(--muted); }
    .grid {
      display: grid;
      grid-template-columns: 1fr;
      gap: 14px;
      margin-top: 14px;
    }
    .mock {
      border-radius: 14px;
      border: 1px solid rgba(255, 255, 255, 0.12);
      padding: 16px;
      background: rgba(0, 0, 0, 0.18);
      overflow: hidden;
    }
    .warn-title {
      display: flex;
      align-items: center;
      gap: 12px;
      font-weight: 720;
      color: var(--text);
      margin-bottom: 10px;
    }
    .triangle {
      width: 0;
      height: 0;
      border-left: 14px solid transparent;
      border-right: 14px solid transparent;
      border-bottom: 26px solid #ff5a72;
      position: relative;
      filter: drop-shadow(0 8px 18px rgba(255, 90, 114, 0.28));
    }
    .triangle:after {
      content: "!";
      position: absolute;
      left: -3px;
      top: 3px;
      font-size: 16px;
      font-weight: 900;
      color: white;
    }
    .steps {
      margin-top: 12px;
      display: grid;
      gap: 10px;
    }
    .step {
      display: grid;
      grid-template-columns: 26px 1fr;
      gap: 10px;
      align-items: start;
    }
    .badge {
      width: 26px;
      height: 26px;
      border-radius: 999px;
      display: grid;
      place-items: center;
      background: rgba(67, 208, 255, 0.18);
      border: 1px solid rgba(67, 208, 255, 0.36);
      color: var(--text);
      font-weight: 760;
      font-size: 13px;
    }
    .actions {
      display: flex;
      flex-wrap: wrap;
      gap: 10px;
      margin-top: 16px;
    }
    a.button {
      display: inline-flex;
      align-items: center;
      justify-content: center;
      gap: 10px;
      padding: 12px 16px;
      border-radius: 12px;
      text-decoration: none;
      color: var(--text);
      font-weight: 700;
      background: linear-gradient(130deg, #1fb5ff 0%, #7664ff 100%);
      box-shadow: 0 8px 24px rgba(31, 181, 255, 0.28);
    }
    .url {
      font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
      font-size: 12px;
      color: var(--muted);
      word-break: break-all;
      border: 1px solid rgba(255,255,255,0.14);
      padding: 10px 12px;
      border-radius: 12px;
      background: rgba(0,0,0,0.14);
    }
  </style>
</head>
<body>
  <section class="card">
    <h1>StereoShift Web Share</h1>
    <p>VR/AR viewing requires a secure (HTTPS) page. StereoShift uses a locally generated certificate, so your browser may show a warning the first time.</p>
    <div class="grid">
      <div class="mock" role="img" aria-label="Certificate warning instructions">
        <div class="warn-title">
          <span class="triangle" aria-hidden="true"></span>
          <span>Your connection is not private</span>
        </div>
        <p>This is expected for local IP sharing. To continue, open Advanced, then proceed to the site.</p>
        <div class="steps">
          <div class="step"><div class="badge">1</div><div><p>Tap <strong>Advanced</strong> (or similar) on the warning page.</p></div></div>
          <div class="step"><div class="badge">2</div><div><p>Tap <strong>Proceed</strong> to continue to the HTTPS site (it may say “unsafe”).</p></div></div>
        </div>
      </div>
      <div class="url">\(safeURL)</div>
    </div>
    <div class="actions">
      <a class="button" href="\(safeURL)">Open Secure Web Share</a>
    </div>
  </section>
</body>
</html>
"""
    }

    private static func escapeHTML(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    static func galleryHTML(offersPhotos: Bool, showPhotos: Bool, liveOnly: Bool) -> String {
        let title = liveOnly ? "StereoShift Live 3D" : showPhotos ? "iPhone Photos" : "StereoShift In-App Gallery"
        let subtitle = liveOnly ? "Watch the selected video as your iPhone converts it to 3D." : showPhotos
            ? "Open a photo or video to preview it in 3D." : "Browse your converted photos and videos."
        let navigation = liveOnly ? "" : """
        <nav class="sources" aria-label="Media source" \(offersPhotos ? "" : "hidden")>
          <a href="/" \(showPhotos ? "" : "aria-current=\"page\"")>In-App Gallery</a>
          <a href="/?source=photos" \(showPhotos ? "aria-current=\"page\"" : "")>iPhone Photos</a>
        </nav>
        """
        return """
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width,initial-scale=1" />
  <title>\(title)</title>
  <style>
    :root {
      --bg: #060b1a;
      --bg2: #0c1630;
      --bg-accent-a: #1a2a56;
      --bg-accent-b: #1c1742;
      --card: rgba(16, 26, 52, 0.72);
      --card-border: rgba(130, 165, 255, 0.22);
      --text: #eef3ff;
      --muted: #9cb2e5;
      --accent: #43d0ff;
      --accent2: #8d6bff;
      --danger: #ff5874;
      --shadow: 0 16px 44px rgba(0, 0, 0, 0.36);
      --btn-outline-bg: rgba(255, 255, 255, 0.03);
      --btn-outline-border: rgba(255, 255, 255, 0.2);
      --thumb-bg: linear-gradient(135deg, rgba(43, 61, 102, .62), rgba(28, 34, 58, .8));
      --overlay-bg: rgba(2, 6, 16, 0.9);
      --viewer-bg: rgba(14, 20, 38, 0.92);
      --viewer-border: rgba(143, 178, 255, 0.25);
      --viewer-divider: rgba(255, 255, 255, 0.08);
      --name-text: #dbe6ff;
      --viewer-title-text: #dce8ff;
      --viewer-time-text: #c7d7fb;
      --badge-bg: rgba(7, 12, 26, .75);
      --badge-border: rgba(255, 255, 255, .18);
      --badge-text: #eef3ff;
      --empty-border: rgba(174, 198, 255, .26);
      --empty-bg: rgba(255, 255, 255, 0.01);
      --error-text: #ffd8dd;
      --error-bg: rgba(159, 19, 51, 0.28);
      --error-border: rgba(255, 115, 140, 0.44);
      --dialog-backdrop: rgba(3, 7, 18, 0.74);
      --dialog-bg: rgba(17, 24, 43, 0.96);
      --dialog-border: rgba(152, 182, 255, 0.35);
      --dialog-text: #dce8ff;
    }

    :root[data-theme="light"] {
      --bg: #eef4ff;
      --bg2: #dfe9ff;
      --bg-accent-a: #bcd2ff;
      --bg-accent-b: #cfd9ff;
      --card: rgba(255, 255, 255, 0.9);
      --card-border: rgba(79, 110, 180, 0.25);
      --text: #13213f;
      --muted: #4e648f;
      --accent: #2a96ff;
      --accent2: #6158ff;
      --danger: #df2f4d;
      --shadow: 0 14px 32px rgba(36, 62, 118, 0.16);
      --btn-outline-bg: rgba(19, 33, 63, 0.03);
      --btn-outline-border: rgba(66, 90, 145, 0.28);
      --thumb-bg: linear-gradient(135deg, rgba(151, 177, 235, 0.58), rgba(225, 234, 255, 0.85));
      --overlay-bg: rgba(122, 138, 174, 0.52);
      --viewer-bg: rgba(249, 252, 255, 0.98);
      --viewer-border: rgba(80, 110, 180, 0.26);
      --viewer-divider: rgba(28, 43, 77, 0.12);
      --name-text: #1b2d52;
      --viewer-title-text: #1a2d55;
      --viewer-time-text: #39517e;
      --badge-bg: rgba(240, 246, 255, 0.95);
      --badge-border: rgba(80, 110, 180, 0.35);
      --badge-text: #1f3560;
      --empty-border: rgba(91, 122, 191, 0.35);
      --empty-bg: rgba(255, 255, 255, 0.52);
      --error-text: #9a1730;
      --error-bg: rgba(255, 209, 218, 0.74);
      --error-border: rgba(217, 88, 113, 0.45);
      --dialog-backdrop: rgba(72, 90, 128, 0.48);
      --dialog-bg: rgba(255, 255, 255, 0.98);
      --dialog-border: rgba(80, 110, 180, 0.25);
      --dialog-text: #20345e;
    }

    * { box-sizing: border-box; }

    body {
      margin: 0;
      color: var(--text);
      font-family: "SF Pro Text", "Segoe UI", -apple-system, BlinkMacSystemFont, sans-serif;
      background: radial-gradient(circle at 18% 10%, var(--bg-accent-a) 0%, transparent 36%),
                  radial-gradient(circle at 80% 0%, var(--bg-accent-b) 0%, transparent 34%),
                  linear-gradient(180deg, var(--bg) 0%, var(--bg2) 100%);
      min-height: 100vh;
    }

    .shell {
      max-width: 1120px;
      margin: 0 auto;
      padding: 28px 18px 54px;
    }

    .hero {
      display: flex;
      flex-wrap: wrap;
      gap: 14px;
      align-items: center;
      justify-content: space-between;
      background: var(--card);
      border: 1px solid var(--card-border);
      border-radius: 18px;
      padding: 18px;
      box-shadow: var(--shadow);
      backdrop-filter: blur(12px);
    }

    .title {
      margin: 0;
      font-weight: 760;
      letter-spacing: 0.2px;
      font-size: clamp(22px, 3vw, 30px);
    }

    .subtitle {
      margin: 6px 0 0;
      color: var(--muted);
      font-size: 14px;
    }

    .actions {
      display: flex;
      gap: 10px;
      flex-wrap: wrap;
      align-items: center;
    }

    .theme-picker[hidden] { display: none; }
    .sources { display: flex; flex-wrap: wrap; gap: 6px; margin-top: 18px; }
    .sources a { padding: 10px 16px; border: 1px solid var(--btn-outline-border); border-radius: 10px; color: var(--muted); text-decoration: none; font-weight: 600; }
    .sources a[aria-current] { color: var(--text); background: var(--card); border-color: var(--accent); }

    .theme-picker {
      display: flex;
      align-items: center;
      gap: 8px;
      color: var(--muted);
      font-size: 13px;
      font-weight: 600;
    }

    .theme-picker select {
      appearance: none;
      border: 1px solid var(--btn-outline-border);
      border-radius: 10px;
      padding: 8px 10px;
      background: var(--btn-outline-bg);
      color: var(--text);
      font-size: 13px;
      font-weight: 600;
      cursor: pointer;
    }

    .theme-picker select:focus {
      outline: none;
      border-color: rgba(67, 208, 255, 0.65);
      box-shadow: 0 0 0 3px rgba(67, 208, 255, 0.2);
    }

    button {
      appearance: none;
      border: 1px solid transparent;
      border-radius: 11px;
      padding: 10px 14px;
      color: var(--text);
      font-weight: 620;
      font-size: 14px;
      cursor: pointer;
      transition: transform .18s ease, opacity .18s ease, border-color .18s ease;
    }

    button:active { transform: translateY(1px); }

    .btn-primary {
      background: linear-gradient(130deg, #1fb5ff 0%, #7664ff 100%);
      box-shadow: 0 8px 24px rgba(31, 181, 255, 0.34);
    }

    .btn-outline {
      background: var(--btn-outline-bg);
      border-color: var(--btn-outline-border);
    }

    .hint {
      margin: 16px 0 0;
      color: var(--muted);
      font-size: 13px;
    }

    .grid {
      margin-top: 18px;
      display: grid;
      grid-template-columns: repeat(auto-fill, minmax(185px, 1fr));
      gap: 12px;
    }

    .card {
      background: var(--card);
      border: 1px solid var(--card-border);
      border-radius: 14px;
      overflow: hidden;
      box-shadow: var(--shadow);
      cursor: pointer;
      transition: transform .18s ease, border-color .18s ease;
      min-height: 212px;
      display: flex;
      flex-direction: column;
    }

    .card:hover {
      transform: translateY(-2px);
      border-color: rgba(164, 192, 255, 0.42);
    }

    .thumb {
      position: relative;
      width: 100%;
      aspect-ratio: 1 / 1;
      background: var(--thumb-bg);
      overflow: hidden;
    }

    .thumb img {
      width: 100%;
      height: 100%;
      object-fit: cover;
      display: block;
    }

    .thumb.unavailable::before {
      content: attr(data-icon);
      position: absolute;
      inset: 0;
      display: grid;
      place-items: center;
      color: var(--muted);
      font-size: 28px;
    }

    .badge {
      position: absolute;
      right: 8px;
      bottom: 8px;
      padding: 4px 8px;
      border-radius: 999px;
      font-size: 11px;
      font-weight: 700;
      color: var(--badge-text);
      background: var(--badge-bg);
      border: 1px solid var(--badge-border);
      backdrop-filter: blur(8px);
    }

    .meta {
      padding: 10px;
      display: grid;
      gap: 4px;
    }

    .meta .name {
      font-size: 13px;
      line-height: 1.3;
      word-break: break-all;
      color: var(--name-text);
    }

    .meta .date {
      font-size: 12px;
      color: var(--muted);
    }

    .overlay {
      position: fixed;
      inset: 0;
      display: none;
      place-items: center;
      padding: 18px;
      background: var(--overlay-bg);
      z-index: 40;
    }

    .overlay.show { display: grid; }

    .viewer {
      width: min(1080px, 100%);
      max-height: calc(100vh - 36px);
      border-radius: 16px;
      border: 1px solid var(--viewer-border);
      background: var(--viewer-bg);
      display: grid;
      grid-template-rows: auto 1fr auto;
      overflow: hidden;
      box-shadow: var(--shadow);
    }

    .viewer-head {
      display: flex;
      align-items: center;
      justify-content: space-between;
      padding: 10px 12px;
      border-bottom: 1px solid var(--viewer-divider);
      gap: 8px;
      flex-wrap: wrap;
    }

    .media-filter { margin: 12px 0; width: fit-content; }
    .sources[hidden], .media-filter[hidden], .step[hidden] { display: none; }
    .view-modes { display: inline-flex; flex-wrap: wrap; padding: 2px; border: 1px solid var(--viewer-divider); border-radius: 12px; }
    .view-modes button { padding: 7px 10px; background: transparent; }
    .view-modes [aria-pressed="true"] { background: var(--btn-outline-bg); box-shadow: inset 0 0 0 1px var(--viewer-divider); }
    .viewer-stage { position: relative; min-height: 0; overflow: auto; }
    .window-stereo { position: absolute; inset: 0; width: 100%; height: 100%; background: var(--bg); opacity: 0; pointer-events: none; }
    .window-stereo.presenting { opacity: 1; pointer-events: auto; }
    .viewer-navigation { display: flex; justify-content: center; gap: 12px; }
    .step { min-height: 44px; margin: 6px 0; padding: 0 16px; }
    .step:disabled { opacity: .4; }
    .viewer-actions { flex-wrap: wrap; }
    .viewer-title {
      font-size: 14px;
      color: var(--viewer-title-text);
      word-break: break-all;
    }

    .viewer-actions {
      display: flex;
      gap: 8px;
      align-items: center;
    }

    .viewer-time {
      font-size: 13px;
      color: var(--viewer-time-text);
      padding: 8px 12px 10px;
      white-space: nowrap;
      font-variant-numeric: tabular-nums;
      text-align: center;
    }

    .viewer-time.hidden {
      display: none;
    }

    .viewer-body {
      min-height: min(70vh, 700px);
      background: var(--bg);
      display: grid;
      place-items: center;
      overflow: auto;
      padding: 12px;
    }

    .viewer img,
    .viewer video {
      max-width: 100%;
      max-height: calc(100vh - 150px);
      width: auto;
      height: auto;
      display: block;
      border-radius: 10px;
    }

    .viewer video {
      width: 100%;
      object-fit: contain;
      max-height: min(70vh, calc(100vh - 150px));
    }

    .stream-controls:not([hidden]) { display: flex; align-items: center; gap: 10px; padding: 8px 12px 0; }
    .stream-controls input { min-width: 0; flex: 1; accent-color: var(--accent); }

    .viewer-foot {
      border-top: 1px solid var(--viewer-divider);
    }

    .empty {
      margin-top: 18px;
      color: var(--muted);
      text-align: center;
      border: 1px dashed var(--empty-border);
      border-radius: 12px;
      padding: 24px;
      background: var(--empty-bg);
    }

    .load-more-wrap {
      margin-top: 14px;
      display: flex;
      justify-content: center;
    }

    .error {
      margin-top: 14px;
      color: var(--error-text);
      background: var(--error-bg);
      border: 1px solid var(--error-border);
      padding: 10px 12px;
      border-radius: 10px;
      display: none;
    }

    .ui-dialog-backdrop {
      position: fixed;
      inset: 0;
      display: none;
      align-items: center;
      justify-content: center;
      padding: 20px;
      background: var(--dialog-backdrop);
      z-index: 90;
    }

    .ui-dialog-backdrop.show {
      display: flex;
    }

    .ui-dialog {
      width: min(560px, 100%);
      background: var(--dialog-bg);
      border: 1px solid var(--dialog-border);
      border-radius: 16px;
      box-shadow: var(--shadow);
      padding: 16px;
      display: grid;
      gap: 12px;
    }

    .ui-dialog-title {
      margin: 0;
      font-size: 18px;
      font-weight: 700;
    }

    .ui-dialog-message {
      font-size: 14px;
      color: var(--dialog-text);
      line-height: 1.45;
      white-space: pre-line;
    }

    .ui-dialog-actions {
      display: flex;
      justify-content: flex-end;
      gap: 8px;
    }

    @media (max-width: 620px) {
      .shell { padding: 18px 12px 28px; }
      .grid { grid-template-columns: repeat(2, minmax(0, 1fr)); }
      .viewer-body { min-height: 56vh; }
    }
  </style>
</head>
<body>
  <div class="shell">
    <section class="hero">
      <div>
        <h1 class="title">\(title)</h1>
        <p class="subtitle">\(subtitle)</p>
      </div>
      <div class="actions">
        <div class="theme-picker">
          <label for="themeSelector">Theme</label>
          <select id="themeSelector" aria-label="Theme">
            <option value="dark" selected>Dark</option>
            <option value="light">Light</option>
          </select>
        </div>
        <button id="refreshButton" class="btn-outline">Refresh</button>
      </div>
    </section>

    \(navigation)
    <button id="liveButton" class="btn-primary" hidden>Watch Live 3D</button>
    <label class="theme-picker media-filter" \(liveOnly ? "hidden" : "")>Show
      <select id="mediaFilter" aria-label="Filter media">
        <option value="">All media</option><option value="image">Photos</option><option value="video">Videos</option>
      </select>
    </label>
    <div id="errorBanner" class="error"></div>

    <div id="grid" class="grid"></div>
    <div id="emptyState" class="empty" style="display:none;">No items in In-App Gallery yet.</div>

    <div class="load-more-wrap">
      <button id="loadMoreButton" class="btn-outline" style="display:none;">Load More</button>
    </div>
  </div>

  <div id="overlay" class="overlay" aria-hidden="true">
    <div class="viewer">
      <div class="viewer-head">
        <div id="viewerTitle" class="viewer-title"></div>
        <div class="viewer-actions">
          <label class="theme-picker" id="videoResolutionLabel" hidden>Max resolution per eye
            <select id="videoResolution">
              <option value="original">Original</option>
              <option value="720">720p</option>
              <option value="1080">1080p</option>
              <option value="1440">2K (1440p)</option>
            </select>
          </label>
          \(showPhotos ? """
          <label class="theme-picker">Input layout
            <select id="inputLayout">
              <option value="auto">Auto-detect</option>
              <option value="sideBySide">Side-by-side</option>
              <option value="mono">2D</option>
            </select>
          </label>
          """ : "")
          <div class="view-modes" role="group" aria-label="Viewing mode">
            <button id="sbsButton" aria-pressed="true">Side by side</button>
            <button id="windowButton" aria-pressed="false" title="Inline stereo in a browser window">Inline-Stereo</button>
            <button id="arButton" aria-pressed="false" title="View in 3D with your room visible">Immersive-AR</button>
            <button id="vrButton" aria-pressed="false" title="View in a virtual environment">Immersive-VR</button>
          </div>
          <button id="closeButton" class="btn-outline">Close</button>
        </div>
      </div>
      <div class="viewer-stage">
        <div id="viewerBody" class="viewer-body"></div>
      </div>
      <div class="viewer-foot">
        <div class="viewer-navigation" role="group" aria-label="Media navigation">
          <button id="previousItem" class="step btn-outline" aria-label="Previous item" hidden>‹ Previous</button>
          <button id="nextItem" class="step btn-outline" aria-label="Next item" hidden>Next ›</button>
        </div>
        <div id="directControls" class="stream-controls" hidden>
          <button id="directPlay" class="btn-outline">Play</button>
          <input id="directSeek" type="range" min="0" max="0" step="0.05" value="0" aria-label="Playback position">
        </div>
        <div id="viewerTime" class="viewer-time hidden">00:00 / 00:00</div>
      </div>
    </div>
  </div>

  <div id="uiDialogBackdrop" class="ui-dialog-backdrop" aria-hidden="true">
    <div class="ui-dialog" role="dialog" aria-modal="true" aria-labelledby="uiDialogTitle" aria-describedby="uiDialogMessage">
      <h2 id="uiDialogTitle" class="ui-dialog-title">Notice</h2>
      <div id="uiDialogMessage" class="ui-dialog-message"></div>
      <div class="ui-dialog-actions">
        <button id="uiDialogClose" class="btn-primary">Close</button>
      </div>
    </div>
  </div>

  <script>
    const state = {
      offset: 0,
      limit: 120,
      hasMore: false,
      activeItem: null,
      items: [],
      index: -1,
      kind: ''

    };

    const source = '\(showPhotos ? "photos" : "gallery")';
    const sourceNav = document.querySelector('nav.sources');
    const liveButton = document.getElementById('liveButton');
    liveButton.onclick = () => openViewer({ id: 'Live 3D Video', type: 'video', mediaPath: state.livePath, live: true });
    const grid = document.getElementById('grid');
    const emptyState = document.getElementById('emptyState');
    const loadMoreButton = document.getElementById('loadMoreButton');
    const refreshButton = document.getElementById('refreshButton');
    const themeSelector = document.getElementById('themeSelector');
    const errorBanner = document.getElementById('errorBanner');

    const themeStorageKey = 'stereoshift_webshare_theme';

    const overlay = document.getElementById('overlay');
    const viewerTitle = document.getElementById('viewerTitle');
    const viewerTime = document.getElementById('viewerTime');
    const viewerBody = document.getElementById('viewerBody');
    const closeButton = document.getElementById('closeButton');
    const arButton = document.getElementById('arButton');
    const vrButton = document.getElementById('vrButton');
    const windowButton = document.getElementById('windowButton');
    let previewVideoElement = null;
    let previewRequest = null;
    let previewURL = null;
    let previewReady = false;
    const sbsButton = document.getElementById('sbsButton');
    const previousButton = document.getElementById('previousItem');
    const nextButton = document.getElementById('nextItem');
    const filter = document.getElementById('mediaFilter');

    filter.addEventListener('change', () => { state.kind = filter.value; resetAndLoad(); });
    previousButton.onclick = () => navigateItem(-1);
    nextButton.onclick = () => navigateItem(1);
    sbsButton.onclick = endViewerXR;
    document.addEventListener('keydown', event => {
      if (!state.activeItem || dialogBackdrop.classList.contains('show') ||
          event.target.closest('input, select, video, textarea') || event.altKey || event.metaKey || event.ctrlKey) return;
      if (event.key === 'ArrowLeft' || event.key === 'ArrowRight') {
        event.preventDefault();
        navigateItem(event.key === 'ArrowLeft' ? -1 : 1);
      }
    });

    refreshButton.addEventListener('click', () => resetAndLoad());
    loadMoreButton.addEventListener('click', () => loadItems());
    closeButton.addEventListener('click', closeViewer);
    overlay.addEventListener('click', (event) => {
      if (event.target === overlay) {
        closeViewer();
      }
    });

    function savedViewerZoom() {
      try {
        const value = parseFloat(sessionStorage.getItem('stereoshift_viewer_zoom'));
        if (Number.isFinite(value)) return clamp(value, .55, 2.8);
      } catch (_) {}
      return 1;
    }

    const xrRuntime = {
      session: null,
      mode: null,
      get inline() { return this.mode === 'inline'; },
      refSpace: null,
      canvas: null,
      gl: null,
      program: null,
      positionBuffer: null,
      texCoordBuffer: null,
      positionLocation: null,
      texCoordLocation: null,
      textureLocation: null,
      eyeLocation: null,
      mvpLocation: null,
      vertexCount: 0,
      texture: null,
      overlayPositionBuffer: null,
      overlayTexCoordBuffer: null,
      overlayVertexCount: 0,
      overlayTexture: null,
      overlayCanvas: null,
      overlayContext: null,
      overlayNeedsUpload: false,
      overlayLastText: '',
      mediaElement: null,
      projectionBinding: null,
      projectionFramebuffer: null,
      videoFrameCallback: null,
      presentedFrames: null,
      sourceType: null,
      planeDistance: 3.0,
      zoom: savedViewerZoom(),
      leftLatch: 0,
      hoverMask: 0,
      mediaWidth: 3.6, mediaHeight: 2,
      scrub: null, nextToolbarRefresh: 0,
      rightStickSeekLatch: 0,
      rightStickButtonPressed: false,
      lastXRFrameTimeSec: 0
    };

    const dialogBackdrop = document.getElementById('uiDialogBackdrop');
    const dialogTitle = document.getElementById('uiDialogTitle');
    const dialogMessage = document.getElementById('uiDialogMessage');
    const dialogCloseButton = document.getElementById('uiDialogClose');

    dialogCloseButton.addEventListener('click', hideDialog);
    dialogBackdrop.addEventListener('click', (event) => {
      if (event.target === dialogBackdrop) {
        hideDialog();
      }
    });

    function normalizeTheme(value) {
      if (value === 'default-dark') {
        return 'dark';
      }
      if (value === 'light' || value === 'dark') {
        return value;
      }
      return 'dark';
    }

    function applyTheme(themeValue) {
      const normalized = normalizeTheme(themeValue);
      document.documentElement.setAttribute('data-theme', normalized);
      if (themeSelector) {
        themeSelector.value = normalized;
      }
    }

    function loadThemePreference() {
      try {
        return normalizeTheme(localStorage.getItem(themeStorageKey));
      } catch (_) {
        return 'dark';
      }
    }

    function saveThemePreference(themeValue) {
      try {
        localStorage.setItem(themeStorageKey, normalizeTheme(themeValue));
      } catch (_) {
      }
    }

    if (themeSelector) {
      themeSelector.addEventListener('change', () => {
        const selectedTheme = normalizeTheme(themeSelector.value);
        applyTheme(selectedTheme);
        saveThemePreference(selectedTheme);
      });
    }

    async function maybeRedirectToSecureVR() {
      if (window.isSecureContext || window.location.protocol !== 'http:') {
        return;
      }

      if (!navigator.xr || typeof navigator.xr.isSessionSupported !== 'function') {
        return;
      }

      let xrLooksSupported = false;
      try {
        xrLooksSupported = await navigator.xr.isSessionSupported('immersive-ar');
      } catch (_) {
        xrLooksSupported = false;
      }

      if (!xrLooksSupported) {
        return;
      }

      const secureURL = new URL(window.location.href);
      secureURL.protocol = 'https:';
      window.location.replace(secureURL.toString());
    }

    applyTheme(loadThemePreference());
    maybeRedirectToSecureVR();

    function showDialog(message, title = 'Notice') {
      dialogTitle.textContent = title;
      dialogMessage.textContent = message;
      dialogBackdrop.classList.add('show');
      dialogBackdrop.setAttribute('aria-hidden', 'false');
    }

    function hideDialog() {
      dialogBackdrop.classList.remove('show');
      dialogBackdrop.setAttribute('aria-hidden', 'true');
    }

    function syncNavigation() {
      const listed = state.index >= 0;
      previousButton.hidden = nextButton.hidden = !listed;
      previousButton.disabled = !listed || state.index === 0;
      nextButton.disabled = !listed || (state.index + 1 >= state.items.length && !state.hasMore);
      if (xrRuntime.gl) updateXRToolbar(viewerTime.classList.contains('hidden') ? '' : viewerTime.textContent);
    }

    async function navigateItem(direction) {
      const current = state.activeItem;
      const index = state.index + direction;
      if (!current || state.index < 0 || index < 0) return;
      if (index >= state.items.length && state.hasMore) await loadItems();
      if (state.activeItem === current && state.items[index]) openViewer(state.items[index]);
    }

    function createShader(gl, type, source) {
      const shader = gl.createShader(type);
      gl.shaderSource(shader, source);
      gl.compileShader(shader);

      if (!gl.getShaderParameter(shader, gl.COMPILE_STATUS)) {
        const info = gl.getShaderInfoLog(shader) || 'Unknown shader compile failure.';
        gl.deleteShader(shader);
        throw new Error(info);
      }

      return shader;
    }

    function createProgram(gl, vertexSource, fragmentSource) {
      const vertexShader = createShader(gl, gl.VERTEX_SHADER, vertexSource);
      const fragmentShader = createShader(gl, gl.FRAGMENT_SHADER, fragmentSource);
      const program = gl.createProgram();
      gl.attachShader(program, vertexShader);
      gl.attachShader(program, fragmentShader);
      gl.linkProgram(program);

      if (!gl.getProgramParameter(program, gl.LINK_STATUS)) {
        const info = gl.getProgramInfoLog(program) || 'Unknown program link failure.';
        gl.deleteProgram(program);
        throw new Error(info);
      }

      gl.deleteShader(vertexShader);
      gl.deleteShader(fragmentShader);
      return program;
    }

    function mediaEyeAspect(source) {
      if (!source || !source.element) {
        return 16 / 9;
      }

      if (source.type === 'video') {
        const width = source.element.videoWidth || 0;
        const height = source.element.videoHeight || 0;
        if (width > 0 && height > 0) {
          return (width / height) / 2;
        }
      } else {
        const width = source.element.naturalWidth || source.element.width || 0;
        const height = source.element.naturalHeight || source.element.height || 0;
        if (width > 0 && height > 0) {
          return (width / height) / 2;
        }
      }

      return 16 / 9;
    }

    function mat4Multiply(a, b) {
      const out = new Float32Array(16);
      for (let c = 0; c < 4; c += 1) {
        for (let r = 0; r < 4; r += 1) {
          out[c * 4 + r] =
            a[0 * 4 + r] * b[c * 4 + 0] +
            a[1 * 4 + r] * b[c * 4 + 1] +
            a[2 * 4 + r] * b[c * 4 + 2] +
            a[3 * 4 + r] * b[c * 4 + 3];
        }
      }
      return out;
    }

    function mat4Translation(x, y, z) {
      return new Float32Array([
        1, 0, 0, 0,
        0, 1, 0, 0,
        0, 0, 1, 0,
        x, y, z, 1
      ]);
    }

    function mat4Scale(x, y, z) {
      return new Float32Array([
        x, 0, 0, 0,
        0, y, 0, 0,
        0, 0, z, 0,
        0, 0, 0, 1
      ]);
    }

    function clamp(value, min, max) {
      return Math.max(min, Math.min(max, value));
    }

    function applyDeadzone(value, deadzone) {
      const abs = Math.abs(value);
      if (abs <= deadzone) {
        return 0;
      }
      const normalized = (abs - deadzone) / (1 - deadzone);
      return Math.sign(value) * normalized;
    }

    function quadPositions(halfWidth, halfHeight) {
      const top = halfHeight;
      const bottom = -halfHeight;
      return new Float32Array([
        -halfWidth, bottom, 0,
         halfWidth, bottom, 0,
        -halfWidth, top, 0,
         halfWidth, bottom, 0,
         halfWidth, top, 0,
        -halfWidth, top, 0
      ]);
    }

    function drawRoundedRectPath(context, x, y, width, height, radius) {
      const r = Math.max(0, Math.min(radius, width * 0.5, height * 0.5));
      context.beginPath();
      context.moveTo(x + r, y);
      context.lineTo(x + width - r, y);
      context.arcTo(x + width, y, x + width, y + r, r);
      context.lineTo(x + width, y + height - r);
      context.arcTo(x + width, y + height, x + width - r, y + height, r);
      context.lineTo(x + r, y + height);
      context.arcTo(x, y + height, x, y + height - r, r);
      context.lineTo(x, y + r);
      context.arcTo(x, y, x + r, y, r);
      context.closePath();
    }

    // Canvas coordinates are per eye. Drawing and controller targeting use the same rectangles.
    const panel = {width: 2.1, gap: .18, pixels: 512, rows: 160};
    const panelHeight = panel.width * panel.rows / panel.pixels;
    const playControl = 3, seekControl = 4, videoSurface = 5;
    const seekArea = {x: 120, y: 4, w: 388, h: 66};
    const railStart = seekArea.x + 12, railEnd = seekArea.x + seekArea.w - 12;
    function navigationRow(y) {
      return ['‹  Previous', 'Side by side', 'Next  ›'].map((label, id) => ({
        id, label, x: id * panel.pixels / 3 + 4, y, w: panel.pixels / 3 - 8, h: 64
      }));
    }
    const photoButtons = navigationRow(8);
    const videoButtons = [...navigationRow(88), {id: playControl, x: 4, y: 4, w: 108, h: 66}];

    function toolbarCenterY() {
      const height = xrRuntime.videoLayer?.height ?? xrRuntime.mediaHeight * xrRuntime.zoom;
      return -height / 2 - panel.gap - panelHeight / 2;
    }

    function playbackTimeline(video) {
      const stream = livePlayback?.video === video ? livePlayback : null;
      return {position: stream ? stream.position : video.currentTime, duration: stream?.duration || video.duration};
    }

    function updateXRToolbar(message) {
      const {overlayCanvas: canvas, overlayContext: context, mediaElement, sourceType, hoverMask, scrub} = xrRuntime;
      if (!context || xrRuntime.inline) return;
      const video = sourceType === 'video' ? mediaElement : null;
      const buttons = video ? videoButtons : photoButtons;
      const timeline = video && playbackTimeline(video);
      const seekable = Number.isFinite(timeline?.duration) && timeline.duration > 0;
      const fraction = seekable ? clamp(scrub?.fraction ?? timeline.position / timeline.duration, 0, 1) : 0;
      const thumb = Math.round(railStart + fraction * (railEnd - railStart));
      const time = video ? formatVideoTime(scrub && seekable ? fraction * timeline.duration : timeline.position) +
        ' / ' + (seekable ? formatVideoTime(timeline.duration) : '…') : message;
      const key = [sourceType, time, thumb, seekable, video?.paused, previousButton.disabled, nextButton.disabled, hoverMask].join('|');
      if (key === xrRuntime.overlayLastText) return;
      xrRuntime.overlayLastText = key;
      context.clearRect(0, 0, canvas.width, canvas.height);
      context.textAlign = 'center';
      context.textBaseline = 'middle';
      context.font = '600 21px sans-serif';
      for (let eye = 0; eye < 2; eye++) {
        context.save();
        context.translate(eye * panel.pixels, 0);
        for (const button of buttons) {
          drawRoundedRectPath(context, button.x, button.y, button.w, button.h, 12);
          context.fillStyle = hoverMask & (1 << button.id) ? '#285ea5' : 'rgba(12,18,30,.94)';
          context.fill();
          const disabled = button.id === 0 && previousButton.disabled || button.id === 2 && nextButton.disabled;
          context.fillStyle = disabled ? '#838992' : 'white';
          context.fillText(button.label ?? (video?.paused ? 'Play' : 'Pause'), button.x + button.w / 2, button.y + button.h / 2);
        }
        if (video) {
          drawRoundedRectPath(context, seekArea.x, seekArea.y, seekArea.w, seekArea.h, 12);
          context.fillStyle = hoverMask & (1 << seekControl) ? '#24456a' : 'rgba(12,18,30,.94)';
          context.fill();
          context.fillStyle = 'white';
          context.fillText(time, (railStart + railEnd) / 2, 23);
          context.fillStyle = '#738297';
          context.fillRect(railStart, 48, railEnd - railStart, 6);
          if (seekable) {
            context.fillStyle = '#8ccaff';
            context.fillRect(railStart, 48, thumb - railStart, 6);
            context.beginPath();
            context.arc(thumb, 51, 7, 0, 2 * Math.PI);
            context.fill();
          }
        } else if (message) {
          context.fillStyle = 'white';
          context.fillText(message, panel.pixels / 2, 110);
        }
        context.restore();
      }
      xrRuntime.overlayNeedsUpload = true;
    }

    function formatVideoTime(seconds) {
      if (!Number.isFinite(seconds) || seconds < 0) {
        return '--:--';
      }

      const total = Math.floor(seconds);
      const hours = Math.floor(total / 3600);
      const minutes = Math.floor((total % 3600) / 60);
      const secs = total % 60;

      const mm = String(minutes).padStart(2, '0');
      const ss = String(secs).padStart(2, '0');

      if (hours > 0) {
        return `${hours}:${mm}:${ss}`;
      }

      return `${mm}:${ss}`;
    }

    function hideVideoTimeLabel() {
      directControls.hidden = true;
      viewerTime.classList.add('hidden');
      viewerTime.textContent = '00:00 / 00:00';
    }

    function showVideoTimeLabel() {
      viewerTime.classList.remove('hidden');
    }

    function updateVideoTimeLabel(video) {
      if (!video) {
        hideVideoTimeLabel();
        return;
      }

      if (video !== previewVideoElement && video !== xrRuntime.mediaElement) return;
      showVideoTimeLabel();
      directControls.hidden = !xrRuntime.inline && video.controls !== false;
      const {position, duration: length} = playbackTimeline(video);
      const current = formatVideoTime(position || 0);
      const total = Number.isFinite(length) ? formatVideoTime(length) : '…';
      if (!directControls.hidden) {
        directSeek.disabled = !Number.isFinite(length) || length <= 0;
        directSeek.max = directSeek.disabled ? 0 : length;
        if (!directSeek.matches(':active')) directSeek.value = position;
        directPlay.textContent = video.paused ? 'Play' : 'Pause';
      }
      const labelText = `${current} / ${total}`;
      viewerTime.textContent = labelText;
      updateXRToolbar(labelText);
    }

    function seekVideoBy(secondsDelta) {
      if (xrRuntime.sourceType !== 'video' || !xrRuntime.mediaElement) {
        return;
      }

      const video = xrRuntime.mediaElement;
      if (livePlayback?.video === video) {
        livePlayback.seek(livePlayback.position + secondsDelta);
        return;
      }
      if (!Number.isFinite(video.duration) || video.duration <= 0) {
        return;
      }

      const nextTime = clamp(video.currentTime + secondsDelta, 0, video.duration);
      video.currentTime = nextTime;
      updateVideoTimeLabel(video);
    }

    function toggleVideoPlaybackFromController() {
      if (xrRuntime.sourceType !== 'video' || !xrRuntime.mediaElement) {
        return;
      }

      const video = xrRuntime.mediaElement;
      if (video.ended && livePlayback?.video === video) {
        livePlayback.seek(0, true);
      } else if (video.paused) {
        video.play().catch(() => {});
      } else {
        video.pause();
      }

      updateVideoTimeLabel(video);
    }

    function rightControllerGamepad(frame) {
      const inputSources = frame.session.inputSources || [];
      for (const source of inputSources) {
        if (source.handedness === 'right' && source.gamepad) {
          return source.gamepad;
        }
      }
      return null;
    }

    function gamepadButtonPressed(gamepad, indices) {
      if (!gamepad || !Array.isArray(gamepad.buttons)) {
        return false;
      }
      for (const index of indices) {
        const button = gamepad.buttons[index];
        if (button && button.pressed) {
          return true;
        }
      }
      return false;
    }

    function updateXRControllerInputs(frameTimeSec, frame) {
      if (!xrRuntime.session) {
        return;
      }

      const dt = xrRuntime.lastXRFrameTimeSec > 0
        ? Math.max(0, Math.min(0.05, frameTimeSec - xrRuntime.lastXRFrameTimeSec))
        : (1 / 72);
      xrRuntime.lastXRFrameTimeSec = frameTimeSec;

      const left = Array.from(frame.session.inputSources).find(input => input.handedness === 'left')?.gamepad;
      const axis = left?.axes.length >= 4 ? left.axes[2] : left?.axes[0] || 0;
      if (Math.abs(axis) < .35) xrRuntime.leftLatch = 0;
      else if (Math.abs(axis) > .78 && xrRuntime.leftLatch !== Math.sign(axis)) {
        xrRuntime.leftLatch = Math.sign(axis);
        navigateItem(xrRuntime.leftLatch);
      }
      const gamepad = rightControllerGamepad(frame);
      if (!gamepad) {
        xrRuntime.rightStickSeekLatch = 0;
        xrRuntime.rightStickButtonPressed = false;
        return;
      }

      const axes = Array.isArray(gamepad.axes) ? gamepad.axes : [];
      let rawX = 0;
      let rawY = 0;

      if (axes.length >= 4) {
        rawX = axes[2] ?? 0;
        rawY = axes[3] ?? 0;
      } else if (axes.length >= 2) {
        rawX = axes[0] ?? 0;
        rawY = axes[1] ?? 0;
      }

      const stickX = applyDeadzone(rawX, 0.14);
      const stickY = applyDeadzone(rawY, 0.14);
      const rawAbsX = Math.abs(rawX);
      const rawAbsY = Math.abs(rawY);
      const absX = Math.abs(stickX);
      const intentMargin = 0.14;
      const horizontalIntent = rawAbsX > 0.18 && rawAbsX >= (rawAbsY + intentMargin);
      const verticalIntent = rawAbsY > 0.18 && rawAbsY >= (rawAbsX + intentMargin);

      if (xrRuntime.sourceType === 'video' && !livePlayback && horizontalIntent && rawAbsX < 0.68) {
        const video = xrRuntime.mediaElement;
        const duration = Number.isFinite(video?.duration) && video.duration > 0 ? video.duration : 120;
        const scrubSpeed = clamp(duration * 0.18, 10, 90);
        seekVideoBy(stickX * scrubSpeed * dt);
        xrRuntime.rightStickSeekLatch = 0;
      } else if (horizontalIntent) {
        const seekThreshold = 0.78;
        const releaseThreshold = 0.32;
        let direction = 0;
        if (stickX >= seekThreshold) {
          direction = 1;
        } else if (stickX <= -seekThreshold) {
          direction = -1;
        }

        if (direction !== 0 && xrRuntime.rightStickSeekLatch !== direction) {
          if (xrRuntime.sourceType === 'image') navigateItem(direction);
          else seekVideoBy(direction * 10);
          xrRuntime.rightStickSeekLatch = direction;
        }

        if (absX <= releaseThreshold) {
          xrRuntime.rightStickSeekLatch = 0;
        }
      } else {
        xrRuntime.rightStickSeekLatch = 0;
      }

      if (verticalIntent) {
        const zoomSpeed = 1.05;
        xrRuntime.zoom = clamp(xrRuntime.zoom + (-stickY * zoomSpeed * dt), 0.55, 2.8);
      }

      const stickClickPressed = gamepadButtonPressed(gamepad, [3]);
      if (stickClickPressed && !xrRuntime.rightStickButtonPressed) {
        toggleVideoPlaybackFromController();
      }
      xrRuntime.rightStickButtonPressed = stickClickPressed;
    }

    // Draw a narrow solid beam and a tip in controller space. The last component
    // selects the distance along the tracked ray, so both eyes see one world-space pointer.
    function makePointerRenderer(gl) {
      const program = createProgram(gl,
        'attribute vec4 point; uniform mat4 mvp; uniform float distanceToTip; void main(){ gl_Position=mvp*vec4(point.xyz-vec3(0.,0.,point.w*distanceToTip),1.); }',
        'precision mediump float; uniform vec3 color; void main(){ gl_FragColor=vec4(color,1.); }');
      const vertices = [];
      const sides = 8;
      function ring(i, radius, t) {
        const a = i * 2 * Math.PI / sides;
        return [radius * Math.cos(a), radius * Math.sin(a), 0, t];
      }
      for (let i = 0; i < sides; i++) {
        const a = ring(i, .003, 0), b = ring(i+1, .003, 0);
        const c = ring(i, .003, 1), d = ring(i+1, .003, 1);
        const e = ring(i, .022, 1), f = ring(i+1, .022, 1);
        vertices.push(...a,...b,...c, ...b,...d,...c, ...e,...f,0,0,.022,1, ...f,...e,0,0,-.022,1);
      }
      const buffer = gl.createBuffer();
      gl.bindBuffer(gl.ARRAY_BUFFER, buffer);
      gl.bufferData(gl.ARRAY_BUFFER, new Float32Array(vertices), gl.STATIC_DRAW);
      return { program, buffer, count: vertices.length / 4, point: gl.getAttribLocation(program,'point'),
        mvp: gl.getUniformLocation(program,'mvp'), length: gl.getUniformLocation(program,'distanceToTip'),
        color: gl.getUniformLocation(program,'color') };
    }

    function drawXRPointers(gl, viewProjection, pointers) {
      if (!pointers.length) return;
      const pen = xrRuntime.pointerRenderer;
      gl.useProgram(pen.program);
      gl.disableVertexAttribArray(xrRuntime.positionLocation);
      gl.disableVertexAttribArray(xrRuntime.texCoordLocation);
      gl.bindBuffer(gl.ARRAY_BUFFER, pen.buffer);
      gl.enableVertexAttribArray(pen.point);
      gl.vertexAttribPointer(pen.point, 4, gl.FLOAT, false, 0, 0);
      for (const pointer of pointers) {
        gl.uniformMatrix4fv(pen.mvp, false, mat4Multiply(viewProjection, pointer.matrix));
        gl.uniform1f(pen.length, pointer.length);
        if (pointer.control >= 0) gl.uniform3f(pen.color, 1, .73, .12);
        else gl.uniform3f(pen.color, .08, .84, .98);
        gl.drawArrays(gl.TRIANGLES, 0, pen.count);
      }
      gl.disableVertexAttribArray(pen.point);
    }

    function setupXRRenderer(gl) {
      const vertexShader = `
        attribute vec3 a_position;
        attribute vec2 a_texCoord;
        uniform mat4 u_mvp;
        varying mediump vec2 v_uv;
        void main() {
          v_uv = a_texCoord;
          gl_Position = u_mvp * vec4(a_position, 1.0);
        }
      `;

      const fragmentShader = `
        precision mediump float;
        varying mediump vec2 v_uv;
        uniform sampler2D u_texture;
        uniform float u_eye;
        void main() {
          float x = (u_eye < 0.5) ? (v_uv.x * 0.5) : (0.5 + v_uv.x * 0.5);
          vec2 uv = vec2(x, v_uv.y);
          gl_FragColor = texture2D(u_texture, uv);
        }
      `;

      const program = createProgram(gl, vertexShader, fragmentShader);
      const positionBuffer = gl.createBuffer();
      const texCoordBuffer = gl.createBuffer();
      const texture = gl.createTexture();
      const overlayPositionBuffer = gl.createBuffer();
      const overlayTexCoordBuffer = gl.createBuffer();
      const overlayTexture = gl.createTexture();
      const overlayCanvas = document.createElement('canvas');
      overlayCanvas.width = panel.pixels * 2;
      overlayCanvas.height = panel.rows;
      const overlayContext = overlayCanvas.getContext('2d');

      if (!positionBuffer || !texCoordBuffer || !texture || !overlayPositionBuffer || !overlayTexCoordBuffer || !overlayTexture || !overlayContext) {
        throw new Error('Unable to allocate XR renderer resources.');
      }

      const texCoords = new Float32Array([
        0, 0, 1, 0, 0, 1,
        1, 0, 1, 1, 0, 1
      ]);

      gl.bindBuffer(gl.ARRAY_BUFFER, positionBuffer);
      gl.bufferData(gl.ARRAY_BUFFER, quadPositions(1, 1), gl.DYNAMIC_DRAW);

      gl.bindBuffer(gl.ARRAY_BUFFER, texCoordBuffer);
      gl.bufferData(gl.ARRAY_BUFFER, texCoords, gl.STATIC_DRAW);

      gl.bindTexture(gl.TEXTURE_2D, texture);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
      gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL, true);

      gl.bindBuffer(gl.ARRAY_BUFFER, overlayPositionBuffer);
      gl.bufferData(gl.ARRAY_BUFFER, quadPositions(panel.width / 2, panelHeight / 2), gl.STATIC_DRAW);

      gl.bindBuffer(gl.ARRAY_BUFFER, overlayTexCoordBuffer);
      gl.bufferData(gl.ARRAY_BUFFER, texCoords, gl.STATIC_DRAW);

      gl.bindTexture(gl.TEXTURE_2D, overlayTexture);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);

      const positionLocation = gl.getAttribLocation(program, 'a_position');
      const texCoordLocation = gl.getAttribLocation(program, 'a_texCoord');
      const textureLocation = gl.getUniformLocation(program, 'u_texture');
      const eyeLocation = gl.getUniformLocation(program, 'u_eye');
      const mvpLocation = gl.getUniformLocation(program, 'u_mvp');

      return {
        program,
        positionBuffer,
        texCoordBuffer,
        texture,
        overlayPositionBuffer,
        overlayTexCoordBuffer,
        overlayVertexCount: 6,
        overlayTexture,
        overlayCanvas,
        overlayContext,
        overlayNeedsUpload: true,
        positionLocation,
        texCoordLocation,
        textureLocation,
        eyeLocation,
        mvpLocation,
        vertexCount: 6, pointerRenderer: makePointerRenderer(gl),
        planeDistance: 3
      };
    }

    function uploadMediaTexture(gl, texture, mediaElement) {
      gl.bindTexture(gl.TEXTURE_2D, texture);
      gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, mediaElement);
    }

    // Quest can present the decoded SBS stream directly through the XR compositor.
    // The transparent WebGL layer above it contains the toolbar and controller rays.
    function attachXRVideoLayer(video, width, height) {
      const xr = xrRuntime;
      // In AR draw the movie and its controls in the same projection, so the
      // headset cannot independently size the movie underneath the toolbar.
      if (xr.mode === 'immersive-ar' || video.dataset.live === 'true' || !xr.projectionBinding || !window.XRMediaBinding || !window.XRRigidTransform) return false;
      let layer;
      try {
        layer = new XRMediaBinding(xr.session).createQuadLayer(video, { space: xr.refSpace,
          transform: new XRRigidTransform({z: -xr.planeDistance}), layout: 'stereo-left-right',
          width: width * xr.zoom, height: height * xr.zoom });
        xr.session.updateRenderState({layers: [layer, xr.glLayer]});
        xr.videoLayer = layer;
        return true;
      } catch (_) {
        layer?.destroy?.();
        return false;
      }
    }

    function releaseXRMedia() {
      const xr = xrRuntime;
      if (xr.inline) xr.canvas.classList.remove('presenting');
      if (xr.videoLayer) {
        try { xr.session.updateRenderState({layers: [xr.glLayer]}); } catch (_) {}
        xr.videoLayer.destroy?.();
        xr.videoLayer = null;
      }
      if (xr.videoFrameCallback != null) xr.mediaElement?.cancelVideoFrameCallback?.(xr.videoFrameCallback);
      xr.scrub = null;
      xr.videoFrameCallback = xr.presentedFrames = null;
      xr.videoFrame = null;
      xr.mediaElement = null;
      xr.sourceType = null;
    }

    function trackDecodedFrames(video) {
      if (!video.requestVideoFrameCallback) return;
      const presented = (_, metadata) => {
        if (xrRuntime.mediaElement !== video) return;
        xrRuntime.presentedFrames = metadata.presentedFrames;
        xrRuntime.videoFrameCallback = video.requestVideoFrameCallback(presented);
      };
      xrRuntime.videoFrameCallback = video.requestVideoFrameCallback(presented);
    }

    function uploadDecodedVideo(gl, video, now) {
      if (video.readyState < 2 || !video.videoWidth) return;
      const previous = xrRuntime.videoFrame;
      const quality = xrRuntime.presentedFrames == null ? video.getVideoPlaybackQuality?.() : null;
      const count = xrRuntime.presentedFrames ?? (quality ? quality.totalVideoFrames - (quality.droppedVideoFrames || 0) : undefined);
      const changed = !previous || previous.count !== count;
      const changedAt = changed ? now : previous.changedAt;
      if (!changed && previous.width === video.videoWidth && previous.height === video.videoHeight) {
        if (previous.time === video.currentTime) return;
        previous.time = video.currentTime;
        // Immersive sessions can batch or suspend DOM frame notifications. Follow the
        // advancing media clock when they stall, and refresh immediately after a paused seek.
        if (!video.paused && ((count != null && now - changedAt < 100) || now - previous.uploadedAt < 1000 / 30)) return;
      }
      // Full HTMLVideoElement uploads use the browser's video texture path. Subimage
      // updates of this same texture can synchronously copy the entire decoded SBS frame.
      uploadMediaTexture(gl, xrRuntime.texture, video);
      xrRuntime.videoFrame = {count, changedAt, time: video.currentTime, uploadedAt: now, width: video.videoWidth, height: video.videoHeight};
    }

    function drawTexturedPlane(gl, eye, mvpMatrix, positionBuffer, texCoordBuffer, texture, vertexCount) {
      gl.useProgram(xrRuntime.program);

      gl.bindBuffer(gl.ARRAY_BUFFER, positionBuffer);
      gl.enableVertexAttribArray(xrRuntime.positionLocation);
      gl.vertexAttribPointer(xrRuntime.positionLocation, 3, gl.FLOAT, false, 0, 0);

      gl.bindBuffer(gl.ARRAY_BUFFER, texCoordBuffer);
      gl.enableVertexAttribArray(xrRuntime.texCoordLocation);
      gl.vertexAttribPointer(xrRuntime.texCoordLocation, 2, gl.FLOAT, false, 0, 0);

      gl.uniform1f(xrRuntime.eyeLocation, eye === 'right' ? 1.0 : 0.0);
      gl.uniform1i(xrRuntime.textureLocation, 0);
      gl.uniformMatrix4fv(xrRuntime.mvpLocation, false, mvpMatrix);

      gl.activeTexture(gl.TEXTURE0);
      gl.bindTexture(gl.TEXTURE_2D, texture);

      gl.drawArrays(gl.TRIANGLES, 0, vertexCount);
    }

    function drawWindowStereo(now, views) {
      const xr = xrRuntime;
      const {gl, glLayer, canvas, mediaElement} = xr;
      const left = views.find(view => view.eye === 'left');
      const right = views.find(view => view.eye === 'right');
      if (!left || !right) {
        endViewerXR();
        showDialog('This browser provided a single view. Inline-Stereo needs a headset browser with inline stereo enabled.', 'Inline-Stereo unavailable');
        return;
      }
      if (!mediaElement) return;
      gl.bindFramebuffer(gl.FRAMEBUFFER, glLayer.framebuffer);
      gl.clearColor(0, 0, 0, 1);
      gl.clear(gl.COLOR_BUFFER_BIT);
      if (xr.sourceType === 'video') uploadDecodedVideo(gl, mediaElement, now);
      // The browser maps each viewport to the same on-page canvas rectangle.
      const aspect = canvas.clientWidth / Math.max(1, canvas.clientHeight);
      const scale = 2 * xr.zoom / xr.mediaHeight;
      const fit = mat4Scale(scale / aspect, scale, 1);
      for (const view of [left, right]) {
        const vp = glLayer.getViewport(view);
        if (!vp) return;
        gl.viewport(vp.x, vp.y, vp.width, vp.height);
        drawTexturedPlane(gl, view.eye, fit, xr.positionBuffer, xr.texCoordBuffer, xr.texture, xr.vertexCount);
      }
    }

    function onXRFrame(_time, frame) {
      const session = frame.session;
      if (session !== xrRuntime.session) return;
      session.requestAnimationFrame(onXRFrame);

      const pose = frame.getViewerPose(xrRuntime.refSpace);
      if (!pose || !xrRuntime.gl) {
        return;
      }

      if (xrRuntime.inline) {
        drawWindowStereo(_time, pose.views);
        return;
      }

      const oldZoom = xrRuntime.zoom;
      updateXRControllerInputs(_time * 0.001, frame);
      if (xrRuntime.videoLayer && oldZoom !== xrRuntime.zoom) {
        xrRuntime.videoLayer.width = xrRuntime.mediaWidth * xrRuntime.zoom;
        xrRuntime.videoLayer.height = xrRuntime.mediaHeight * xrRuntime.zoom;
      }
      let hoverMask = 0;
      const pointers = [];
      for (const input of session.inputSources) {
        const pointer = xrPointerAt(frame, input);
        if (!pointer) continue;
        if (xrRuntime.scrub?.input === input && pointer.fraction != null) xrRuntime.scrub.fraction = pointer.fraction;
        if (pointer.control >= 0) hoverMask |= 1 << pointer.control;
        if (input.targetRayMode === 'tracked-pointer') pointers.push(pointer);
      }
      if (hoverMask !== xrRuntime.hoverMask) {
        xrRuntime.hoverMask = hoverMask;
        syncNavigation();
      }

      if (xrRuntime.sourceType === 'video' && (_time >= xrRuntime.nextToolbarRefresh || xrRuntime.scrub)) {
        xrRuntime.nextToolbarRefresh = _time + 250;
        updateXRToolbar();
      }

      const gl = xrRuntime.gl;
      const baseLayer = xrRuntime.glLayer;
      gl.clearColor(0, 0, 0, 0);
      if (!xrRuntime.projectionBinding) {
        gl.bindFramebuffer(gl.FRAMEBUFFER, baseLayer.framebuffer);
        gl.clear(gl.COLOR_BUFFER_BIT);
      }
      gl.disable(gl.DEPTH_TEST);
      gl.disable(gl.CULL_FACE);

      if (xrRuntime.sourceType === 'video' && !xrRuntime.videoLayer) {
        uploadDecodedVideo(gl, xrRuntime.mediaElement, _time);
      }

      if (xrRuntime.overlayNeedsUpload && xrRuntime.overlayCanvas && xrRuntime.overlayTexture) {
        uploadMediaTexture(gl, xrRuntime.overlayTexture, xrRuntime.overlayCanvas);
        xrRuntime.overlayNeedsUpload = false;
      }

      const model = mat4Multiply(mat4Translation(0, 0, -xrRuntime.planeDistance), mat4Scale(xrRuntime.zoom, xrRuntime.zoom, 1));
      const toolbarModel = mat4Translation(0, toolbarCenterY(), -xrRuntime.planeDistance);
      const liveVideo = xrRuntime.sourceType === 'video' && useReducedViewport(xrRuntime.mediaElement);
      for (const view of pose.views) {
        view.requestViewportScale?.(Math.min(view.recommendedViewportScale || 1, liveVideo && xrRuntime.projectionBinding ? .75 : 1));
        let viewport;
        if (xrRuntime.projectionBinding) {
          const eyeImage = xrRuntime.projectionBinding.getViewSubImage(baseLayer, view);
          viewport = eyeImage.viewport;
          gl.bindFramebuffer(gl.FRAMEBUFFER, xrRuntime.projectionFramebuffer);
          gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, eyeImage.colorTexture, 0);
          // Eye views may share a texture. Clearing the second viewport must preserve the first eye.
          gl.enable(gl.SCISSOR_TEST);
          gl.scissor(viewport.x, viewport.y, viewport.width, viewport.height);
          gl.clear(gl.COLOR_BUFFER_BIT);
          gl.disable(gl.SCISSOR_TEST);
        } else {
          viewport = baseLayer.getViewport(view);
        }
        if (!viewport) {
          continue;
        }

        const eye = view.eye === 'right' ? 'right' : 'left';
        const viewMatrix = view.transform.inverse.matrix;
        const projectionMatrix = view.projectionMatrix;
        const viewProjection = mat4Multiply(projectionMatrix, viewMatrix);
        const mvpMatrix = mat4Multiply(viewProjection, model);

        gl.viewport(viewport.x, viewport.y, viewport.width, viewport.height);
        if (xrRuntime.mediaElement && !xrRuntime.videoLayer) drawTexturedPlane(
          gl,
          eye,
          mvpMatrix,
          xrRuntime.positionBuffer,
          xrRuntime.texCoordBuffer,
          xrRuntime.texture,
          xrRuntime.vertexCount
        );

        if (xrRuntime.overlayTexture) {
          drawTexturedPlane(
            gl,
            eye,
            mat4Multiply(viewProjection, toolbarModel),
            xrRuntime.overlayPositionBuffer,
            xrRuntime.overlayTexCoordBuffer,
            xrRuntime.overlayTexture,
            xrRuntime.overlayVertexCount
          );
        }
        drawXRPointers(gl, viewProjection, pointers);
      }
    }

    function sizeXRMedia(gl, element, type) {
      const aspect = mediaEyeAspect({ type, element });
      const height = xrRuntime.mediaHeight;
      const width = height * aspect;
      gl.bindBuffer(gl.ARRAY_BUFFER, xrRuntime.positionBuffer);
      gl.bufferData(gl.ARRAY_BUFFER, quadPositions(width / 2, height / 2), gl.DYNAMIC_DRAW);
      xrRuntime.mediaWidth = width;
      if (xrRuntime.videoLayer) {
        xrRuntime.videoLayer.width = width * xrRuntime.zoom;
        xrRuntime.videoLayer.height = height * xrRuntime.zoom;
      }
    }

    function useReducedViewport(element) {
      return element?.dataset.live === 'true' && Number(element.dataset.resolution || 720) <= 720;
    }

    function presentXRMedia(element, type) {
      const gl = xrRuntime.gl;
      if (!gl) return;
      const liveVideo = type === 'video' && useReducedViewport(element);
      if (!xrRuntime.inline && !xrRuntime.projectionBinding && xrRuntime.baseScale !== (liveVideo ? .75 : 1)) {
        Object.assign(xrRuntime, createXRDisplay(xrRuntime.session, gl, false, liveVideo));
      }
      sizeXRMedia(gl, element, type);
      let textureSource = element;
      if (type === 'image') {
        const scale = Math.min(1, Math.min(4096, gl.getParameter(gl.MAX_TEXTURE_SIZE)) /
          Math.max(element.naturalWidth, element.naturalHeight));
        if (scale < 1) {
          textureSource = document.createElement('canvas');
          textureSource.width = Math.max(2, 2 * Math.round(element.naturalWidth * scale / 2));
          textureSource.height = Math.max(1, Math.round(element.naturalHeight * scale));
          textureSource.getContext('2d').drawImage(element, 0, 0, textureSource.width, textureSource.height);
        }
      }
      if (type === 'video') {
        if (!attachXRVideoLayer(element, xrRuntime.mediaWidth, xrRuntime.mediaHeight)) {
          trackDecodedFrames(element);
          uploadDecodedVideo(gl, element, performance.now());
        }
      } else uploadMediaTexture(gl, xrRuntime.texture, textureSource);
      xrRuntime.mediaElement = element;
      xrRuntime.sourceType = type;
      if (xrRuntime.inline) xrRuntime.canvas.classList.add('presenting');
      syncNavigation();
    }

    function xrPointerAt(frame, input) {
      if (!input.targetRaySpace) return null;
      const ray = frame.getPose(input.targetRaySpace, xrRuntime.refSpace);
      if (!ray) return null;
      const m = ray.transform.matrix;
      const distance = m[10] > .001 ? (m[14] + xrRuntime.planeDistance) / m[10] : -1;
      const pointer = { matrix: m, length: distance > 0 ? Math.min(distance, 8) : 3, control: -1 };
      if (distance <= 0 || distance > 8) return pointer;
      const x = m[12] - distance * m[8];
      const y = m[13] - distance * m[9];
      const video = xrRuntime.sourceType === 'video' && xrRuntime.mediaElement;
      const px = (x / panel.width + .5) * panel.pixels;
      const py = (.5 - (y - toolbarCenterY()) / panelHeight) * panel.rows;
      const inside = rect => px >= rect.x && px <= rect.x + rect.w && py >= rect.y && py <= rect.y + rect.h;
      if (video && (inside(seekArea) || xrRuntime.scrub?.input === input)) {
        const {duration} = playbackTimeline(video);
        if (Number.isFinite(duration) && duration > 0) {
          pointer.control = seekControl;
          pointer.fraction = clamp((px - railStart) / (railEnd - railStart), 0, 1);
        }
      } else {
        const button = (video ? videoButtons : photoButtons).find(inside);
        if (button && !(button.id === 0 && previousButton.disabled || button.id === 2 && nextButton.disabled)) {
          pointer.control = button.id;
        } else if (video && Math.abs(x) <= (xrRuntime.videoLayer?.width ?? xrRuntime.mediaWidth * xrRuntime.zoom) / 2 &&
                   Math.abs(y) <= (xrRuntime.videoLayer?.height ?? xrRuntime.mediaHeight * xrRuntime.zoom) / 2) {
          pointer.control = videoSurface;
        }
      }
      return pointer;
    }

    function beginXRSeek(event) {
      const hit = xrPointerAt(event.frame, event.inputSource);
      if (!xrRuntime.scrub && hit?.control === seekControl) xrRuntime.scrub = {input: event.inputSource, fraction: hit.fraction};
    }

    function endXRSeek(event) {
      if (xrRuntime.scrub?.input === event.inputSource) {
        xrRuntime.scrub = null;
        updateXRToolbar();
      }
    }

    function selectXRControl(event) {
      const hit = xrPointerAt(event.frame, event.inputSource);
      const scrub = xrRuntime.scrub;
      if (scrub && scrub.input !== event.inputSource) return;
      if (scrub || hit?.control === seekControl) {
        const video = xrRuntime.mediaElement;
        const {duration} = playbackTimeline(video);
        const target = (hit?.fraction ?? scrub.fraction) * duration;
        xrRuntime.scrub = null;
        if (Number.isFinite(target)) {
          if (livePlayback?.video === video) livePlayback.seek(target);
          else video.currentTime = target;
          updateVideoTimeLabel(video);
        }
      } else if (hit?.control === playControl || hit?.control === videoSurface) toggleVideoPlaybackFromController();
      else if (hit?.control === 1) event.frame.session.end();
      else if (hit?.control === 0 || hit?.control === 2) navigateItem(hit.control - 1);
    }

    function createXRDisplay(session, gl, requestedLayers, liveVideo = false) {
      const features = session.enabledFeatures;
      if (requestedLayers && (!features || Array.from(features).includes('layers'))) {
        try {
          const binding = new XRWebGLBinding(session, gl);
          const layer = binding.createProjectionLayer({textureType: 'texture', colorFormat: gl.RGBA, depthFormat: 0});
          layer.blendTextureSourceAlpha = true;
          const framebuffer = gl.createFramebuffer();
          if (!framebuffer) throw new Error('The headset could not allocate a display surface.');
          session.updateRenderState({layers: [layer]});
          return {glLayer: layer, projectionBinding: binding, projectionFramebuffer: framebuffer};
        } catch (error) {
          // Older browsers omit enabledFeatures even when they decline an optional feature.
          if (features || error.name !== 'NotSupportedError') throw error;
        }
      }
      const baseScale = liveVideo ? .75 : 1;
      const layer = new XRWebGLLayer(session, gl, {alpha: true, depth: false, stencil: false, antialias: false, framebufferScaleFactor: baseScale});
      session.updateRenderState({baseLayer: layer});
      return {glLayer: layer, projectionBinding: null, projectionFramebuffer: null, baseScale};
    }

    let xrRequest = 0;
    function endViewerXR() {
      ++xrRequest;
      const session = xrRuntime.session;
      if (session) {
        stopXRPlayback();
        return session.end().catch(() => {});
      }
    }

    async function startXRPlayback(mode) {
      if (!state.activeItem || !previewReady || xrRuntime.mode === mode) return;
      const inline = mode === 'inline';
      const passthrough = mode === 'immersive-ar';
      const wasImmersive = xrRuntime.session && !xrRuntime.inline;
      const ending = endViewerXR();
      const request = xrRequest;
      const title = (inline ? windowButton : passthrough ? arButton : vrButton).textContent;
      if (!window.isSecureContext || !navigator.xr) {
        showDialog('Open the HTTPS sharing link in a headset browser that supports ' +
          (inline ? 'inline stereo.' : passthrough ? 'passthrough AR.' : 'immersive VR.'), title);
        return;
      }
      const item = state.activeItem;
      let session;
      let gl;
      let stage = 'session';
      let canvas;
      try {
        // Ask from the button gesture. A preflight probe can be stale after headset wake.
        // Navigation can reach a video even when the session opens on a photo.
        const projection = window.XRWebGLBinding?.prototype;
        const requestLayers = !inline && !item.live && typeof window.XRMediaBinding === 'function' &&
          typeof projection?.createProjectionLayer === 'function' && typeof projection?.getViewSubImage === 'function';
        const init = inline ? {requiredFeatures: ['inline-stereo']} : (requestLayers ? {optionalFeatures: ['layers']} : {});
        if (wasImmersive) {
          await ending;
          if (request !== xrRequest) return;
        }
        session = await navigator.xr.requestSession(mode, init);
        let ended = false;
        session.addEventListener('end', () => {
          ended = true;
          if (xrRuntime.session === session) stopXRPlayback();
        }, { once: true });
        if (passthrough && session.environmentBlendMode === 'opaque') throw new Error('The headset opened an opaque display. Enable passthrough and retry.');
        stage = 'display';
        canvas = document.createElement('canvas');
        const attributes = {xrCompatible: true, alpha: true, premultipliedAlpha: true, antialias: false, depth: false, stencil: false};
        gl = canvas.getContext('webgl2', attributes) || canvas.getContext('webgl', attributes);
        if (!gl) throw new Error('A headset graphics context could not be created.');
        if (!gl.getContextAttributes()?.xrCompatible) await gl.makeXRCompatible?.();
        const refSpace = await session.requestReferenceSpace(inline ? 'viewer' : 'local');
        if (ended || request !== xrRequest || state.activeItem !== item || !previewReady) {
          if (!ended) await session.end();
          gl.getExtension('WEBGL_lose_context')?.loseContext();
          return;
        }
        if (inline) {
          canvas.className = 'window-stereo';
          canvas.setAttribute('aria-label', 'Stereoscopic preview');
          viewerBody.parentElement.appendChild(canvas);
          canvas.onclick = toggleVideoPlaybackFromController;
          const resize = () => {
            const ratio = Math.min(window.devicePixelRatio || 1, 2);
            const w = Math.max(2, 2 * Math.round(canvas.clientWidth * ratio / 2));
            const h = Math.max(1, Math.round(canvas.clientHeight * ratio));
            if (canvas.width !== w) canvas.width = w;
            if (canvas.height !== h) canvas.height = h;
          };
          resize();
          const observer = new ResizeObserver(resize);
          observer.observe(canvas);
          session.addEventListener('end', () => observer.disconnect(), {once: true});
        }
        const display = createXRDisplay(session, gl, requestLayers, !inline && useReducedViewport(previewVideoElement));
        Object.assign(xrRuntime, setupXRRenderer(gl), display, {session, canvas, gl, refSpace, mode, leftLatch: 0});
        if (!inline) {
          session.addEventListener('selectstart', beginXRSeek);
          session.addEventListener('select', selectXRControl);
          session.addEventListener('selectend', endXRSeek);
          session.addEventListener('inputsourceschange', event => {
            if (xrRuntime.scrub && event.removed.includes(xrRuntime.scrub.input)) {
              xrRuntime.scrub = null;
              updateXRToolbar();
            }
          });
        }
        presentXRMedia(viewerBody.querySelector('img,video'), item.type);
        if (previewVideoElement) updateVideoTimeLabel(previewVideoElement);
        windowButton.setAttribute('aria-pressed', String(inline));
        arButton.setAttribute('aria-pressed', String(passthrough));
        vrButton.setAttribute('aria-pressed', String(mode === 'immersive-vr'));
        sbsButton.setAttribute('aria-pressed', 'false');
        session.requestAnimationFrame(onXRFrame);
      } catch (error) {
        if (session) await session.end().catch(() => {});
        gl?.getExtension('WEBGL_lose_context')?.loseContext();
        canvas?.remove();
        if (request === xrRequest && state.activeItem === item) {
          let message;
          if (error.name === 'SecurityError') {
            message = 'The browser blocked headset access for this address. Open the trusted HTTPS public link from Web Share and enter your PIN.';
          } else if (inline && error.name === 'NotSupportedError') {
            message = 'This browser does not offer inline stereo. Check for a Meta Quest Browser update and try again.';
          } else if (inline) {
            message = 'The browser could not open a stereo window. ' + (error.message || error.name);
          } else if (error.name === 'NotAllowedError') {
            message = 'Allow spatial tracking for this site in your headset browser, then select ' + title + ' again.';
          } else if (stage === 'session' && error.name === 'NotSupportedError') {
            message = passthrough ? 'This browser did not offer passthrough AR. On Apple Vision Pro, choose Immersive-VR.' :
              'This browser did not offer immersive VR. Open the link directly in a headset browser that supports WebXR.';
          } else {
            message = (stage === 'display' ? 'The headset could not display this item. ' : 'The headset could not start ' + title + '. ') +
              (error.message || error.name || 'Try again.');
          }
          showDialog(message, title);
        }
      }
    }

    function stopXRPlayback() {
      releaseXRMedia();
      xrRuntime.projectionBinding = xrRuntime.projectionFramebuffer = null;
      xrRuntime.glLayer = xrRuntime.pointerRenderer = null;
      xrRuntime.gl?.getExtension('WEBGL_lose_context')?.loseContext();
      sbsButton.setAttribute('aria-pressed', 'true');
      arButton.setAttribute('aria-pressed', 'false');
      vrButton.setAttribute('aria-pressed', 'false');
      xrRuntime.session = null;
      xrRuntime.refSpace = null;
      xrRuntime.canvas?.remove();
      xrRuntime.mode = null;
      windowButton.setAttribute('aria-pressed', 'false');
      xrRuntime.canvas = null;
      xrRuntime.gl = null;
      xrRuntime.program = null;
      xrRuntime.positionBuffer = null;
      xrRuntime.texCoordBuffer = null;
      xrRuntime.overlayPositionBuffer = null;
      xrRuntime.overlayTexCoordBuffer = null;
      xrRuntime.positionLocation = null;
      xrRuntime.texCoordLocation = null;
      xrRuntime.textureLocation = null;
      xrRuntime.eyeLocation = null;
      xrRuntime.mvpLocation = null;
      xrRuntime.vertexCount = 0;
      xrRuntime.texture = null;
      xrRuntime.overlayVertexCount = 0;
      xrRuntime.overlayTexture = null;
      xrRuntime.overlayCanvas = null;
      xrRuntime.overlayContext = null;
      xrRuntime.overlayNeedsUpload = false;
      xrRuntime.overlayLastText = '';
      xrRuntime.hoverMask = xrRuntime.nextToolbarRefresh = 0;
      xrRuntime.mediaElement = null;
      xrRuntime.sourceType = null;
      xrRuntime.planeDistance = 3.0;
      xrRuntime.rightStickSeekLatch = 0;
      xrRuntime.rightStickButtonPressed = false;
      xrRuntime.lastXRFrameTimeSec = 0;

      if (previewVideoElement) {
        updateVideoTimeLabel(previewVideoElement);
      } else {
        hideVideoTimeLabel();
      }
    }

    windowButton.onclick = () => startXRPlayback('inline');
    arButton.onclick = () => startXRPlayback('immersive-ar');
    vrButton.onclick = () => startXRPlayback('immersive-vr');

    let activeListRequest = null;

    async function resetAndLoad() {
      activeListRequest?.abort();
      activeListRequest = null;
      state.offset = 0;
      state.items = [];
      state.index = -1;
      coverObserver.disconnect();
      coverQueue.clear();
      grid.replaceChildren();
      state.hasMore = false;
      loadMoreButton.style.display = 'none';
      emptyState.style.display = 'none';
      await loadItems();
    }

    async function loadItems() {
      if (activeListRequest) return;
      const request = new AbortController();
      activeListRequest = request;
      loadMoreButton.disabled = true;
      try {
        setError('');
        const response = await fetch(`/api/items?source=${source}&kind=${state.kind}&offset=${state.offset}&limit=${state.limit}`, { cache: 'no-store', signal: request.signal });
        if (request.signal.aborted) return;
        if (response.redirected && new URL(response.url).pathname === '/') {
          window.location.replace('/');
          return;
        }
        if (response.status === 403 && source === 'photos') {
          state.photoAccessVersion = response.headers.get('X-Photo-Access-Version');
          if (!state.photoAccessVersion) { location.replace('/'); return; }
          emptyState.textContent = 'Allow Photos access for StereoShift on the sharing iPhone, then select Refresh.';
          emptyState.style.display = 'block';
          return;
        }
        if (!response.ok) {
          throw new Error('Failed to load gallery list.');
        }

        const payload = await response.json();
        if (request.signal.aborted) return;
        if (sourceNav && typeof payload.offersPhotos === 'boolean') sourceNav.hidden = !payload.offersPhotos;
        state.photoAccessVersion = payload.photoAccessVersion;
        state.livePath = payload.liveVideoPath;
        state.liveOnly = payload.liveOnly;
        liveButton.hidden = !state.livePath;
        emptyState.textContent = payload.photos ? 'There are no photos or videos in this share.' : 'No items in In-App Gallery yet.';
        const incoming = Array.isArray(payload.items) ? payload.items : [];

        state.offset += incoming.length;
        state.hasMore = Boolean(payload.hasMore);

        state.items.push(...incoming);
        if (state.kind) emptyState.textContent = state.kind === 'image' ? 'No photos in this selection.' : 'No videos in this selection.';
        render(incoming);
        syncNavigation();
      } catch (error) {
        if (!request.signal.aborted) setError(error?.message || 'Unable to load gallery.');
      } finally {
        if (activeListRequest === request) {
          activeListRequest = null;
          loadMoreButton.disabled = false;
        }
      }
    }

    // The public connector has eight request slots. Leave room for playback and other requests.
    const coverQueue = new Set();
    let activeCovers = 0;
    const coverObserver = new IntersectionObserver(entries => {
      for (const entry of entries) {
        if (entry.isIntersecting) coverQueue.add(entry.target);
        else coverQueue.delete(entry.target);
      }
      pumpCovers();
    }, { rootMargin: '400px' });

    function pumpCovers() {
      for (const thumb of coverQueue) {
        if (activeCovers >= 4) break;
        coverQueue.delete(thumb);
        if (!thumb.isConnected) continue;
        coverObserver.unobserve(thumb);
        activeCovers++;
        loadCover(thumb).finally(() => {
          activeCovers--;
          pumpCovers();
        });
      }
    }

    async function loadCover(thumb) {
      for (const delay of [0, 400, 1200, 3000]) {
        if (delay) await new Promise(resolve => setTimeout(resolve, delay));
        if (!thumb.isConnected) return;
        const image = new Image();
        image.alt = '';
        image.src = delay ? thumb.dataset.src + '?retry=' + delay : thumb.dataset.src;
        try {
          await image.decode();
          thumb.prepend(image);
          return;
        } catch {
          // A busy tunnel or a brief disconnect can interrupt an otherwise valid cover.
        }
      }
      thumb.classList.add('unavailable');
      thumb.setAttribute('aria-label', 'Preview unavailable');
    }

    function render(items = []) {
      emptyState.style.display = !state.liveOnly && state.offset === 0 ? 'block' : 'none';
      for (const item of items) {
        const card = document.createElement('article');
        card.className = 'card';
        card.addEventListener('click', () => openViewer(item));

        const mediaType = item.type === 'video' ? 'Video' : 'Photo';

        card.innerHTML = `
          <div class="thumb">
            <span class="badge">${mediaType}</span>
          </div>
          <div class="meta">
            <div class="name">${escapeHTML(item.id || '')}</div>
            <div class="date">${formatDate(item.createdAt)}</div>
          </div>
        `;

        const thumb = card.querySelector('.thumb');
        thumb.dataset.src = item.thumbnailPath;
        thumb.dataset.kind = item.type;
        thumb.dataset.icon = item.type === 'video' ? '▶' : '▧';
        coverObserver.observe(thumb);
        grid.appendChild(card);
      }

      loadMoreButton.style.display = state.hasMore ? 'inline-flex' : 'none';
    }

    let livePlayback = null;
    const directControls = document.getElementById('directControls');
    const directSeek = document.getElementById('directSeek');
    const directPlay = document.getElementById('directPlay');
    directSeek.addEventListener('change', () => {
      const position = Number(directSeek.value);
      if (livePlayback) livePlayback.seek(position);
      else if (previewVideoElement && !directSeek.disabled) previewVideoElement.currentTime = position;
    });
    directPlay.addEventListener('click', () => {
      const video = previewVideoElement;
      if (!video) return;
      if (video.ended && livePlayback) { livePlayback.seek(0, true); return; }
      if (video.paused) video.play().catch(() => {});
      else video.pause();
    });

    // Fetch chunks are transport packets, not video fragments. Read ahead while MSE
    // is busy so a delayed updateend costs one append per batch instead of one per packet.
    async function* liveVideoBatches(body, signal) {
      const reader = body.getReader();
      let chunks = [], size = 0, finished = false, failure;
      let dataReady, spaceReady;
      const fill = (async () => {
        try {
          while (!finished) {
            const {value, done} = await reader.read();
            if (done || finished) break;
            if (!value.byteLength) continue;
            chunks.push(value);
            size += value.byteLength;
            dataReady?.();
            if (size >= 512 * 1024) await new Promise(resolve => { spaceReady = resolve; });
          }
        } catch (error) { failure = error; }
        finally { finished = true; dataReady?.(); }
      })();
      try {
        while (true) {
          signal.throwIfAborted();
          if (failure) throw failure;
          if (!chunks.length) {
            if (finished) return;
            await new Promise(resolve => { dataReady = resolve; });
            dataReady = null;
            continue;
          }
          let batch = chunks[0];
          if (chunks.length > 1) {
            batch = new Uint8Array(size);
            let offset = 0;
            for (const chunk of chunks) {
              batch.set(chunk, offset);
              offset += chunk.byteLength;
            }
          }
          chunks = [];
          size = 0;
          spaceReady?.();
          spaceReady = null;
          yield batch;
        }
      } finally {
        finished = true;
        spaceReady?.();
        try { await reader.cancel(); } catch (_) { /* An aborted fetch is already closed. */ }
        await fill;
        reader.releaseLock();
      }
    }

    function startLiveStream(video, item, onError, resolution = '720', startAt = 0) {
      const Source = window.MediaSource || window.ManagedMediaSource;
      const media = Source ? new Source() : null;
      const objectURL = media ? URL.createObjectURL(media) : null;
      let duration = item.duration || 0;
      let direct = false;
      let base = 0;
      let closed = false;
      let buffer = null;
      let reading = false;
      let controller = null;
      let pending = startAt;
      let seekTimer;
      let restoringTime = null;
      let retries = 0;
      let lastRetryPosition = -Infinity;

      function streamURL(start) {
        const url = new URL(item.mediaPath, location.href);
        url.searchParams.set('start', String(start));
        url.searchParams.set('resolution', resolution);
        return url.href;
      }

      function useDirectStream(start = 0, play = !video.paused) {
        direct = true;
        video.controls = false;
        video.autoplay = play;
        directControls.hidden = false;
        base = start;
        video.src = streamURL(start);
        if (play) video.play().catch(() => {});
      }

      function contains(time) {
        for (let i = 0; i < video.buffered.length; i++) {
          if (time >= video.buffered.start(i) && time < video.buffered.end(i)) return true;
        }
        return false;
      }

      function updateBuffer(operation) {
        return new Promise((resolve, reject) => {
          buffer.onupdateend = resolve;
          buffer.onerror = () => reject(new Error('Invalid video fragment.'));
          operation();
        }).finally(() => { buffer.onupdateend = buffer.onerror = null; });
      }

      async function read(start, signal) {
        const response = await fetch(streamURL(start), { signal, cache: 'no-store' });
        if (response.redirected) { location.replace('/'); return; }
        if (!response.ok || !response.body) {
          const message = response.status === 409 ? 'Another viewer is playing a live video.' :
            response.status === 403 || response.status === 404 ? 'This video is no longer in the shared selection.' :
            'The iPhone could not start this video.';
          throw Object.assign(new Error(message), {retryable: [408,429,500,502,503,504].includes(response.status)});
        }
        duration = Number(response.headers.get('X-Video-Duration')) || duration;
        const mime = response.headers.get('Content-Type');
        if (!mime || !Source.isTypeSupported(mime)) {
          controller.abort();
          useDirectStream(start, video.autoplay || !video.paused);
          return;
        }
        if (!buffer) {
          buffer = media.addSourceBuffer(mime);
          media.duration = duration;
        } else {
          // Finish any previous append before resetting the MP4 parser for a new init segment.
          if (buffer.buffered.length) await updateBuffer(() => buffer.remove(0, Infinity));
          signal.throwIfAborted();
          if (media.readyState === 'open') buffer.abort();
          media.duration = duration;
        }
        buffer.timestampOffset = start;
        for await (const value of liveVideoBatches(response.body, signal)) {
          if (closed) break;
          signal.throwIfAborted();
          const ranges = buffer.buffered;
          if (ranges.length && video.currentTime - ranges.start(0) > 20) {
            await updateBuffer(() => buffer.remove(0, video.currentTime - 10));
          }
          signal.throwIfAborted();
          await updateBuffer(() => buffer.appendBuffer(value));
          while (!signal.aborted && buffer.buffered.length &&
                 buffer.buffered.end(buffer.buffered.length - 1) - video.currentTime > 15) {
            await new Promise(resolve => setTimeout(resolve, 200));
          }
        }
        if (!closed && !signal.aborted && media.readyState === 'open') media.endOfStream();
      }

      async function pump() {
        if (reading || closed || direct) return;
        reading = true;
        try {
          while (pending !== null && !closed) {
            const start = pending;
            pending = null;
            controller = new AbortController();
            try { await read(start, controller.signal); }
            catch (error) {
              if (closed || controller.signal.aborted) continue;
              if (Math.abs(video.currentTime - lastRetryPosition) > 3) retries = 0;
              if ((error.retryable ?? (error instanceof TypeError)) && retries < 2) {
                lastRetryPosition = video.currentTime;
                await new Promise(resolve => setTimeout(resolve, 600 * ++retries));
                if (!closed && !controller.signal.aborted && pending === null) {
                  pending = Math.max(0, video.currentTime - .5);
                }
              } else onError(error);
            }
          }
        } finally { reading = false; }
      }

      function onSeeking() {
        clearTimeout(seekTimer);
        if (restoringTime !== null) {
          const restored = Math.abs(video.currentTime - restoringTime) < .05;
          restoringTime = null;
          if (restored) return;
        }
        if (direct || closed || contains(video.currentTime)) return;
        seekTimer = setTimeout(() => {
          if (closed || contains(video.currentTime)) return;
          // Include a little preroll for the first frame and AAC priming at the seek point.
          pending = Math.max(0, video.currentTime - 1);
          controller?.abort();
          pump();
        }, 120);
      }
      video.addEventListener('seeking', onSeeking);
      video.disableRemotePlayback = true;
      if (media) {
        if (startAt > 0) {
          video.addEventListener('loadedmetadata', () => {
            if (!closed && !direct) {
              restoringTime = startAt;
              video.currentTime = startAt;
            }
          }, {once: true});
        }
        media.addEventListener('sourceopen', pump, { once: true });
        video.src = objectURL;
      } else {
        useDirectStream(startAt, video.autoplay);
        if (!duration) {
          fetch(streamURL(0), { method: 'HEAD', cache: 'no-store' }).then(response => {
            if (!closed) {
              duration = Number(response.headers.get('X-Video-Duration')) || 0;
              updateVideoTimeLabel(video);
            }
          }).catch(() => {});
        }
      }
      return {
        video,
        get duration() { return duration; },
        get position() { return direct ? base + (video.currentTime || 0) : (video.readyState === 0 ? startAt : video.currentTime || 0); },
        seek(seconds, play = !video.paused) {
          const target = clamp(seconds, 0, Math.max(0, duration - 0.05));
          if (direct && !contains(target - base)) useDirectStream(target, play);
          else {
            video.currentTime = target - (direct ? base : 0);
            if (play && video.paused) video.play().catch(() => {});
          }
        },
        dispose() {
          closed = true;
          pending = null;
          clearTimeout(seekTimer);
          controller?.abort();
          video.removeEventListener('seeking', onSeeking);
          if (objectURL) URL.revokeObjectURL(objectURL);
          directControls.hidden = true;
        }
      };
    }

    const videoResolution = document.getElementById('videoResolution');
    let preferredResolution = null;
    videoResolution.addEventListener('change', () => {
      const video = previewVideoElement;
      if (!video || state.activeItem?.type !== 'video') return;
      preferredResolution = videoResolution.value === 'original' ? null : videoResolution.value;
      const {position, duration} = playbackTimeline(video);
      openViewer(state.activeItem, state.activeItem.layout, {
        position: Number.isFinite(duration) ? clamp(position, 0, Math.max(0, duration - .05)) : position,
        play: video.readyState === 0 ? video.autoplay : !video.paused,
        muted: video.muted, volume: video.volume, rate: video.playbackRate
      });
    });

    const inputLayout = document.getElementById('inputLayout');
    inputLayout?.addEventListener('change', () => {
      if (state.activeItem) openViewer(state.activeItem, inputLayout.value);
    });

    function openViewer(item, layout = item.layout || 'auto', resume = null) {
      releasePreview();
      xrRuntime.mediaElement = null;
      xrRuntime.sourceType = null;
      previewReady = false;
      const path = item.mediaPath.split('?')[0];
      state.index = state.items.findIndex(entry => entry.mediaPath === path);
      if (inputLayout) {
        inputLayout.closest('label').hidden = Boolean(item.spatial);
        inputLayout.value = layout;
        const media = new URL(item.mediaPath, location.href);
        media.searchParams.set('layout', layout);
        item = { ...item, layout, mediaPath: media.pathname + media.search };
      }
      state.activeItem = item;
      hideVideoTimeLabel();
      syncNavigation();
      windowButton.disabled = arButton.disabled = vrButton.disabled = true;
      viewerTitle.textContent = item.id || '';
      viewerBody.innerHTML = '';
      previewVideoElement = null;

      videoResolution.closest('label').hidden = item.type !== 'video';
      if (item.type === 'video') {
        videoResolution.options[0].hidden = Boolean(item.live);
        const resolution = preferredResolution || (item.live ? '720' : 'original');
        videoResolution.value = resolution;
        const streamed = resolution !== 'original';
        const startAt = resume?.position || 0;
        const video = document.createElement('video');
        if (resume) {
          video.muted = resume.muted;
          video.volume = resume.volume;
          video.defaultPlaybackRate = video.playbackRate = resume.rate;
        }
        if (!streamed) {
          if (startAt > 0) video.addEventListener('loadedmetadata', () => { video.currentTime = startAt; }, {once: true});
          video.src = item.mediaPath;
        }
        video.controls = true;
        video.autoplay = resume?.play ?? Boolean(item.live || xrRuntime.session);
        video.loop = !streamed;
        video.preload = 'auto';
        if (streamed) {
          video.dataset.live = 'true';
          video.dataset.resolution = resolution;
          viewerTitle.textContent = 'Preparing live 3D…';
          const showStreamError = error => {
            if (previewVideoElement !== video) return;
            windowButton.disabled = arButton.disabled = vrButton.disabled = true;
            if (xrRuntime.inline) releaseXRMedia();
            if (xrRuntime.session && !xrRuntime.inline) {
              releaseXRMedia();
              updateXRToolbar('Video unavailable');
            } else {
              showDialog(error instanceof Error && error.retryable === false ? error.message :
                'The video stream was interrupted. Bring StereoShift to the foreground on your iPhone, then retry this video.', 'Live 3D');
            }
          };
          video.addEventListener('error', showStreamError, { once: true });
          livePlayback = startLiveStream(video, item, showStreamError, resolution, startAt);
          if (!item.live) video.addEventListener('ended', () => {
            if (livePlayback?.video === video) livePlayback.seek(0, true);
          });
        }
        video.playsInline = true;
        video.addEventListener('resize', () => {
          if (xrRuntime.mediaElement === video) sizeXRMedia(xrRuntime.gl, video, 'video');
        });
        video.addEventListener('loadedmetadata', () => updateVideoTimeLabel(video));
        video.addEventListener('durationchange', () => updateVideoTimeLabel(video));
        video.addEventListener('timeupdate', () => updateVideoTimeLabel(video));
        video.addEventListener('seeked', () => updateVideoTimeLabel(video));
        video.addEventListener('loadeddata', () => ready(video), { once: true });
        previewVideoElement = video;
        updateVideoTimeLabel(video);
        viewerBody.appendChild(video);
        video.addEventListener('play', () => updateVideoTimeLabel(video));
        video.addEventListener('pause', () => updateVideoTimeLabel(video));
      } else {
        const image = document.createElement('img');
        image.alt = item.id || 'Photo';
        image.addEventListener('load', () => ready(image), { once: true });
        const failed = message => {
          if (state.activeItem !== item) return;
          viewerTitle.textContent = 'Photo unavailable';
          updateXRToolbar('Photo unavailable');
          const retry = document.createElement('button');
          retry.className = 'btn-outline';
          retry.textContent = 'Retry photo';
          retry.onclick = () => openViewer(item);
          viewerBody.replaceChildren(retry);
          if (!xrRuntime.session || xrRuntime.inline) showDialog(message, 'Photo unavailable');
        };
        image.onerror = () => {
          image.onerror = null;
          if (state.activeItem !== item) return;
          previewRequest = new AbortController();
          loadPhotoPreview(item, image, previewRequest.signal).catch(error => {
            if (error.name !== 'AbortError') failed(error.message);
          });
        };
        viewerBody.appendChild(image);
        if (source === 'photos') viewerTitle.textContent = 'Preparing photo…';
        // Load the authenticated JPEG on the displayed element, just like a gallery photo.
        const src = new URL(item.mediaPath, location.href);
        if (source === 'gallery' && src.pathname.startsWith('/media/')) src.searchParams.set('preview', 'screen');
        image.src = src.href;
      }

      function ready(element) {
        if (state.activeItem !== item || !viewerBody.contains(element)) return;
        previewReady = true;
        windowButton.disabled = arButton.disabled = vrButton.disabled = false;
        viewerTitle.textContent = item.id;
        presentXRMedia(element, item.type);
      }

      overlay.classList.add('show');
      overlay.setAttribute('aria-hidden', 'false');
    }

    async function loadPhotoPreview(item, image, signal) {
      const url = new URL(item.mediaPath, location.href);
      if (source === 'photos') url.searchParams.set('preview','compact');
      let failure = 'The iPhone could not prepare this photo.';
      for (let attempt = 0; attempt < 3; attempt++) {
        let response;
        let objectURL;
        try {
          response = await fetch(url.href, {cache: 'no-store', signal});
          if (response.redirected) { location.replace('/'); return; }
          if (response.ok) {
            failure = 'The browser could not display the JPEG preview from the iPhone.';
            const blob = await response.blob();
            signal.throwIfAborted();
            const expected = Number(response.headers.get('Content-Length'));
            if (expected > 0 && !response.headers.has('Content-Encoding') && blob.size !== expected) {
              throw new Error('Incomplete photo response');
            }
            objectURL = URL.createObjectURL(blob);
            // Validate the entire JPEG before replacing the visible item. A response
            // can have a successful status even if its body was cut off in transit.
            const decoded = new Image();
            decoded.src = objectURL;
            await decoded.decode();
            signal.throwIfAborted();
            previewURL = objectURL;
            image.src = objectURL;
            return;
          } else if (response.status === 422) {
            const reason = (await response.text()).trim();
            failure = reason || 'The iPhone could not prepare this photo.';
          } else if (response.status === 429 || response.status === 503) {
            failure = 'The iPhone is busy. Retry this photo in a moment.';
          } else {
            failure = 'The iPhone returned HTTP ' + response.status + ' for this preview.';
          }
        } catch (error) {
          if (objectURL) URL.revokeObjectURL(objectURL);
          signal.throwIfAborted();
        }
        if (response?.status === 403 || response?.status === 404) throw new Error('This photo is no longer available in the shared selection.');
        if (response && !response.ok && ![422,429,500,502,503,504].includes(response.status)) break;
        if (attempt < 2) {
          // Retry a failed conversion or JPEG decode through the smaller Photos-rendered path.
          if (response?.status === 422 || response?.ok || attempt === 1) url.searchParams.set('preview','compact');
          const retryAfter = Number(response?.headers.get('Retry-After'));
          const delay = response?.status === 422 || response?.ok ? 0 : Math.min(5, retryAfter > 0 ? retryAfter : attempt + 1);
          await new Promise(resolve => setTimeout(resolve, delay * 1000));
          signal.throwIfAborted();
        } else if (!response || response.status >= 500) {
          throw new Error('The connection to the iPhone was interrupted. Reconnect and retry this photo.');
        }
      }
      throw new Error(failure);
    }

    function releasePreview() {
      releaseXRMedia();
      previewRequest?.abort();
      previewRequest = null;
      if (previewURL) URL.revokeObjectURL(previewURL);
      previewURL = null;
      livePlayback?.dispose();
      livePlayback = null;
      const video = previewVideoElement;
      previewVideoElement = null;
      if (video) {
        video.pause();
        video.removeAttribute('src');
        video.load();
      }
    }

    window.addEventListener('pagehide', () => {
      try { sessionStorage.setItem('stereoshift_viewer_zoom', String(xrRuntime.zoom)); } catch (_) {}
      endViewerXR();
      releasePreview();
    });

    function closeViewer() {
      endViewerXR();
      releasePreview();
      overlay.classList.remove('show');
      overlay.setAttribute('aria-hidden', 'true');
      viewerBody.innerHTML = '';
      previewVideoElement = null;
      hideVideoTimeLabel();
      state.activeItem = null;
    }

    function setError(message) {
      if (!message) {
        errorBanner.style.display = 'none';
        errorBanner.textContent = '';
        return;
      }

      errorBanner.style.display = 'block';
      errorBanner.textContent = message;
    }

    function formatDate(value) {
      if (!value) {
        return '';
      }

      const parsed = new Date(value);
      if (Number.isNaN(parsed.getTime())) {
        return value;
      }

      return new Intl.DateTimeFormat(undefined, {
        year: 'numeric',
        month: 'short',
        day: '2-digit',
        hour: '2-digit',
        minute: '2-digit'
      }).format(parsed);
    }

    function escapeHTML(value) {
      return String(value)
        .replaceAll('&', '&amp;')
        .replaceAll('<', '&lt;')
        .replaceAll('>', '&gt;')
        .replaceAll('"', '&quot;')
        .replaceAll("'", '&#39;');
    }

    let checkingPhotoAccess = false;
    async function refreshPhotoAccess() {
      if (document.hidden || activeListRequest || checkingPhotoAccess) return;
      if (source === 'photos' && !state.photoAccessVersion) return;
      checkingPhotoAccess = true;
      try {
        const response = await fetch('/api/photos-access', { method: source === 'photos' ? 'GET' : 'HEAD', cache: 'no-store' });
        if (response.redirected) { location.replace('/'); return; }
        if (!response.ok) return;
        const sharingPhotos = response.status !== 204;
        if (source === 'gallery') {
          sourceNav.hidden = !sharingPhotos;
          return;
        }
        if (!sharingPhotos) { location.replace('/'); return; }
        if ((await response.text()) !== state.photoAccessVersion) {
          const item = state.activeItem;
          const listedCount = state.items.length;
          if (item?.mediaPath.startsWith('/photos/media/')) {
            // A library change may affect an unrelated asset.
            // Check the open item itself before interrupting its image or video.
            let access;
            try { access = await fetch(item.mediaPath, { method: 'HEAD', cache: 'no-store' }); }
            catch (_) { /* An item whose authorization changed must be verified again. */ }
            if (!access?.ok && state.activeItem === item) closeViewer();
            if (access?.redirected) { location.replace('/'); return; }
          }
          await resetAndLoad();
          while (state.activeItem && state.hasMore && state.items.length < listedCount) {
            const before = state.items.length;
            await loadItems();
            if (state.items.length === before) break;
          }
          if (state.activeItem) {
            state.index = state.items.findIndex(entry => entry.mediaPath === state.activeItem.mediaPath.split('?')[0]);
            syncNavigation();
          }
        }
      } catch (_) { /* Retry when the phone is reachable again. */ }
      finally { checkingPhotoAccess = false; }
    }
    if (sourceNav) {
      setInterval(refreshPhotoAccess, 3000);
      document.addEventListener('visibilitychange', refreshPhotoAccess);
    }
    resetAndLoad();
  </script>
</body>
</html>
"""
    }
}

struct GalleryHTTPRequest {
    var playbackStart: Double { queryItems["start"].map { Double($0) ?? .nan } ?? 0 }
    var videoResolution: WebVideoResolution {
        queryItems["resolution"].flatMap(Int.init).flatMap(WebVideoResolution.init(rawValue:)) ?? .p720
    }

    let isHTTP11: Bool
    let method: String
    let path: String
    let pathAndQuery: String
    let queryItems: [String: String]
    let headers: [String: String]

    static func parse(data: Data) -> GalleryHTTPRequest? {
        guard let requestText = String(data: data, encoding: .utf8) else {
            return nil
        }

        let sections = requestText.components(separatedBy: "\r\n\r\n")
        guard let head = sections.first else {
            return nil
        }

        let lines = head.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            return nil
        }

        let parts = requestLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2 else {
            return nil
        }

        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])

        guard rawTarget.hasPrefix("/"), !rawTarget.hasPrefix("//"),
              let components = URLComponents(string: "http://localhost\(rawTarget)") else {
            return nil
        }

        let percentEncodedPath = components.percentEncodedPath
        let path = percentEncodedPath.isEmpty ? "/" : percentEncodedPath
        let pathAndQuery: String

        if let percentEncodedQuery = components.percentEncodedQuery, !percentEncodedQuery.isEmpty {
            pathAndQuery = "\(path)?\(percentEncodedQuery)"
        } else {
            pathAndQuery = path
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let separator = line.firstIndex(of: ":") else { continue }
            let key = line[..<separator].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let value = line[line.index(after: separator)...].trimmingCharacters(in: .whitespacesAndNewlines)
            headers[key] = value
        }

        var queryItems: [String: String] = [:]
        for item in components.queryItems ?? [] {
            queryItems[item.name] = item.value ?? ""
        }

        return GalleryHTTPRequest(isHTTP11: parts.count == 3 && parts[2] == "HTTP/1.1", method: method, path: path, pathAndQuery: pathAndQuery, queryItems: queryItems, headers: headers)
    }
}

private struct GalleryPayload: Encodable {
    let liveVideoPath: String?
    let liveOnly: Bool
    var photos = false
    var offersPhotos: Bool?
    var photoAccessVersion: String?
    let items: [GalleryPayloadItem]
    let hasMore: Bool
}

struct GalleryPayloadItem: Encodable {
    let id: String
    let type: String
    let createdAt: String
    let mediaPath: String
    let thumbnailPath: String
    var live = false
    var spatial = false
    var duration: Double?
}

private final class PhotoWebLibraryObserver: NSObject, PHPhotoLibraryChangeObserver {
    let changed: () -> Void
    init(changed: @escaping () -> Void) { self.changed = changed }
    func photoLibraryDidChange(_ changeInstance: PHChange) { changed() }
}
