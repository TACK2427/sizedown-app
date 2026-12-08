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
            return "解像度と音質をできるだけ元のまま守って圧縮します。"
        case .balanced:
            return "画質・音質・なめらかさをある程度保ちながら小さくします。"
        case .speed:
            return "画質を落としてでも、速く・確実に目標サイズまで小さくします。"
        }
    }

    /// カードに表示する仕様の目安
    var specLines: [String] {
        switch self {
        case .quality:
            return ["解像度: 元のまま（最大4K）", "音質: 元に近い（最大192kbps）", "速さ: ゆっくり（最大6回まで調整）"]
        case .balanced:
            return ["解像度: 動画に合わせて自動調整", "音質: 下限96kbpsで守る", "速さ: ふつう（最大4回まで調整）"]
        case .speed:
            return ["解像度: 大きく落とす場合あり", "音質: 64kbpsまで落とす", "速さ: 最速（ほぼ1回で完了）"]
        }
    }

    /// カードに表示する「こんな時に」
    var recommendation: String {
        switch self {
        case .quality: return "こんな時に: 画質を落としたくない動画に"
        case .balanced: return "こんな時に: 普段使いはこれがおすすめ"
        case .speed: return "こんな時に: 長い動画を急いで送りたい時に"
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
