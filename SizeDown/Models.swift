import Foundation

/// 圧縮モード（画質優先 / バランス / 速度優先）
enum CompressionMode: String, CaseIterable, Identifiable {
    case quality
    case balanced
    case speed

    var id: String { rawValue }

    var title: String {
        switch self {
        case .quality: return "画質優先"
        case .balanced: return "バランス"
        case .speed: return "速度優先"
        }
    }

    var detail: String {
        switch self {
        case .quality:
            return "解像度を保ったままHEVCでじっくり圧縮。目標サイズに合うまで最大5回まで再調整します。"
        case .balanced:
            return "最大1080pに抑えてHEVC優先で圧縮。画質と速さのちょうどいいところです。"
        case .speed:
            return "最大720p・H.264で一気に圧縮。長い動画でも速く終わります。"
        }
    }

    var icon: String {
        switch self {
        case .quality: return "sparkles"
        case .balanced: return "scale.3d"
        case .speed: return "bolt.fill"
        }
    }
}

/// 選択中のメディア種別
enum MediaKind {
    case video
    case photo
}

/// 画面の状態
enum AppPhase: Equatable {
    case empty
    case ready
    case compressing
    case done
    case error(String)
}

/// バイト数を読みやすい文字列にする
func formatBytes(_ bytes: Int64) -> String {
    if bytes <= 0 { return "0 MB" }
    let mb = Double(bytes) / 1_000_000.0
    if mb >= 100 {
        return String(format: "%.0f MB", mb)
    } else if mb >= 10 {
        return String(format: "%.1f MB", mb)
    } else if mb >= 1 {
        return String(format: "%.2f MB", mb)
    }
    let kb = Double(bytes) / 1_000.0
    return String(format: "%.0f KB", kb)
}

/// 秒数を m:ss 表記にする
func formatDuration(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds > 0 else { return "—" }
    let total = Int(seconds.rounded())
    return String(format: "%d:%02d", total / 60, total % 60)
}
