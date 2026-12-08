import AVFoundation
import Foundation
import VideoToolbox

enum CompressionError: LocalizedError {
    case noVideoTrack
    case targetTooSmall
    case cannotCreateWriter(String)
    case writerFailed(String)
    case readerFailed(String)
    case cancelled
    case exportFailed(String)

    var errorDescription: String? {
        switch self {
        case .noVideoTrack:
            return "動画トラックが見つかりませんでした。"
        case .targetTooSmall:
            return "目標サイズが小さすぎて、この長さの動画は収まりません。目標サイズを大きくしてください。"
        case .cannotCreateWriter(let detail):
            return "出力ファイルを作れませんでした（\(detail)）"
        case .writerFailed(let detail):
            return "書き込みに失敗しました（\(detail)）"
        case .readerFailed(let detail):
            return "読み込みに失敗しました（\(detail)）"
        case .cancelled:
            return "キャンセルしました。"
        case .exportFailed(let detail):
            return "圧縮に失敗しました（\(detail)）"
        }
    }
}

/// モードごとのエンコード設定
private struct ModeConfig {
    /// 出力の高さ上限（nil = 元のまま、ただし4K上限）
    var maxHeight: CGFloat?
    var preferHEVC: Bool
    var audioBitrate: Int
    var maxAttempts: Int
    /// 収まらなかった時にビットレートを下げる係数
    var bitrateScale: Double

    static func config(for mode: CompressionMode) -> ModeConfig {
        switch mode {
        case .quality:
            return ModeConfig(maxHeight: 2160, preferHEVC: true, audioBitrate: 128_000, maxAttempts: 5, bitrateScale: 0.92)
        case .balanced:
            return ModeConfig(maxHeight: 1080, preferHEVC: true, audioBitrate: 96_000, maxAttempts: 3, bitrateScale: 0.92)
        case .speed:
            return ModeConfig(maxHeight: 720, preferHEVC: false, audioBitrate: 64_000, maxAttempts: 2, bitrateScale: 0.90)
        }
    }
}

