import CoreMotion

/// "Tilt decides": one reading of which way gravity points, taken at the start press once the
/// microphone runs. Never waited for longer than `capMs`; no reading = the caller's default.
/// Raw motion needs no permission, and nothing is stored but the one log line.
@MainActor
enum DotTilt {
    struct Sample {
        let x, y, z: Double
        let source: String
        let ms: Int
        /// Lying roughly flat (within about 25° of horizontal), screen up or down. z is the
        /// axis through the screen: -1 = flat on a table, 0 = held upright.
        var flat: Bool { abs(z) >= DotTilt.flatZ }
        var text: String { String(format: "gravity=(%.2f,%.2f,%.2f) source=%@ ms=%d", x, y, z, source, ms) }
    }

    nonisolated static let capMs = 120.0
    nonisolated static let flatZ = 0.9
    private static let manager = CMMotionManager()

    static func sample() async -> Sample? {
        let began = DotLog.nowMs()
        guard manager.isDeviceMotionAvailable || manager.isAccelerometerAvailable else { return nil }
        manager.deviceMotionUpdateInterval = 0.01
        manager.accelerometerUpdateInterval = 0.01
        manager.startDeviceMotionUpdates()
        manager.startAccelerometerUpdates()
        defer {
            manager.stopDeviceMotionUpdates()
            manager.stopAccelerometerUpdates()
        }
        while true {
            let waited = DotLog.nowMs() - began
            if let gravity = manager.deviceMotion?.gravity {
                return Sample(x: gravity.x, y: gravity.y, z: gravity.z, source: "deviceMotion", ms: Int(waited))
            }
            // The fused reading can take a moment; after half the allowance the raw
            // accelerometer (gravity plus whatever the hand is doing) is good enough.
            if waited >= capMs / 2, let raw = manager.accelerometerData?.acceleration {
                let size = (raw.x * raw.x + raw.y * raw.y + raw.z * raw.z).squareRoot()
                if size > 0.5 {
                    return Sample(x: raw.x / size, y: raw.y / size, z: raw.z / size, source: "accelerometer", ms: Int(waited))
                }
            }
            if waited >= capMs { return nil }
            try? await Task.sleep(for: .milliseconds(8))
        }
    }
}
