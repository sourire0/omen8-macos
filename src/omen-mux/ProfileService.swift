import notify
import Foundation
import OSLog

@main
enum ProfileService {
    static func main() {
        let cli = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
            .appendingPathComponent("omen-mux").path
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--select" {
            let target = CommandLine.arguments[2]
            let result: (success: Bool, output: String) = ProfileControl.locked {
                let result = ProfileControl.apply(target, cli: cli)
                if result.success { ProfileControl.recordAccepted(target) }
                if result.success && !ProfileControl.save(target) { return (false, "档位已切换，偏好保存失败。") }
                return result
            } ?? (false, "无法锁定性能档设置。")
            print(result.output)
            exit(result.success ? 0 : 1)
        }
        guard CommandLine.arguments.count == 1 else { exit(64) }

        Thread.current.qualityOfService = .utility
        let log = Logger(subsystem: "local.omen.Mux", category: "ProfileService")
        let clock = ContinuousClock()
        var renewal = PerformanceRenewal()
        var activeTarget: String?
        var nextRestore = clock.now
        var observation = ObservationWindow()
        var restoreDelay = 10
        var suspended = false
        let changed = DispatchSemaphore(value: 0)
        var token: Int32 = 0
        let watching = notify_register_dispatch(ProfileControl.changeEvent, &token, .global(qos: .utility)) { _ in
            changed.signal()
        } == 0
        while true {
            var idleDelay: Int?
            if SystemActivity.darkWake {
                if !suspended {
                    log.notice("DarkWake: suspending profile checks and firmware renewal")
                    suspended = true
                    observation = ObservationWindow()
                }
                Thread.sleep(forTimeInterval: 10)
                continue
            }
            if suspended {
                suspended = false
                log.notice("Full wake: waiting for fresh telemetry")
            }
            _ = ProfileControl.locked(wait: false) {
                guard var target = ProfileControl.savedTarget(), let snapshot = MuxSnapshot.read(),
                      let state = ProfileControl.state(snapshot),
                      state.writable, state.autonomous != nil else {
                    observation = ObservationWindow()
                    return
                }
                let ready = observation.ready(at: clock.now)
                // Longer idle gaps reset observation. Require fresh samples before any write.
                if target == "economy", activeTarget == target, state.matches(target),
                   snapshot.allowsEconomy, snapshot.number("OmenMuxPendingMode") != 1 {
                    idleDelay = 10
                    return
                }
                if target == "balanced", activeTarget == target, state.matches(target),
                   !ProfileControl.ownsDisplay, !ProfileControl.ownsSaver {
                    idleDelay = 5
                    return
                }
                guard ready else { return }
                if target == "economy" {
                    guard snapshot.live,
                          let mode = snapshot.number("OmenMuxModeByte") else { return }
                    if (mode & 0x7f) == 1 || snapshot.number("OmenMuxPendingMode") == 1 {
                        target = "balanced"
                        guard ProfileControl.save(target) else { return }
                    } else if !snapshot.allowsEconomy { return }
                }
                if activeTarget != target || (target != "economy" && (ProfileControl.ownsDisplay || ProfileControl.ownsSaver)) {
                    if state.matches(target) && !ProfileControl.saver(target == "economy") { return }
                    restoreDelay = 10
                    activeTarget = target
                    renewal = PerformanceRenewal()
                    nextRestore = clock.now
                }
                if !state.matches(target) {
                    guard clock.now >= nextRestore else { return }
                    if target == "performance" {
                        guard PerformanceRenewal.canRestorePerformance(
                            onACPower: ProfileControl.onACPower(), temperature: state.temperature
                        ) else { return }
                    }
                    let result = ProfileControl.apply(target, cli: cli)
                    nextRestore = clock.now.advanced(by: .seconds(restoreDelay))
                    restoreDelay = result.success ? 10 : min(90, restoreDelay * 2)
                    if result.success {
                        ProfileControl.recordAccepted(target)
                        renewal.recordRequest(at: clock.now)
                        log.notice("Restored profile \(target, privacy: .public)")
                    } else {
                        log.error("Restore failed: \(result.output, privacy: .public)")
                    }
                    return
                }
                restoreDelay = 10
                if target == "performance", state.gaming {
                    let wasPaused = renewal.pausedForTemperature
                    let shouldRenew = renewal.shouldRenew(at: clock.now,
                                                          onACPower: ProfileControl.onACPower(),
                                                          temperature: state.temperature)
                    if state.temperature != nil { RenewalDisplay.publish(paused: renewal.pausedForTemperature) }
                    if !wasPaused && renewal.pausedForTemperature {
                        log.notice("Paused firmware renewal after CPU stayed at or above 98C for 15 seconds")
                    } else if wasPaused && !renewal.pausedForTemperature {
                        log.notice("Resumed firmware renewal after CPU fell below 98C")
                    }
                    if shouldRenew {
                        if let age = ProfileControl.recentRequestAge() {
                            renewal.recordRequest(at: clock.now - age)
                            log.debug("Reused recent performance request")
                            return
                        }
                        let result = ProfileControl.run(cli, ["gaming-profile", "performance"])
                        renewal.recordRequest(at: clock.now, success: result.success)
                        if result.success {
                            ProfileControl.recordAccepted(target)
                            log.notice("Firmware accepted performance profile renewal")
                        } else {
                            log.error("Renewal failed: \(result.output, privacy: .public)")
                        }
                    }
                }
            }
            let fallback = activeTarget == "economy" ? 2 : 1
            let delay = watching ? (idleDelay ?? fallback) : fallback
            _ = changed.wait(timeout: .now() + .seconds(delay))
        }
    }
}
