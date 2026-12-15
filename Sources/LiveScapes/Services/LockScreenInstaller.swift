import AppKit
import AVFoundation
import Foundation
import VideoToolbox

enum OfficialApplyTarget {
    case desktop
    case lockScreen
    case both
}

enum LockScreenInstaller {
    private static let customCategoryID = "LS000000-0000-4000-8000-000000000001"
    private static let customSubcategoryID = "LS000000-0000-4000-8000-000000000002"

    private static var wallpaperSupportRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/com.apple.wallpaper", isDirectory: true)
    }

    private static var aerialsRoot: URL {
        wallpaperSupportRoot.appendingPathComponent("aerials", isDirectory: true)
    }

    private static var videosDir: URL {
        aerialsRoot.appendingPathComponent("videos", isDirectory: true)
    }

    private static var thumbnailsDir: URL {
        aerialsRoot.appendingPathComponent("thumbnails", isDirectory: true)
    }

    private static var manifestDir: URL {
        aerialsRoot.appendingPathComponent("manifest", isDirectory: true)
    }

    private static var entriesJSONURL: URL {
        manifestDir.appendingPathComponent("entries.json")
    }

    private static let systemEntriesPath = "/System/Library/ExtensionKit/Extensions/WallpaperAerialsExtension.appex/Contents/Resources/entries.json"

    private static var indexPlistURL: URL {
        wallpaperSupportRoot.appendingPathComponent("Store/Index.plist")
    }

    static func installAsLockScreen(item: WallpaperItem, localVideoURL: URL) async throws {
        try await install(item: item, localVideoURL: localVideoURL, target: .lockScreen)
    }

    static func install(item: WallpaperItem, localVideoURL: URL, target: OfficialApplyTarget) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: videosDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: thumbnailsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: manifestDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: indexPlistURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        let assetID = item.id.uppercased()

        // 1. Copy, convert, or extend short clips (< 120s) with HEVC tscl/tsas temporal layers into com.apple.wallpaper/aerials/videos/<assetID>.mov
        // Skip re-exporting if the installed .mov already has tscl/tsas layers and is at least as new as the source file.
        let destVideoURL = videosDir.appendingPathComponent("\(assetID).mov")
        let shouldReuseExistingVideo: Bool = {
            guard fm.fileExists(atPath: destVideoURL.path),
                  let destAttrs = try? fm.attributesOfItem(atPath: destVideoURL.path),
                  let destSize = destAttrs[.size] as? NSNumber, destSize.int64Value > 0,
                  hasTemporalScalabilityLayers(url: destVideoURL) else {
                return false
            }
            if let srcAttrs = try? fm.attributesOfItem(atPath: localVideoURL.path),
               let srcDate = srcAttrs[.modificationDate] as? Date,
               let destDate = destAttrs[.modificationDate] as? Date {
                return destDate >= srcDate
            }
            return true
        }()

        if !shouldReuseExistingVideo {
            if fm.fileExists(atPath: destVideoURL.path) {
                try fm.removeItem(at: destVideoURL)
            }
            try await installTemporalVideo(sourceURL: localVideoURL, destinationURL: destVideoURL)
        }

        // 2. Ensure PNG thumbnail exists in com.apple.wallpaper/aerials/thumbnails/<assetID>.png
        let destThumbURL = thumbnailsDir.appendingPathComponent("\(assetID).png")
        if !fm.fileExists(atPath: destThumbURL.path) {
            if let existingThumb = item.localThumbnailPath, fm.fileExists(atPath: existingThumb) {
                try fm.copyItem(at: URL(fileURLWithPath: existingThumb), to: destThumbURL)
            } else {
                try await generateThumbnail(for: destVideoURL, savingTo: destThumbURL)
            }
        }

        // 3. Ensure entries.json exists and register custom/web asset if needed
        let needsRegistration = item.isCustom || item.source == .externalFeed
        try ensureEntriesJSONAndRegisterIfNeeded(
            assetID: assetID,
            title: item.title,
            needsRegistration: needsRegistration,
            videoURL: destVideoURL,
            thumbURL: destThumbURL
        )

        // 4. Update Store/Index.plist and restart WallpaperAgent
        try updateIndexPlist(assetID: assetID, target: target)
        restartWallpaperAgent()

        // 5. Guard against WallpaperAgent flushing stale in-memory state while restarting
        try? await Task.sleep(nanoseconds: 350_000_000)
        if !isAssetActiveAndRegistered(assetID: assetID, target: target) {
            try ensureEntriesJSONAndRegisterIfNeeded(
                assetID: assetID,
                title: item.title,
                needsRegistration: needsRegistration,
                videoURL: destVideoURL,
                thumbURL: destThumbURL
            )
            try updateIndexPlist(assetID: assetID, target: target)
            restartWallpaperAgent()
        }
    }

    /// Returns true if the video file exists, the asset is present in entries.json,
    /// and Store/Index.plist actively points to `assetID` without conflicting display/space overrides.
    static func isAssetActiveAndRegistered(assetID rawID: String, target: OfficialApplyTarget) -> Bool {
        let assetID = rawID.uppercased()
        let fm = FileManager.default

        let destVideoURL = videosDir.appendingPathComponent("\(assetID).mov")
        guard fm.fileExists(atPath: destVideoURL.path),
              let attrs = try? fm.attributesOfItem(atPath: destVideoURL.path),
              let size = attrs[.size] as? NSNumber,
              size.int64Value > 0 else {
            return false
        }

        guard let root = readJSONDict(at: entriesJSONURL),
              let assets = root["assets"] as? [[String: Any]],
              assets.contains(where: { ($0["id"] as? String)?.uppercased() == assetID }) else {
            return false
        }
        if let sysManifest = readJSONDict(at: URL(fileURLWithPath: systemEntriesPath)),
           let sysVersion = sysManifest["version"] as? Int,
           (root["version"] as? Int ?? 0) < sysVersion {
            return false
        }

        guard let plistData = try? Data(contentsOf: indexPlistURL),
              let plistDict = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any] else {
            return false
        }

        // If macOS created per-display or per-space overrides that don't match our assetID, treat as drifted.
        if let displays = plistDict["Displays"] as? [String: Any], !displays.isEmpty {
            for case let displaySection as [String: Any] in displays.values {
                if !sectionMatches(displaySection, assetID: assetID, target: target) {
                    return false
                }
            }
        }
        if let spaces = plistDict["Spaces"] as? [String: Any], !spaces.isEmpty {
            for case let spaceDict as [String: Any] in spaces.values {
                if let defaultSection = spaceDict["Default"] as? [String: Any],
                   !sectionMatches(defaultSection, assetID: assetID, target: target) {
                    return false
                }
                if let spaceDisplays = spaceDict["Displays"] as? [String: Any] {
                    for case let displaySection as [String: Any] in spaceDisplays.values {
                        if !sectionMatches(displaySection, assetID: assetID, target: target) {
                            return false
                        }
                    }
                }
            }
        }

        guard let allSpaces = plistDict["AllSpacesAndDisplays"] as? [String: Any] else {
            return false
        }
        return sectionMatches(allSpaces, assetID: assetID, target: target)
    }

    private static func sectionMatches(_ section: [String: Any], assetID: String, target: OfficialApplyTarget) -> Bool {
        switch target {
        case .both:
            if let linkedID = extractAssetID(from: section["Linked"] as? [String: Any]) {
                return linkedID == assetID
            }
            let desktopID = extractAssetID(from: section["Desktop"] as? [String: Any])
            let idleID = extractAssetID(from: section["Idle"] as? [String: Any])
            return desktopID == assetID && idleID == assetID
        case .desktop:
            let desktopID = extractAssetID(from: section["Desktop"] as? [String: Any])
                ?? extractAssetID(from: section["Linked"] as? [String: Any])
            return desktopID == assetID
        case .lockScreen:
            let idleID = extractAssetID(from: section["Idle"] as? [String: Any])
                ?? extractAssetID(from: section["Linked"] as? [String: Any])
            return idleID == assetID
        }
    }

    private static func extractAssetID(from contentEntry: [String: Any]?) -> String? {
        guard let content = contentEntry?["Content"] as? [String: Any],
              let choices = content["Choices"] as? [[String: Any]],
              let first = choices.first,
              (first["Provider"] as? String) == "com.apple.wallpaper.choice.aerials",
              let configData = first["Configuration"] as? Data,
              let config = try? PropertyListSerialization.propertyList(from: configData, options: [], format: nil) as? [String: Any],
              let id = config["assetID"] as? String else {
            return nil
        }
        return id.uppercased()
    }

    private static func readJSONDict(at url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return obj
    }

    private static func ensureEntriesJSONAndRegisterIfNeeded(
        assetID: String,
        title: String,
        needsRegistration: Bool,
        videoURL: URL,
        thumbURL: URL
    ) throws {
        let fm = FileManager.default
        let systemRoot = readJSONDict(at: URL(fileURLWithPath: systemEntriesPath))
        let systemVersion = systemRoot?["version"] as? Int
        let existingRoot = readJSONDict(at: entriesJSONURL)
        let existingVersion = existingRoot?["version"] as? Int

        let needsManifestUpgrade = existingRoot == nil
            || (systemVersion != nil && (existingVersion ?? 0) < systemVersion!)

        if fm.fileExists(atPath: entriesJSONURL.path) {
            let backupURL = entriesJSONURL.appendingPathExtension("bak")
            if !fm.fileExists(atPath: backupURL.path) {
                try? fm.copyItem(at: entriesJSONURL, to: backupURL)
            }
        }

        var root: [String: Any]
        if needsManifestUpgrade {
            root = systemRoot ?? ["version": systemVersion ?? 3, "categories": [], "assets": []]

            // Preserve any previously registered LiveScapes custom category & assets when upgrading from an older macOS manifest version.
            if let oldRoot = existingRoot {
                let oldCategories = oldRoot["categories"] as? [[String: Any]] ?? []
                let preservedCategories = oldCategories.filter { ($0["id"] as? String) == customCategoryID }
                if !preservedCategories.isEmpty {
                    var newCategories = root["categories"] as? [[String: Any]] ?? []
                    newCategories.removeAll { ($0["id"] as? String) == customCategoryID }
                    newCategories.insert(contentsOf: preservedCategories, at: 0)
                    root["categories"] = newCategories
                }

                let oldAssets = oldRoot["assets"] as? [[String: Any]] ?? []
                let preservedAssets = oldAssets.filter {
                    ($0["categories"] as? [String])?.contains(customCategoryID) == true
                }
                if !preservedAssets.isEmpty {
                    var newAssets = root["assets"] as? [[String: Any]] ?? []
                    let preservedIDs = Set(preservedAssets.compactMap { ($0["id"] as? String)?.uppercased() })
                    newAssets.removeAll {
                        guard let id = ($0["id"] as? String)?.uppercased() else { return false }
                        return preservedIDs.contains(id)
                    }
                    newAssets.append(contentsOf: preservedAssets)
                    root["assets"] = newAssets
                }
            }
        } else if let existingRoot {
            root = existingRoot
        } else {
            throw NSError(domain: "LiveScapes", code: 20, userInfo: [NSLocalizedDescriptionKey: "Invalid entries.json format."])
        }

        var assets = root["assets"] as? [[String: Any]] ?? []
        let alreadyInManifest = assets.contains { ($0["id"] as? String)?.uppercased() == assetID }

        if !needsRegistration && alreadyInManifest {
            if needsManifestUpgrade {
                let updatedData = try JSONSerialization.data(withJSONObject: root, options: [])
                try updatedData.write(to: entriesJSONURL, options: .atomic)
            }
            return
        }

        var categories = root["categories"] as? [[String: Any]] ?? []
        if !categories.contains(where: { ($0["id"] as? String) == customCategoryID }) {
            let customCat: [String: Any] = [
                "id": customCategoryID,
                "localizedDescriptionKey": "LiveScapes",
                "localizedNameKey": "LiveScapes",
                "preferredOrder": 0,
                "previewImage": thumbURL.absoluteString,
                "representativeAssetID": assetID,
                "subcategories": [
                    [
                        "id": customSubcategoryID,
                        "localizedDescriptionKey": "LiveScapes",
                        "localizedNameKey": "LiveScapes",
                        "preferredOrder": 0,
                        "previewImage": thumbURL.absoluteString,
                        "representativeAssetID": assetID
                    ]
                ]
            ]
            categories.insert(customCat, at: 0)
            root["categories"] = categories
        }

        let newAsset: [String: Any] = [
            "id": assetID,
            "accessibilityLabel": title,
            "localizedNameKey": title,
            "categories": [customCategoryID],
            "subcategories": [customSubcategoryID],
            "includeInShuffle": true,
            "showInTopLevel": true,
            "preferredOrder": 0,
            "pointsOfInterest": ["0": "LS_\(assetID.prefix(8))_0"],
            "shotID": "LS_\(assetID.prefix(8))",
            "previewImage": thumbURL.absoluteString,
            "url-4K-SDR-240FPS": videoURL.absoluteString
        ]

        assets.removeAll { ($0["id"] as? String)?.uppercased() == assetID }
        assets.append(newAsset)
        root["assets"] = assets

        let updatedData = try JSONSerialization.data(withJSONObject: root, options: [])
        try updatedData.write(to: entriesJSONURL, options: .atomic)
    }

    private static func updateIndexPlist(assetID: String, target: OfficialApplyTarget) throws {
        let fm = FileManager.default
        var plistDict: [String: Any] = [:]

        if fm.fileExists(atPath: indexPlistURL.path) {
            let backupURL = indexPlistURL.appendingPathExtension("bak")
            if !fm.fileExists(atPath: backupURL.path) {
                try? fm.copyItem(at: indexPlistURL, to: backupURL)
            }
            let existingData = try Data(contentsOf: indexPlistURL)
            if let loaded = try PropertyListSerialization.propertyList(from: existingData, options: [], format: nil) as? [String: Any] {
                plistDict = loaded
            }
        }

        let configData = try PropertyListSerialization.data(
            fromPropertyList: ["assetID": assetID],
            format: .binary,
            options: 0
        )

        let encodedOptionsData = try PropertyListSerialization.data(
            fromPropertyList: [
                "values": [
                    "aerialShuffleFrequency": [
                        "picker": [
                            "_0": ["id": "shuffle_never"]
                        ]
                    ]
                ]
            ],
            format: .binary,
            options: 0
        )

        let now = Date()
        let contentEntry: [String: Any] = [
            "Content": [
                "Choices": [
                    [
                        "Configuration": configData,
                        "Files": [] as [Any],
                        "Provider": "com.apple.wallpaper.choice.aerials"
                    ]
                ],
                "EncodedOptionValues": encodedOptionsData
            ],
            "LastSet": now,
            "LastUse": now
        ]

        let section: [String: Any]
        switch target {
        case .both:
            section = [
                "Linked": contentEntry,
                "Type": "linked"
            ]
        case .desktop:
            let existing = (plistDict["AllSpacesAndDisplays"] as? [String: Any])
                ?? (plistDict["SystemDefault"] as? [String: Any])
            let existingIdle = existing?["Idle"] ?? existing?["Linked"] ?? contentEntry
            section = [
                "Desktop": contentEntry,
                "Idle": existingIdle,
                "Type": "individual"
            ]
        case .lockScreen:
            let existing = (plistDict["AllSpacesAndDisplays"] as? [String: Any])
                ?? (plistDict["SystemDefault"] as? [String: Any])
            let existingDesktop = existing?["Desktop"] ?? existing?["Linked"] ?? contentEntry
            section = [
                "Desktop": existingDesktop,
                "Idle": contentEntry,
                "Type": "individual"
            ]
        }

        plistDict["AllSpacesAndDisplays"] = section
        plistDict["SystemDefault"] = section
        // Clear per-display and per-space overrides so AllSpacesAndDisplays takes effect everywhere
        plistDict["Displays"] = [String: Any]()
        plistDict["Spaces"] = [String: Any]()

        let outData = try PropertyListSerialization.data(fromPropertyList: plistDict, format: .binary, options: 0)
        try outData.write(to: indexPlistURL, options: .atomic)
    }

    private static func restartWallpaperAgent() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        task.arguments = ["WallpaperAgent", "WallpaperAerialsExtension", "WallpaperVideoExtension"]
        try? task.run()
        task.waitUntilExit()
    }

    /// Scans top-level QuickTime boxes and returns true if the moov atom contains both `tscl` and `tsas`
    /// temporal scalability sample groups required by macOS WallpaperExtensionKit for smooth unlock ramp-down.
    private static func hasTemporalScalabilityLayers(url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }

        let fileSize = (try? handle.seekToEnd()) ?? 0
        var offset: UInt64 = 0
        let tscl = Data("tscl".utf8)
        let tsas = Data("tsas".utf8)

        while offset + 8 <= fileSize {
            do {
                try handle.seek(toOffset: offset)
                guard let header = try handle.read(upToCount: 8), header.count == 8 else { break }
                let size32 = header.withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
                let boxType = String(bytes: header[4..<8], encoding: .isoLatin1) ?? ""
                var boxSize = UInt64(size32)
                var headerSize: UInt64 = 8

                if size32 == 1 {
                    guard let ext = try handle.read(upToCount: 8), ext.count == 8 else { break }
                    boxSize = ext.withUnsafeBytes { $0.load(as: UInt64.self).bigEndian }
                    headerSize = 16
                } else if size32 == 0 {
                    boxSize = fileSize - offset
                }

                guard boxSize >= headerSize, offset + boxSize <= fileSize else { break }

                if boxType == "moov" {
                    let payloadSize = Int(min(boxSize - headerSize, 32 * 1024 * 1024))
                    guard let moovData = try handle.read(upToCount: payloadSize) else { return false }
                    return moovData.range(of: tscl) != nil && moovData.range(of: tsas) != nil
                }
                offset += boxSize
            } catch {
                return false
            }
        }
        return false
    }

    private static func installTemporalVideo(sourceURL: URL, destinationURL: URL) async throws {
        let fm = FileManager.default
        let durationSeconds = try await videoDurationSeconds(url: sourceURL)
        let sourceHasTSCL = hasTemporalScalabilityLayers(url: sourceURL)

        if sourceHasTSCL {
            if durationSeconds > 0 && durationSeconds < 120 {
                try await extendAndExportMOV(sourceURL: sourceURL, destinationURL: destinationURL, targetDuration: 180)
            } else if sourceURL.pathExtension.lowercased() == "mov" {
                try fm.copyItem(at: sourceURL, to: destinationURL)
            } else {
                try await convertToMOV(sourceURL: sourceURL, destinationURL: destinationURL)
            }
            return
        }

        if durationSeconds > 0 && durationSeconds < 120 {
            let tempSingleURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("LiveScapes-tscl-\(UUID().uuidString).mov")
            defer { try? fm.removeItem(at: tempSingleURL) }
            try await encodeTemporalHEVC(sourceURL: sourceURL, destinationURL: tempSingleURL)
            try await extendAndExportMOV(sourceURL: tempSingleURL, destinationURL: destinationURL, targetDuration: 180)
        } else {
            try await encodeTemporalHEVC(sourceURL: sourceURL, destinationURL: destinationURL)
        }
    }

    /// Re-encodes a single clip as Closed-GOP HEVC with `tscl`/`tsas` temporal sub-layers using VideoToolbox
    /// so macOS WallpaperExtensionKit ramps up/down cleanly without VideoSampleReadingErrors Code=4.
    private static func encodeTemporalHEVC(sourceURL: URL, destinationURL: URL) async throws {
        try? FileManager.default.removeItem(at: destinationURL)

        let asset = AVURLAsset(url: sourceURL)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let track = videoTracks.first else {
            try await convertToMOV(sourceURL: sourceURL, destinationURL: destinationURL)
            return
        }

        let naturalSize = try await track.load(.naturalSize)
        let preferredTransform = try await track.load(.preferredTransform)
        let nominalFPS = Double(try await track.load(.nominalFrameRate))
        let fps = nominalFPS > 1.0 ? nominalFPS : 30.0

        // Keep base temporal layer >= 15fps (on 30fps+ clips) to avoid choppy ramp-up stutter on Lock Screen,
        // while still generating `tscl`/`tsas` temporal scalability layers for smooth unlock ramp-down.
        let baseLayerFPS: Double = fps >= 60.0 ? max(15.0, fps / 4.0) : max(10.0, fps / 2.0)

        let width = max(2, Int(abs(naturalSize.width)) & ~1)
        let height = max(2, Int(abs(naturalSize.height)) & ~1)
        let targetBitRate = (width * height >= 3_840 * 2_000) ? 25_000_000 : 14_000_000

        let reader = try AVAssetReader(asset: asset)
        let readerOutput = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ])
        readerOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(readerOutput) else {
            try await convertToMOV(sourceURL: sourceURL, destinationURL: destinationURL)
            return
        }
        reader.add(readerOutput)

        let writer = try AVAssetWriter(outputURL: destinationURL, fileType: .mov)
        let compressionProps: [String: Any] = [
            kVTCompressionPropertyKey_AllowOpenGOP as String: false,
            kVTCompressionPropertyKey_BaseLayerFrameRate as String: baseLayerFPS,
            AVVideoExpectedSourceFrameRateKey: fps,
            AVVideoAverageBitRateKey: targetBitRate
        ]
        let writerInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: compressionProps
        ])
        writerInput.expectsMediaDataInRealTime = false
        writerInput.transform = preferredTransform
        guard writer.canAdd(writerInput) else {
            try await convertToMOV(sourceURL: sourceURL, destinationURL: destinationURL)
            return
        }
        writer.add(writerInput)

        guard reader.startReading() else {
            throw reader.error ?? NSError(domain: "LiveScapes", code: 26, userInfo: [NSLocalizedDescriptionKey: "Failed to start reading video."])
        }
        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "LiveScapes", code: 27, userInfo: [NSLocalizedDescriptionKey: "Failed to start writing HEVC video."])
        }
        writer.startSession(atSourceTime: .zero)

        let pumpQueue = DispatchQueue(label: "com.local.LiveScapes.temporalEncode", qos: .userInitiated)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var resumed = false
            writerInput.requestMediaDataWhenReady(on: pumpQueue) {
                while writerInput.isReadyForMoreMediaData {
                    if let sampleBuffer = readerOutput.copyNextSampleBuffer() {
                        if !writerInput.append(sampleBuffer) {
                            reader.cancelReading()
                            writerInput.markAsFinished()
                            if !resumed {
                                resumed = true
                                let err = writer.error ?? NSError(domain: "LiveScapes", code: 28, userInfo: [NSLocalizedDescriptionKey: "Failed appending video frame."])
                                continuation.resume(throwing: err)
                            }
                            return
                        }
                    } else {
                        writerInput.markAsFinished()
                        if !resumed {
                            resumed = true
                            if reader.status == .failed {
                                let err = reader.error ?? NSError(domain: "LiveScapes", code: 29, userInfo: [NSLocalizedDescriptionKey: "Video reader failed during temporal HEVC encode."])
                                continuation.resume(throwing: err)
                            } else {
                                continuation.resume()
                            }
                        }
                        return
                    }
                }
            }
        }

        await writer.finishWriting()
        if writer.status != .completed {
            throw writer.error ?? NSError(domain: "LiveScapes", code: 30, userInfo: [NSLocalizedDescriptionKey: "Temporal HEVC export did not complete."])
        }
    }

    private static func generateThumbnail(for videoURL: URL, savingTo thumbURL: URL) async throws {
        let asset = AVURLAsset(url: videoURL)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 960, height: 540)

        let time = CMTime(seconds: 0.5, preferredTimescale: 600)
        let cgImage: CGImage
        do {
            cgImage = try await generator.image(at: time).image
        } catch {
            cgImage = try await generator.image(at: .zero).image
        }

        let bitmap = NSBitmapImageRep(cgImage: cgImage)
        guard let pngData = bitmap.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "LiveScapes", code: 21, userInfo: [NSLocalizedDescriptionKey: "Failed to encode thumbnail PNG."])
        }
        try pngData.write(to: thumbURL, options: .atomic)
    }

    private static func convertToMOV(sourceURL: URL, destinationURL: URL) async throws {
        let asset = AVURLAsset(url: sourceURL)
        try await exportMOV(
            asset: asset,
            destinationURL: destinationURL,
            presets: [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality]
        )
    }

    private static func videoDurationSeconds(url: URL) async throws -> Double {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        return CMTimeGetSeconds(duration)
    }

    /// Repeats short clips in an AVMutableComposition using passthrough export so Lock Screen playback doesn't stop after a few seconds.
    private static func extendAndExportMOV(sourceURL: URL, destinationURL: URL, targetDuration: Double) async throws {
        let asset = AVURLAsset(url: sourceURL)
        let duration = try await asset.load(.duration)
        let clipSeconds = CMTimeGetSeconds(duration)
        guard clipSeconds > 0 else {
            try await convertToMOV(sourceURL: sourceURL, destinationURL: destinationURL)
            return
        }

        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let sourceVideoTrack = videoTracks.first else {
            try await convertToMOV(sourceURL: sourceURL, destinationURL: destinationURL)
            return
        }

        let composition = AVMutableComposition()
        guard let compVideoTrack = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            try await convertToMOV(sourceURL: sourceURL, destinationURL: destinationURL)
            return
        }

        let preferredTransform = try await sourceVideoTrack.load(.preferredTransform)
        compVideoTrack.preferredTransform = preferredTransform

        let trackRange = try await sourceVideoTrack.load(.timeRange)
        let trackDuration = CMTimeGetSeconds(trackRange.duration) > 0 ? trackRange.duration : duration
        let effectiveSeconds = max(CMTimeGetSeconds(trackDuration), clipSeconds)

        let repeatCount = max(2, min(60, Int(ceil(targetDuration / effectiveSeconds))))
        var insertTime = CMTime.zero
        let timeRange = CMTimeRange(start: trackRange.start, duration: trackDuration)

        for _ in 0..<repeatCount {
            try compVideoTrack.insertTimeRange(timeRange, of: sourceVideoTrack, at: insertTime)
            insertTime = CMTimeAdd(insertTime, trackDuration)
        }

        try await exportMOV(
            asset: composition,
            destinationURL: destinationURL,
            presets: [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality]
        )
    }

    private static func exportMOV(
        asset: AVAsset,
        destinationURL: URL,
        presets: [String] = [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality]
    ) async throws {
        var lastError: Error?

        for preset in presets {
            try? FileManager.default.removeItem(at: destinationURL)
            guard let session = AVAssetExportSession(asset: asset, presetName: preset) else {
                continue
            }
            session.outputURL = destinationURL
            session.outputFileType = .mov
            await session.export()

            if session.status == .completed {
                return
            }
            lastError = session.error
        }

        if let lastError {
            throw lastError
        }
        throw NSError(domain: "LiveScapes", code: 25, userInfo: [NSLocalizedDescriptionKey: "Extended MOV export failed."])
    }
}
