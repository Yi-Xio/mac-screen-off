import Foundation

struct ShakeDetector {
    private let timeWindow: TimeInterval = 0.9
    private let minimumStroke = 16.0
    private var extreme: Double?
    private var direction: Double = 0
    private var lastTime: TimeInterval?
    private var strokes: [TimeInterval] = []

    mutating func moved(to x: Double, at time: TimeInterval) -> Bool {
        guard x.isFinite, time.isFinite else { return false }
        defer { lastTime = time }
        guard let peak = extreme, let lastTime, time >= lastTime, time - lastTime <= timeWindow else {
            extreme = x
            direction = 0
            strokes.removeAll(keepingCapacity: true)
            return false
        }
        let delta = x - peak
        if direction == 0 {
            guard abs(delta) >= minimumStroke else { return false }
            direction = delta > 0 ? 1 : -1
        } else if delta * direction > 0 {
            extreme = x
            return false
        } else {
            guard delta * direction <= -minimumStroke else { return false }
            direction = -direction
        }
        extreme = x
        strokes.removeAll { time - $0 > timeWindow }
        strokes.append(time)
        return strokes.count >= 3
    }
}
