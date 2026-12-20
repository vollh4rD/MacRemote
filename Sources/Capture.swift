import Foundation
import ScreenCaptureKit

/// Grabs part of a single window as a JPEG using ScreenCaptureKit. Works even when the window is behind others.
actor CaptureController {
    private var content: SCShareableContent?
    private var fetchedAt = Date.distantPast

    private func scWindow(_ id: CGWindowID) async throws -> SCWindow {
        if Date().timeIntervalSince(fetchedAt) < 10, let w = content?.windows.first(where: { $0.windowID == id }) {
            return w
        }
        let fresh = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        content = fresh
        fetchedAt = Date()
        guard let w = fresh.windows.first(where: { $0.windowID == id }) else {
            throw RemoteError("That window was closed. Pick the app again.", 404)
        }
        return w
    }

    /// Capture `region` (normalized 0...1 of the window) at up to maxWidth x maxHeight pixels, never upscaled.
    func frame(window info: WindowInfo, region: CGRect, maxWidth: Int, maxHeight: Int, quality: Double) async throws -> Data {
        do {
            let window = try await scWindow(info.id)
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let b = info.bounds
            let source = CGRect(x: region.minX * b.width, y: region.minY * b.height,
                                width: region.width * b.width, height: region.height * b.height)
            let scale = CGFloat(filter.pointPixelScale)
            let nativeW = source.width * scale, nativeH = source.height * scale
            let k = min(1, CGFloat(maxWidth) / nativeW, CGFloat(maxHeight) / nativeH)
            let config = SCStreamConfiguration()
            config.sourceRect = source
            config.width = max(2, Int((nativeW * k).rounded()))
            config.height = max(2, Int((nativeH * k).rounded()))
            config.showsCursor = false
            config.ignoreShadowsSingleWindow = true
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            guard let jpeg = Imaging.jpeg(image, quality: quality) else { throw RemoteError("Couldn't encode the frame.") }
            return jpeg
        } catch let error as RemoteError {
            throw error
        } catch {
            if !Permissions.screenRecording {
                throw RemoteError("Live view needs Screen Recording permission for MacRemote on the Mac.", 403)
            }
            throw RemoteError("Couldn't capture the window: \(error.localizedDescription)")
        }
    }
}
