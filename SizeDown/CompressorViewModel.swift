import AVFoundation
import Foundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// ファイルピッカーで受け取る動画（テンポラリへコピー）
struct PickedMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie, exporting: { movie in
            SentTransferredFile(movie.url)
        }, importing: { received in
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("picked-\(UUID().uuidString).\(ext)")
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.copyItem(at: received.file, to: dest)
            return PickedMovie(url: dest)
        })
    }
}

@MainActor
final class CompressorViewModel: ObservableObject {
    // 選択中のメディア
    @Published var phase: AppPhase = .empty
    @Published var mediaKind: MediaKind?
    @Published var fileName: String = ""
    @Published var originalBytes: Int64 = 0
    @Published var detailText: String = ""        // 動画: 長さ / 写真: 寸法
    @Published var thumbnail: UIImage?

    // 設定
    @Published var targetMB: Double = 20
    @Published var mode: CompressionMode = .balanced
    let presetsMB: [Double] = [5, 10, 20, 50, 100]

    // 進捗・結果
    @Published var progress: Double = 0
    @Published var resultBytes: Int64 = 0
    @Published var resultURL: URL?                 // 共有用（動画 or 写真の一時ファイル）
    @Published var savedToPhotos: Bool = false
    @Published var noteText: String?               // 「元から目標以下でした」等

    private var videoURL: URL?
    private var photoData: Data?
    private var compressor: VideoCompressor?
    private var runningTask: Task<Void, Never>?

    var targetBytes: Int64 { Int64(targetMB) * 1_000_000 }

    var reductionPercent: Double {
        guard originalBytes > 0, resultBytes > 0 else { return 0 }
        return max(0, (1.0 - Double(resultBytes) / Double(originalBytes)) * 100.0)
    }

    var isBusy: Bool { phase == .compressing }

    // MARK: - 写真ライブラリからの選択

    func loadFromPhotosPicker(item: PhotosPickerItem) async {
        resetResult()
        // まず動画として読み込みを試し、ダメなら写真データとして読む
        if let movie = try? await item.loadTransferable(type: PickedMovie.self) {
            await setVideo(url: movie.url, name: "写真ライブラリの動画")
            return
        }
        if let data = try? await item.loadTransferable(type: Data.self) {
            setPhoto(data: data, name: "写真ライブラリの写真")
            return
        }
        phase = .error("選択したアイテムを読み込めませんでした。")
    }

    func loadFromFile(url: URL) async {
        resetResult()
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let type = UTType(filenameExtension: url.pathExtension) ?? .data
        if type.conforms(to: .movie) || type.conforms(to: .video) || type.conforms(to: .audiovisualContent) {
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("imported-\(UUID().uuidString).\(url.pathExtension)")
            do {
                try FileManager.default.copyItem(at: url, to: dest)
                await setVideo(url: dest, name: url.lastPathComponent)
            } catch {
                phase = .error("ファイルのコピーに失敗しました（\(error.localizedDescription)）")
            }
        } else if type.conforms(to: .image) {
            do {
                let data = try Data(contentsOf: url)
                setPhoto(data: data, name: url.lastPathComponent)
            } catch {
                phase = .error("ファイルを読み込めませんでした（\(error.localizedDescription)）")
            }
        } else {
            phase = .error("動画か写真のファイルを選んでください。")
        }
    }

    private func setVideo(url: URL, name: String) async {
        videoURL = url
        photoData = nil
        mediaKind = .video
        fileName = name
        originalBytes = VideoCompressor.fileSize(url)
        thumbnail = nil

        let asset = AVURLAsset(url: url)
        if let duration = try? await asset.load(.duration) {
            let seconds = duration.seconds
            detailText = "長さ \(formatDuration(seconds))"
            if let track = try? await asset.loadTracks(withMediaType: .video).first,
               let size = try? await track.load(.naturalSize) {
                detailText += " ・ \(Int(abs(size.width)))×\(Int(abs(size.height)))"
            }
        } else {
            detailText = ""
        }
        // サムネイル生成
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 480)
        if let image = try? await generator.image(at: CMTime(seconds: 0.1, preferredTimescale: 600)).image {
            thumbnail = UIImage(cgImage: image)
        }
        phase = .ready
    }

    private func setPhoto(data: Data, name: String) {
        photoData = data
        videoURL = nil
        mediaKind = .photo
        fileName = name
        originalBytes = Int64(data.count)
        if let image = UIImage(data: data) {
            thumbnail = image
            detailText = "\(Int(image.size.width * image.scale))×\(Int(image.size.height * image.scale)) px"
        } else {
            thumbnail = nil
            detailText = ""
        }
        phase = .ready
    }

    // MARK: - 圧縮実行

    func startCompression() {
        guard mediaKind != nil, !isBusy else { return }
        phase = .compressing
        progress = 0
        noteText = nil
        savedToPhotos = false

        runningTask = Task { [weak self] in
            guard let self else { return }
            await self.runCompression()
        }
    }

    func cancelCompression() {
        compressor?.cancel()
        runningTask?.cancel()
    }

    private func runCompression() async {
        guard let kind = mediaKind else { return }
        do {
            if originalBytes <= targetBytes {
                noteText = "元のサイズがすでに目標以下だったので、そのまま保存しました。"
            }
            switch kind {
            case .video:
                guard let input = videoURL else { throw CompressionError.exportFailed("動画が見つかりません") }
                if originalBytes <= targetBytes {
                    try await PhotoSaver.saveVideo(at: input)
                    resultBytes = originalBytes
                    resultURL = input
                } else {
                    let engine = VideoCompressor()
                    compressor = engine
                    let mode = self.mode
                    let target = self.targetBytes
                    let output = try await engine.compress(input: input, targetBytes: target, mode: mode) { [weak self] value in
                        Task { @MainActor [weak self] in
                            self?.progress = value
                        }
                    }
                    compressor = nil
                    resultBytes = VideoCompressor.fileSize(output)
                    if resultBytes > target {
                        noteText = "目標サイズに近づけましたが、完全には収まりませんでした（\(formatBytes(resultBytes))）。"
                    }
                    try await PhotoSaver.saveVideo(at: output)
                    resultURL = output
                }
            case .photo:
                guard let data = photoData else { throw PhotoCompressor.PhotoError.cannotDecode }
                let target = self.targetBytes
                let result = try await Task.detached(priority: .userInitiated) {
                    try PhotoCompressor.compress(originalData: data, targetBytes: target)
                }.value
                resultBytes = Int64(result.data.count)
                if !result.metTarget {
                    noteText = "目標サイズに近づけましたが、完全には収まりませんでした（\(formatBytes(resultBytes))）。"
                }
                try await PhotoSaver.savePhoto(data: result.data)
                // 共有用に一時ファイルへ書き出す
                let shareURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("sizedown-photo-\(UUID().uuidString).\(result.fileExtension)")
                try? result.data.write(to: shareURL)
                resultURL = shareURL
            }
            savedToPhotos = true
            progress = 1
            phase = .done
        } catch is CancellationError {
            phase = .ready
        } catch let error as CompressionError where error.isCancellation {
            phase = .ready
        } catch {
            phase = .error(error.localizedDescription)
        }
    }

    private func resetResult() {
        progress = 0
        resultBytes = 0
        resultURL = nil
        savedToPhotos = false
        noteText = nil
    }
}

extension CompressionError {
    var isCancellation: Bool {
        if case .cancelled = self { return true }
        return false
    }
}
