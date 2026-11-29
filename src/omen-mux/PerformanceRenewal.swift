struct PerformanceRenewal {
    static let temperatureLimit: UInt8 = 98
    static let temperaturePauseDelay: Duration = .seconds(15)
    private static let maximumSampleGap: Duration = .seconds(3)
    private(set) var pausedForTemperature = false
    private var highTemperatureSince: ContinuousClock.Instant?
    private var lastTemperatureSample: ContinuousClock.Instant?
    private var nextRequest: ContinuousClock.Instant?

    mutating func shouldRenew(at now: ContinuousClock.Instant, onACPower: Bool, temperature: UInt8?) -> Bool {
        guard let temperature, temperature > 0 else {
            highTemperatureSince = nil
            lastTemperatureSample = nil
            nextRequest = nil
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

    mutating func recordRequest(at now: ContinuousClock.Instant) {
        nextRequest = now.advanced(by: .seconds(90))
    }
}
