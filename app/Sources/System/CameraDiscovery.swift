import AVFoundation
import Contract
import Foundation

/// A discovered macOS video capture device with metadata used to choose a sensible default.
public struct DiscoveredCamera: Equatable, Identifiable, Sendable {
    public var id: String { uniqueID }
    public var uniqueID: String
    public var localizedName: String
    public var isBuiltIn: Bool
    public var isContinuityCamera: Bool
    public var index: Int

    public init(
        uniqueID: String,
        localizedName: String,
        isBuiltIn: Bool,
        isContinuityCamera: Bool,
        index: Int
    ) {
        self.uniqueID = uniqueID
        self.localizedName = localizedName
        self.isBuiltIn = isBuiltIn
        self.isContinuityCamera = isContinuityCamera
        self.index = index
    }

    public var deviceInfo: CameraDeviceInfo {
        CameraDeviceInfo(id: uniqueID, name: localizedName, index: index)
    }
}

/// Discovers macOS cameras via `AVCaptureDevice`, preferring the built-in wide-angle camera
/// and never defaulting to an iPhone Continuity Camera when a local camera exists.
public enum CameraDiscovery {
    /// Enumerates video capture devices on this Mac. Does not open or start any capture session.
    public static func availableCameras() -> [DiscoveredCamera] {
        var deviceTypes: [AVCaptureDevice.DeviceType] = [
            .builtInWideAngleCamera,
            .external,
        ]
        if #available(macOS 14.0, *) {
            deviceTypes.append(.continuityCamera)
        }
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: deviceTypes,
            mediaType: .video,
            position: .unspecified
        )

        return session.devices.enumerated().map { idx, device in
            let isBuiltIn = device.deviceType == .builtInWideAngleCamera
            let isContinuity: Bool
            if #available(macOS 14.0, *) {
                isContinuity = device.deviceType == .continuityCamera
                    || isContinuityByNameOrModel(name: device.localizedName, modelID: device.modelID)
            } else {
                isContinuity = isContinuityByNameOrModel(name: device.localizedName, modelID: device.modelID)
            }
            return DiscoveredCamera(
                uniqueID: device.uniqueID,
                localizedName: device.localizedName,
                isBuiltIn: isBuiltIn,
                isContinuityCamera: isContinuity,
                index: idx
            )
        }
    }

    /// Selects the preferred default camera:
    /// 1. Built-in wide-angle camera (never iPhone Continuity Camera).
    /// 2. First non-Continuity external camera.
    /// 3. Fallback to first available camera only if Continuity Camera is the sole device.
    public static func preferredDefault(from cameras: [DiscoveredCamera]) -> DiscoveredCamera? {
        if let builtIn = cameras.first(where: { $0.isBuiltIn && !$0.isContinuityCamera }) {
            return builtIn
        }
        if let external = cameras.first(where: { !$0.isContinuityCamera }) {
            return external
        }
        return cameras.first
    }

    /// Maps a saved `uniqueID` to the currently available cameras, falling back to `preferredDefault`.
    public static func resolve(
        savedUniqueID: String?,
        available: [DiscoveredCamera]
    ) -> DiscoveredCamera? {
        if let saved = savedUniqueID, !saved.isEmpty,
           let match = available.first(where: { $0.uniqueID == saved }) {
            return match
        }
        return preferredDefault(from: available)
    }

    /// Maps a saved `uniqueID` to the engine's reported device list (matching by ID, then name).
    public static func resolveEngineDevice(
        savedUniqueID: String?,
        discovered: [DiscoveredCamera],
        engineDevices: [CameraDeviceInfo]
    ) -> CameraDeviceInfo? {
        guard let target = resolve(savedUniqueID: savedUniqueID, available: discovered) else {
            return engineDevices.first
        }
        if let exactID = engineDevices.first(where: { $0.id == target.uniqueID }) {
            return exactID
        }
        if let byName = engineDevices.first(where: { $0.name.caseInsensitiveCompare(target.localizedName) == .orderedSame }) {
            return byName
        }
        return engineDevices.first(where: { $0.index == target.index }) ?? engineDevices.first
    }

    private static func isContinuityByNameOrModel(name: String, modelID: String) -> Bool {
        let lowerName = name.lowercased()
        let lowerModel = modelID.lowercased()
        return lowerName.contains("iphone")
            || lowerName.contains("continuity")
            || lowerModel.contains("iphone")
            || lowerModel.contains("continuity")
    }
}
