import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// 写真を目標サイズ以下になるまで品質・解像度を下げながら再エンコードする
enum PhotoCompressor {

    struct Result {
        let data: Data
        let fileExtension: String
        /// 目標サイズに収まったかどうか（false = 最善努力でも超過）
        let metTarget: Bool
    }

    enum PhotoError: LocalizedError {
        case cannotDecode
        case cannotEncode

        var errorDescription: String? {
            switch self {
            case .cannotDecode: return "写真を読み込めませんでした。"
            case .cannotEncode: return "写真の書き出しに失敗しました。"
            }
        }
    }

    /// 元データがすでに目標以下ならそのまま返す。それ以外は JPEG / HEIC の小さい方で収める。
    static func compress(originalData: Data, targetBytes: Int64) throws -> Result {
        if Int64(originalData.count) <= targetBytes {
            let ext = Self.isHEIC(originalData) ? "heic" : "jpg"
            return Result(data: originalData, fileExtension: ext, metTarget: true)
        }
        guard let image = UIImage(data: originalData) else {
            throw PhotoError.cannotDecode
        }
        // 向きを正規化した画像を用意
        let normalized = image.normalizedUp()

        var best: Result?
        let scaleSteps: [CGFloat] = [1.0, 0.85, 0.7, 0.55, 0.45, 0.35, 0.28, 0.22]
        let qualities: [CGFloat] = [0.9, 0.8, 0.7, 0.6, 0.5, 0.4, 0.3, 0.2, 0.12]

        for scale in scaleSteps {
            let candidate = scale == 1.0 ? normalized : normalized.scaled(by: scale)
            for quality in qualities {
                // HEICの方が小さくなることが多いので両方試して小さい方を採用
                let heic = encode(candidate, type: .heic, quality: quality)
                let jpeg = encode(candidate, type: .jpeg, quality: quality)
                let options: [(Data, String)] = [
                    heic.map { ($0, "heic") },
                    jpeg.map { ($0, "jpg") }
                ].compactMap { $0 }
                guard let smallest = options.min(by: { $0.0.count < $1.0.count }) else { continue }
                let result = Result(data: smallest.0,
                                    fileExtension: smallest.1,
                                    metTarget: Int64(smallest.0.count) <= targetBytes)
                if best == nil || smallest.0.count < best!.data.count {
                    best = result
                }
                if result.metTarget {
                    return result
                }
            }
        }
        guard let best else { throw PhotoError.cannotEncode }
        return best
    }

    private static func encode(_ image: UIImage, type: UTType, quality: CGFloat) -> Data? {
        guard let cgImage = image.cgImage else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else {
            return nil
        }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(destination, cgImage, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    private static func isHEIC(_ data: Data) -> Bool {
        // ftyp ボックスのブランドで簡易判定
        guard data.count > 12 else { return false }
        let brand = data.subdata(in: 8..<12)
        guard let text = String(data: brand, encoding: .ascii) else { return false }
        return ["heic", "heix", "hevc", "mif1", "msf1"].contains(text)
    }
}

extension UIImage {
    /// 方向情報をピクセルに焼き込んだ upright 画像を返す
    func normalizedUp() -> UIImage {
        if imageOrientation == .up { return self }
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { _ in
            draw(in: CGRect(origin: .zero, size: size))
        }
    }

    func scaled(by factor: CGFloat) -> UIImage {
        let newSize = CGSize(width: max(1, size.width * factor), height: max(1, size.height * factor))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: newSize, format: format)
        return renderer.image { _ in
            draw(in: CGRect(origin: .zero, size: newSize))
        }
    }
}
