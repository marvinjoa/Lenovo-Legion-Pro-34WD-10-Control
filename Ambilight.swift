import AppKit
import ScreenCaptureKit

struct AmbilightSettings: Equatable { var area: Int, speed: Int, brightness: Int }   // percent

/// Turns a small picture of the screen into one color per lamp.
enum ScreenColors {
    /// Where each lamp's part of the screen starts and ends, from the lamp positions the strip reports.
    static let edges = [0, 0.215, 0.29, 0.364, 0.437, 0.54, 0.645, 0.75, 1]
    private static let linear = (0...255).map { pow(Double($0) / 255, 2.2) }

    /// Uses only the bottom `area` percent of a BGRA picture; rows nearer the edge count more.
    static func lamps(_ m: UnsafePointer<UInt8>, width w: Int, height h: Int, rowBytes: Int, area: Int) -> [[Double]] {
        // Skip black bars below a film, up to the middle of the picture.
        var bottom = h
        while bottom > h / 2, !(0..<w).contains(where: { x in
            let o = (bottom - 1) * rowBytes + x * 4
            return max(m[o], m[o + 1], m[o + 2]) > 16
        }) { bottom -= 1 }
        if bottom == h / 2 { bottom = h }
        let band = max(1, h * area / 100), top = max(0, bottom - band)
        return (0..<edges.count - 1).map { lamp in
            var c = [0.0, 0.0, 0.0], sum = 0.0
            for y in top..<bottom {
                let near = 0.3 + 0.7 * Double(y - top + 1) / Double(bottom - top)
                for x in Int(edges[lamp] * Double(w))..<Int(edges[lamp + 1] * Double(w)) {
                    let o = y * rowBytes + x * 4, r = linear[Int(m[o + 2])], g = linear[Int(m[o + 1])], b = linear[Int(m[o])]
                    let weight = (0.15 + max(r, g, b) - min(r, g, b)) * near  // strong colors count more than gray
                    c[0] += r * weight; c[1] += g * weight; c[2] += b * weight; sum += weight
                }
            }
            c = c.map { $0 / sum }
            let gray = (c[0] + c[1] + c[2]) / 3
            return c.map { min(1, max(0, gray + ($0 - gray) * 1.35)) }
        }
    }
}

/// Makes the rear light follow the bottom edge of the monitor's picture. Pictures are only averaged
/// in memory; nothing is stored or sent anywhere.
final class Ambilight: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    /// Called on any queue with a problem to show, or nil once it is solved.
    var report: (String?) -> Void = { _ in }

    private let queue = DispatchQueue(label: "legion.ambilight", qos: .userInitiated)
    // Everything below is used on `queue` only.
    private var run = 0                   // 0 while stopped; otherwise identifies the current start
    private var lastRun = 0
    private var settings = AmbilightSettings(area: 25, speed: 25, brightness: 100)
    private var strip: LampStrip?
    private var stream: SCStream?
    private var timer: DispatchSourceTimer?
    private var target: [[Double]]?
    private var shown = [[Double]](repeating: [0, 0, 0], count: 8)
    private var sent: [RGB] = []
    private var retryAt = Date.distantPast
    private var failing = false

    var isRunning: Bool { queue.sync { run != 0 } }
    func update(_ s: AmbilightSettings) { queue.async { self.settings = s } }

    func start(_ s: AmbilightSettings) {
        queue.async {
            self.end()
            self.lastRun += 1
            self.run = self.lastRun
            self.settings = s
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now(), repeating: .milliseconds(33))  // the strip needs at least 20 ms between updates
            t.setEventHandler { [weak self = self] in self?.tick() }
            t.resume()
            self.timer = t
            self.capture(self.run)
        }
    }

    /// When this returns, nothing more is sent to the strip.
    func stop() {
        let wasRunning = queue.sync { () -> Bool in defer { end() }; return run != 0 }
        if wasRunning { usleep(25_000) }
    }

    private func end() {
        run = 0
        timer?.cancel(); timer = nil
        stream?.stopCapture { _ in }; stream = nil
        strip = nil; target = nil; sent = []; failing = false; retryAt = .distantPast
        shown = [[Double]](repeating: [0, 0, 0], count: 8)
    }

    private func capture(_ id: Int) {
        Task {
            do {
                let number = await MainActor.run {
                    NSScreen.screens.first { $0.localizedName.contains("34WD-10") }?
                        .deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
                }
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let display = content.displays.first(where: { $0.displayID == number }) else { throw DDCError("The monitor's picture was not found.") }
                let c = SCStreamConfiguration()
                c.width = 172; c.height = 72
                c.showsCursor = false
                c.pixelFormat = kCVPixelFormatType_32BGRA
                c.colorSpaceName = CGColorSpace.sRGB
                c.minimumFrameInterval = CMTime(value: 1, timescale: 30)
                let s = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: c, delegate: self)
                try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
                guard queue.sync(execute: { () -> Bool in if self.run == id { self.stream = s }; return self.run == id }) else { return }
                try await s.startCapture()
                // Stopped while starting: make sure the capture ends too.
                if queue.sync(execute: { self.run != id }) { try? await s.stopCapture() }
            } catch { queue.async { self.captureFailed(error, id) } }
        }
    }

    func stream(_ s: SCStream, didStopWithError error: Error) {
        queue.async { if s === self.stream { self.captureFailed(error, self.run) } }
    }

    private func captureFailed(_ error: Error, _ id: Int) {
        guard id != 0, run == id else { return }
        stream = nil
        let e = error as NSError
        if e.domain == SCStreamErrorDomain, [SCStreamError.userStopped.rawValue, SCStreamError.userDeclined.rawValue].contains(e.code) {
            end()
            report("Screen recording was stopped, so Ambilight is paused.")
        } else {  // for example while displays change
            report("Ambilight can't read the screen: \(error.localizedDescription)")
            queue.asyncAfter(deadline: .now() + 3) { if self.run == id, self.stream == nil { self.capture(id) } }
        }
    }

    func stream(_ s: SCStream, didOutputSampleBuffer b: CMSampleBuffer, of type: SCStreamOutputType) {
        guard s === stream, let p = b.imageBuffer else { return }
        CVPixelBufferLockBaseAddress(p, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(p, .readOnly) }
        guard let m = CVPixelBufferGetBaseAddress(p)?.assumingMemoryBound(to: UInt8.self) else { return }
        if target == nil { report(nil) }
        target = ScreenColors.lamps(m, width: CVPixelBufferGetWidth(p), height: CVPixelBufferGetHeight(p),
                                    rowBytes: CVPixelBufferGetBytesPerRow(p), area: settings.area)
    }

    private func tick() {
        guard let target, Date() >= retryAt else { return }
        let step = Double(settings.speed) / 100, level = Double(settings.brightness) / 100 * 255
        for i in shown.indices { for k in 0..<3 { shown[i][k] += (target[i][k] - shown[i][k]) * step } }
        let colors = shown.map { c in RGB(red: UInt8((c[0] * level).rounded()), green: UInt8((c[1] * level).rounded()), blue: UInt8((c[2] * level).rounded())) }
        guard colors != sent else { return }
        do {
            if strip == nil {
                let s = try LampStrip()
                try s.takeControl()
                strip = s
                return  // leave the strip a pause before the first colors
            }
            try strip?.paint(each: colors)
            sent = colors
            if failing { failing = false; report(nil) }
        } catch {  // unplugged or switched off: try again every second
            strip = nil; sent = []
            retryAt = Date().addingTimeInterval(1)
            if !failing { failing = true; report("\(error)") }
        }
    }
}