/// AVAssetReader / AVAssetWriter でビットレートを明示して再エンコードする動画圧縮エンジン
final class VideoCompressor: @unchecked Sendable {
    private let lock = NSLock()
    private var _cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _cancelled
    }

    func cancel() {
        lock.lock()
        _cancelled = true
        lock.unlock()
    }

    /// 動画を指定モードで目標サイズ以下に圧縮し、出力ファイルURLを返す
    func compress(input: URL,
                  targetBytes: Int64,
                  mode: CompressionMode,
                  progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let asset = AVURLAsset(url: input)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else {
            throw CompressionError.exportFailed("動画の長さを取得できませんでした")
        }
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard let videoTrack = tracks.first else {
            throw CompressionError.noVideoTrack
        }
        let naturalSize = try await videoTrack.load(.naturalSize)
        let transform = try await videoTrack.load(.preferredTransform)
        let hasAudio = !(try await asset.loadTracks(withMediaType: .audio)).isEmpty

        let config = ModeConfig.config(for: mode)
        let outputSize = Self.outputSize(naturalSize: naturalSize, maxHeight: config.maxHeight)

        // 目標サイズ → 合計ビットレート（コンテナマージン約3%を引く）
        let audioBitrate = hasAudio ? config.audioBitrate : 0
        let totalBitrate = Double(targetBytes) * 8.0 * 0.97 / duration
        var videoBitrate = totalBitrate - Double(audioBitrate)
        guard videoBitrate >= 80_000 else {
            throw CompressionError.targetTooSmall
        }

        var useHEVC = config.preferHEVC
        var lastOutput: URL?

        for attempt in 0..<config.maxAttempts {
            if isCancelled { throw CompressionError.cancelled }
            progress(0)

            let output = FileManager.default.temporaryDirectory
                .appendingPathComponent("sizedown-\(UUID().uuidString).mp4")
            do {
                try await encodeOnce(asset: asset,
                                     videoTrack: videoTrack,
                                     output: output,
                                     outputSize: outputSize,
                                     transform: transform,
                                     videoBitrate: Int(videoBitrate.rounded()),
                                     audioBitrate: audioBitrate,
                                     useHEVC: useHEVC,
                                     hasAudio: hasAudio,
                                     duration: duration,
                                     progress: progress)
            } catch let error as CompressionError {
                // HEVCで作れなかったらH.264にフォールバックして同じ試行をやり直す
                if useHEVC, case .cannotCreateWriter = error {
                    useHEVC = false
                    continue
                }
                throw error
            }

            let size = Self.fileSize(output)
            lastOutput = output
            if size <= targetBytes {
                return output
            }
            // 収まらなかった → ビットレートを下げて再試行
            if attempt == config.maxAttempts - 1 {
                // 最後の試行でも収まらなかった場合は、最も小さい結果を返す
                return output
            }
            try? FileManager.default.removeItem(at: output)
            lastOutput = nil
            videoBitrate *= config.bitrateScale
        }
        if let lastOutput { return lastOutput }
        throw CompressionError.exportFailed("圧縮結果を作れませんでした")
    }

    // MARK: - 1回のエンコード

    private func encodeOnce(asset: AVAsset,
                            videoTrack: AVAssetTrack,
                            output: URL,
                            outputSize: CGSize,
                            transform: CGAffineTransform,
                            videoBitrate: Int,
                            audioBitrate: Int,
                            useHEVC: Bool,
                            hasAudio: Bool,
                            duration: Double,
                            progress: @escaping @Sendable (Double) -> Void) async throws {
        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw CompressionError.readerFailed(error.localizedDescription)
        }

        let videoOutput = AVAssetReaderTrackOutput(
            track: videoTrack,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        )
        videoOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOutput) else {
            throw CompressionError.readerFailed("映像の読み取りを準備できませんでした")
        }
        reader.add(videoOutput)

        var audioOutput: AVAssetReaderTrackOutput?
        if hasAudio, let audioTrack = asset.tracks(withMediaType: .audio).first {
            let out = AVAssetReaderTrackOutput(
                track: audioTrack,
                outputSettings: [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsNonInterleaved: false
                ]
            )
            out.alwaysCopiesSampleData = false
            if reader.canAdd(out) {
                reader.add(out)
                audioOutput = out
            }
        }

        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        } catch {
            throw CompressionError.cannotCreateWriter(error.localizedDescription)
        }

        let codec: AVVideoCodecType = useHEVC ? .hevc : .h264
        var compressionProps: [String: Any] = [
            AVVideoAverageBitRateKey: videoBitrate,
            AVVideoMaxKeyFrameIntervalKey: 60,
            AVVideoMaxKeyFrameIntervalDurationKey: 2.0
        ]
        if useHEVC {
            compressionProps[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main_AutoLevel as String
        } else {
            compressionProps[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        }
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: Int(outputSize.width),
            AVVideoHeightKey: Int(outputSize.height),
            AVVideoCompressionPropertiesKey: compressionProps
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false
        videoInput.transform = transform
        guard writer.canAdd(videoInput) else {
            throw CompressionError.cannotCreateWriter("映像の書き込みを準備できませんでした（コーデック: \(codec.rawValue)）")
        }
        writer.add(videoInput)

        var audioInput: AVAssetWriterInput?
        if audioOutput != nil {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: audioBitrate
            ]
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            input.expectsMediaDataInRealTime = false
            if writer.canAdd(input) {
                writer.add(input)
                audioInput = input
            }
        }

        guard reader.startReading() else {
            throw CompressionError.readerFailed(reader.error?.localizedDescription ?? "不明なエラー")
        }
        guard writer.startWriting() else {
            throw CompressionError.cannotCreateWriter(writer.error?.localizedDescription ?? "不明なエラー")
        }
        writer.startSession(atSourceTime: .zero)

        // 映像・音声を並行してコピーする
        await withTaskGroup(of: Void.self) { group in
            group.addTask { [weak self] in
                await Self.pump(output: videoOutput, input: videoInput, reader: reader, writer: writer) {
                    if self?.isCancelled == true {
                        reader.cancelReading()
                        writer.cancelWriting()
                        return true
                    }
                    return false
                } onSample: { sample in
                    let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                    if duration > 0, pts.isFinite {
                        progress(min(max(pts / duration, 0), 1))
                    }
                }
            }
            if let audioOutput, let audioInput {
                group.addTask {
                    await Self.pump(output: audioOutput, input: audioInput, reader: reader, writer: writer) { false } onSample: { _ in }
                }
            }
        }

        if isCancelled {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: output)
            throw CompressionError.cancelled
        }
        await writer.finishWriting()
        if reader.status == .failed {
            try? FileManager.default.removeItem(at: output)
            throw CompressionError.readerFailed(reader.error?.localizedDescription ?? "不明なエラー")
        }
        if writer.status == .failed {
            try? FileManager.default.removeItem(at: output)
            throw CompressionError.writerFailed(writer.error?.localizedDescription ?? "不明なエラー")
        }
        progress(1)
    }

    /// reader → writer へサンプルを流し込む（requestMediaDataWhenReady方式）
    private static func pump(output: AVAssetReaderTrackOutput,
                             input: AVAssetWriterInput,
                             reader: AVAssetReader,
                             writer: AVAssetWriter,
                             isCancelled: @escaping @Sendable () -> Bool,
                             onSample: @escaping @Sendable (CMSampleBuffer) -> Void) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let queue = DispatchQueue(label: "jp.tack2427.sizedown.pump")
            input.requestMediaDataWhenReady(on: queue) {
                while input.isReadyForMoreMediaData {
                    if isCancelled() {
                        input.markAsFinished()
                        continuation.resume()
                        return
                    }
                    if let sample = output.copyNextSampleBuffer() {
                        onSample(sample)
                        if !input.append(sample) {
                            input.markAsFinished()
                            continuation.resume()
                            return
                        }
                    } else {
                        input.markAsFinished()
                        continuation.resume()
                        return
                    }
                }
            }
        }
        // 片方が終わっても、もう片方の完了を待ってから finishWriting する責務は呼び出し側ではなくここで担保:
        // withTaskGroup で両 pump が終わった後に finish する
        _ = reader
        _ = writer
    }

    // MARK: - ユーティリティ

    /// アスペクト比を保って上限に収まる偶数ピクセル寸法を返す
    static func outputSize(naturalSize: CGSize, maxHeight: CGFloat?) -> CGSize {
        var width = abs(naturalSize.width)
        var height = abs(naturalSize.height)
        if width == 0 || height == 0 {
            return CGSize(width: 1280, height: 720)
        }
        if let maxHeight, height > maxHeight {
            let scale = maxHeight / height
            width *= scale
            height = maxHeight
        }
        // 幅が極端に大きいパノラマ等でも 3840 を上限にする
        if width > 3840 {
            let scale = 3840 / width
            width = 3840
            height *= scale
        }
        let evenW = max(2, (Int(width) / 2) * 2)
        let evenH = max(2, (Int(height) / 2) * 2)
        return CGSize(width: evenW, height: evenH)
    }

    static func fileSize(_ url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        if let size = values?.fileSize { return Int64(size) }
        return 0
    }
}
