import Foundation

/// 构建标识：CI 构建时由 workflow 覆盖为「版本号 · 构建号 · commit」，
/// 本地构建保持下面的默认值。用于在日志与设置页确认设备上实际装的是哪一版。
enum BuildStamp {
    static let stamp = "v0.3.5 · 本地构建"
    static let version = "0.3.5"
    static let build = "42"
}
