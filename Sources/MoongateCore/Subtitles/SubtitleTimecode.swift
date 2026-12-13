import Foundation

/// 字幕时间的数值边界，与现有 SRT/VTT 两位小时格式一致（最大 99:59:59,999）。
/// 解析拒绝 NaN、无穷、负数和超界值；格式化先限定到可表示范围再取整，
/// 避免超大有限数在整数转换时崩溃。
enum SubtitleTimecode {
    static let maximumSeconds = 359_999.999 // 99:59:59,999

    static func isSupportedSeconds(_ seconds: Double) -> Bool {
        seconds.isFinite && seconds >= 0 && seconds <= maximumSeconds
    }

    static func seconds(fromSRTTime value: String) -> Double? {
        let parts = value.replacingOccurrences(of: ",", with: ".").split(separator: ":")
        guard parts.count == 3,
              let hours = Int(parts[0]),
              let minutes = Int(parts[1]),
              let seconds = Double(parts[2]) else {
            return nil
        }
        let total = Double(hours) * 3_600 + Double(minutes) * 60 + seconds
        return isSupportedSeconds(total) ? total : nil
    }

    static func srtTime(from seconds: Double) -> String {
        let bounded = seconds.isNaN ? 0 : min(max(0, seconds), maximumSeconds)
        let totalMilliseconds = Int((bounded * 1000).rounded())
        let milliseconds = totalMilliseconds % 1000
        let totalSeconds = totalMilliseconds / 1000
        let secondsPart = totalSeconds % 60
        let minutesPart = (totalSeconds / 60) % 60
        let hoursPart = totalSeconds / 3_600
        return String(format: "%02d:%02d:%02d,%03d", hoursPart, minutesPart, secondsPart, milliseconds)
    }
}
