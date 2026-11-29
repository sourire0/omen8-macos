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
                if result.success && !ProfileControl.save(target) { return (false, "档位已切换，偏好保存失败。") }
                return result
            } ?? (false, "无法锁定性能档设置。")
            print(result.output)
            exit(result.success ? 0 : 1)
        }
        guard CommandLine.arguments.count == 1 else { exit(64) }

        let log = Logger(subsystem: "local.omen.Mux", category: "ProfileService")
        let clock = ContinuousClock()
        var renewal = PerformanceRenewal()
        var activeTarget: String?
        var nextRestore = clock.now
        while true {
            _ = ProfileControl.locked {
                guard let target = ProfileControl.savedTarget(), let state = ProfileControl.state(),
                      state.writable, state.autonomous != nil else { return }
                if activeTarget != target {
                    activeTarget = target
                    renewal = PerformanceRenewal()
                    nextRestore = clock.now
                }
                if !state.matches(target) {
                    guard clock.now >= nextRestore else { return }
                    nextRestore = clock.now.advanced(by: .seconds(10))
                    let result = ProfileControl.apply(target, cli: cli)
                    if result.success {
                        renewal.recordRequest(at: clock.now)
                        log.notice("Restored profile \(target, privacy: .public)")
                    } else {
                        log.error("Restore failed: \(result.output, privacy: .public)")
                    }
                    return
                }
                if target == "performance", state.gaming {
                    let wasPaused = renewal.pausedForTemperature
                    let shouldRenew = renewal.shouldRenew(at: clock.now,
                                                          onACPower: ProfileControl.onACPower(),
                                                          temperature: state.temperature)
                    if !wasPaused && renewal.pausedForTemperature {
                        log.notice("Paused firmware renewal after CPU stayed at or above 98C for 15 seconds")
                    } else if wasPaused && !renewal.pausedForTemperature {
                        log.notice("Resumed firmware renewal after CPU fell below 98C")
                    }
                    if shouldRenew {
                        let result = ProfileControl.run(cli, ["gaming-profile", "performance"])
                        renewal.recordRequest(at: clock.now)
                        if result.success {
                            log.notice("Firmware accepted performance profile renewal")
                        } else {
                            log.error("Renewal failed: \(result.output, privacy: .public)")
                        }
                    }
                }
            }
            Thread.sleep(forTimeInterval: 1)
        }
    }
}
