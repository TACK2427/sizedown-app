import Foundation
import Photos
import UIKit

/// 圧縮結果を写真ライブラリへ自動保存する（追加専用権限）
enum PhotoSaver {

    enum SaveError: LocalizedError {
        case notAuthorized
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .notAuthorized:
                return "写真への保存が許可されていません。設定アプリで「サイズダウン」の写真アクセス（追加のみ）を許可してください。"
            case .failed(let detail):
                return "写真ライブラリへの保存に失敗しました（\(detail)）"
            }
        }
    }

    private static func requestAddAuthorization() async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw SaveError.notAuthorized
        }
    }

    static func saveVideo(at url: URL) async throws {
        try await requestAddAuthorization()
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }
        } catch {
            throw SaveError.failed(error.localizedDescription)
        }
    }

    static func savePhoto(data: Data) async throws {
        try await requestAddAuthorization()
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                options.shouldMoveFile = false
                options.uniformTypeIdentifier = PhotoSaver.uti(for: data)
                request.addResource(with: .photo, data: data, options: options)
            }
        } catch {
            throw SaveError.failed(error.localizedDescription)
        }
    }

    private static func uti(for data: Data) -> String {
        if data.count >= 3, data[0] == 0xFF, data[1] == 0xD8, data[2] == 0xFF {
            return "public.jpeg"
        }
        return "public.heic"
    }
}
