import AVFoundation
import Foundation
import UIKit

struct DeviceRuntimeSnapshot: Equatable {
    let deviceTimezone: String
    let batteryLevel: Int?
    let batteryState: String
    let lowPowerMode: Bool
    let audioRoute: String
}

/// 零系统权限瞬态设备上下文采集器：
/// 读取系统时区、低电量模式、电量档位与充电状态，以及只读 AVAudioSession 当前输出路由（绝不激活会话以免打断音乐）。
@MainActor
enum DeviceRuntimeInspector {
    static func capture() -> DeviceRuntimeSnapshot {
        let device = UIDevice.current
        let prevMonitoring = device.isBatteryMonitoringEnabled
        if !prevMonitoring {
            device.isBatteryMonitoringEnabled = true
        }
        let rawLevel = device.batteryLevel
        let batteryLevel: Int? = rawLevel >= 0
            ? min(100, max(0, Int((Double(rawLevel) * 100.0 / 5.0).rounded()) * 5))
            : nil
        let batteryState: String
        switch device.batteryState {
        case .unplugged: batteryState = "unplugged"
        case .charging: batteryState = "charging"
        case .full: batteryState = "full"
        default: batteryState = "unknown"
        }
        if !prevMonitoring {
            device.isBatteryMonitoringEnabled = false
        }

        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        let audioRoute = classifyAudioRoute(portTypes: outputs.map(\.portType))

        return DeviceRuntimeSnapshot(
            deviceTimezone: TimeZone.current.identifier,
            batteryLevel: batteryLevel,
            batteryState: batteryState,
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            audioRoute: audioRoute
        )
    }

    private static func classifyAudioRoute(portTypes: [AVAudioSession.Port]) -> String {
        if portTypes.contains(.carAudio) {
            return "car_audio"
        }
        if portTypes.contains(.headphones) || portTypes.contains(.headsetMic) || portTypes.contains(.usbAudio) {
            return "headphones"
        }
        if portTypes.contains(.bluetoothA2DP) || portTypes.contains(.bluetoothHFP) || portTypes.contains(.bluetoothLE) {
            return "bluetooth_audio"
        }
        if portTypes.contains(.builtInSpeaker) || portTypes.contains(.builtInReceiver) {
            return "speaker"
        }
        return "other"
    }
}
