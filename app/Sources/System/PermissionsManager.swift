import AVFoundation
import AppKit
import ApplicationServices
import Contract
import CoreGraphics
import Foundation

/// Pure Swift macOS permission checker, async requester, and System Settings deep-link helper.
/// Never blocks the main thread and avoids OpenCV/PyObjC camera authorization crashes.
public enum PermissionsManager {
    public enum SettingsPane: String, CaseIterable, Sendable {
        case camera
        case inputMonitoring
        case accessibility

        public var url: URL {
            switch self {
            case .camera:
                return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")!
            case .inputMonitoring:
                return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!
            case .accessibility:
                return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
            }
        }
    }

    // MARK: - Status Checks

    public static func cameraAuthorizationStatus() -> AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .video)
    }

    public static func isCameraAuthorized() -> Bool {
        cameraAuthorizationStatus() == .authorized
    }

    public static func isInputMonitoringAuthorized() -> Bool {
        CGPreflightListenEventAccess()
    }

    public static func isAccessibilityAuthorized() -> Bool {
        AXIsProcessTrusted()
    }

    public static func currentStatus() -> PermissionStatus {
        PermissionStatus(
            camera: isCameraAuthorized(),
            inputMonitoring: isInputMonitoringAuthorized(),
            accessibility: isAccessibilityAuthorized()
        )
    }

    // MARK: - Permission Requests

    /// Requests camera access asynchronously without blocking the main thread.
    public static func requestCameraAccess() async -> Bool {
        let status = cameraAuthorizationStatus()
        switch status {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .video)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    /// Requests Input Monitoring access (macOS opens/registers the app in System Settings).
    @discardableResult
    public static func requestInputMonitoringAccess() -> Bool {
        CGRequestListenEventAccess()
    }

    /// Requests Accessibility access, optionally showing the macOS system prompt.
    @discardableResult
    public static func requestAccessibilityAccess(prompt: Bool = true) -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    // MARK: - System Settings Deep Links

    @discardableResult
    public static func openSystemSettings(for pane: SettingsPane) -> Bool {
        NSWorkspace.shared.open(pane.url)
    }

    /// Opens the first missing permission pane in System Settings (Camera -> Input Monitoring -> Accessibility).
    @discardableResult
    public static func openFirstMissingPermissionPane() -> Bool {
        let status = currentStatus()
        if !status.camera {
            return openSystemSettings(for: .camera)
        }
        if !status.inputMonitoring {
            return openSystemSettings(for: .inputMonitoring)
        }
        if !status.accessibility {
            return openSystemSettings(for: .accessibility)
        }
        return openSystemSettings(for: .accessibility)
    }
}
