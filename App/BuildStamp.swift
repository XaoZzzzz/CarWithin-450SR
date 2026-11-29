import Foundation

/// 构建标识：CI 构建时由 workflow 覆盖为「run 编号 + commit」，本地构建保持默认值。
/// 用于在日志与设置页确认设备上实际安装的是哪一次构建——排查问题时先核对这里。
enum BuildStamp {
    static let stamp = "dev-local"
}
