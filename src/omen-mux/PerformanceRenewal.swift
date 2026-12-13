import Foundation
import notify

// Advisory only. Never feed another process's status back into firmware decisions.
enum RenewalDisplay {
    private static let token: Int32? = {
        var t: Int32 = 0
        return notify_register_check("local.omen.Mux.renewal.\(getuid())", &t) == 0 ? t : nil
    }()
    static func publish(paused: Bool) {
        guard let token else { return }
        let seconds = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1_000_000_000
        notify_set_state(token, (seconds << 1) | (paused ? 1 : 0))
    }
    static func paused() -> Bool? {
        var value: UInt64 = 0
        guard let token, notify_get_state(token, &value) == 0 else { return nil }
        let age = Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9 - Double(value >> 1)
        return (0..<5).contains(age) ? value & 1 != 0 : nil
    }
}

struct PerformanceRenewal {
    static let temperatureLimit: UInt8 = 98
    static let temperaturePauseDelay: Duration = .seconds(15)
    private static let maximumSampleGap: Duration = .seconds(3)
    private(set) var pausedForTemperature = false
    private var highTemperatureSince: ContinuousClock.Instant?
    private var lastTemperatureSample: ContinuousClock.Instant?
    private var retryPending = false
    private var nextRequest: ContinuousClock.Instant?

    mutating func shouldRenew(at now: ContinuousClock.Instant, onACPower: Bool, temperature: UInt8?) -> Bool {
        guard let temperature, temperature > 0 else {
            highTemperatureSince = nil
            lastTemperatureSample = nil
            return false
        }

        if let lastTemperatureSample,
           lastTemperatureSample.duration(to: now) > Self.maximumSampleGap {
            highTemperatureSince = nil
        }
        lastTemperatureSample = now

        if temperature >= Self.temperatureLimit {
            highTemperatureSince = highTemperatureSince ?? now
            if let highTemperatureSince,
               highTemperatureSince.duration(to: now) >= Self.temperaturePauseDelay {
                pausedForTemperature = true
            }
        } else {
            highTemperatureSince = nil
            pausedForTemperature = false
        }
        guard onACPower, !pausedForTemperature else {
            nextRequest = nil
            return false
        }
        return nextRequest.map { now >= $0 } ?? true
    }

    static func canRestorePerformance(onACPower: Bool, temperature: UInt8?) -> Bool {
        guard let temperature else { return false }
        return onACPower && temperature > 0 && temperature < temperatureLimit
    }

    mutating func recordRequest(at now: ContinuousClock.Instant, success: Bool = true) {
        let retrySoon = !success && !retryPending
        retryPending = retrySoon
        nextRequest = now.advanced(by: .seconds(retrySoon ? 10 : 90))
    }
}

// The probe polls every two seconds. After an observation gap allow one
// complete polling period plus scheduling margin before automatic writes.
struct ObservationWindow {
    private var start: ContinuousClock.Instant?
    private var last: ContinuousClock.Instant?

    mutating func ready(at now: ContinuousClock.Instant) -> Bool {
        if let last, last.duration(to: now) > .seconds(3) { start = nil }
        last = now
        guard let start else {
            self.start = now
            return false
        }
        return start.duration(to: now) >= .seconds(3)
    }
}
