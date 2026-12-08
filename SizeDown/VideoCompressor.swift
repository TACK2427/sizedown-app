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

/// モードごとの調整方針（v1.1: 固定値ではなく入力ごとに計算する変動式）
private struct ModeTuning {
    var preferHEVC: Bool
    var maxAttempts: Int
    /// 収まらなかった時に映像ビットレートを下げる係数
    var bitrateScale: Double
    /// バランス／速度で解像度を選ぶときの「1画素・1フレームあたりビット数」の下限。
    /// これを満たす一番高い解像度を選ぶ（画質優先では解像度維持が原則なので未使用）
    var bppThreshold: Double
    /// 速度優先で1回に収めるための安全マージン（映像ビットレートへの係数）
    var videoSafetyFactor: Double

    static func tuning(for mode: CompressionMode) -> ModeTuning {
        switch mode {
        case .quality:
            return ModeTuning(preferHEVC: true, maxAttempts: 6, bitrateScale: 0.94,
                              bppThreshold: 0, videoSafetyFactor: 1.0)
        case .balanced:
            return ModeTuning(preferHEVC: true, maxAttempts: 4, bitrateScale: 0.92,
                              bppThreshold: 0.045, videoSafetyFactor: 1.0)
        case .speed:
            return ModeTuning(preferHEVC: false, maxAttempts: 2, bitrateScale: 0.90,
                              bppThreshold: 0.10, videoSafetyFactor: 0.92)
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

        // --- 入力の実測値（v1.1: ここからモードごとに変動式で決める） ---
        let originalVideoBitrate = Double(try await videoTrack.load(.estimatedDataRate))
        let nominalFPS = Double(try await videoTrack.load(.nominalFrameRate))
        let fps = nominalFPS > 0 ? nominalFPS : 30.0

        var hasAudio = false
        var originalAudioBitrate: Double = 0
        var originalSampleRate: Double = 44_100
        var originalChannels: Int = 2
        if let audioTrack = try await asset.loadTracks(withMediaType: .audio).first {
            hasAudio = true
            originalAudioBitrate = Double(try await audioTrack.load(.estimatedDataRate))
            if let desc = try await audioTrack.load(.formatDescriptions).first,
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc) {
                if asbd.pointee.mSampleRate > 0 { originalSampleRate = asbd.pointee.mSampleRate }
                if asbd.pointee.mChannelsPerFrame > 0 { originalChannels = Int(asbd.pointee.mChannelsPerFrame) }
            }
        }
        let fileBytes = Self.fileSize(input)
        let targetRatio = fileBytes > 0 ? Double(targetBytes) / Double(fileBytes) : 1.0

        let tuning = ModeTuning.tuning(for: mode)

        // 目標サイズ → 合計ビットレート予算（コンテナマージン約3%を引く）
        let totalBitrate = Double(targetBytes) * 8.0 * 0.97 / duration

        // 音声ビットレート: モードの方針で元の音声から決める
        let audioBitrate: Int
        let audioSampleRate: Int
        let audioChannels: Int
        if hasAudio {
            let base = originalAudioBitrate > 0 ? originalAudioBitrate : 128_000
            switch mode {
            case .quality:
                // 元の音質をできるだけ維持（96k〜192kに収める）。サンプリングレートとch数も元のまま
                audioBitrate = Int(min(max(base, 96_000), 192_000))
                audioSampleRate = Int(min(max(originalSampleRate, 8_000), 48_000))
                audioChannels = max(1, min(originalChannels, 2))
            case .balanced:
                // 元の85%目安、下限96kbpsで音質をある程度守る
                audioBitrate = Int(min(max(base * 0.85, 96_000), 160_000))
                audioSampleRate = 44_100
                audioChannels = 2
            case .speed:
                // 音声は64kbpsまで一気に落とす（元がそれ以下なら元のまま）
                audioBitrate = Int(min(max(base, 32_000), 64_000))
                audioSampleRate = 44_100
                audioChannels = 2
            }
        } else {
            audioBitrate = 0
            audioSampleRate = 44_100
            audioChannels = 2
        }
        // 音声が予算を食い潰さないよう上限をかける
        let cappedAudio = hasAudio ? min(audioBitrate, Int(totalBitrate * 0.35)) : 0

        var videoBitrate = (totalBitrate - Double(cappedAudio)) * tuning.videoSafetyFactor
        // 元の映像ビットレートを超える設定は無駄なので上限にする
        if originalVideoBitrate > 0 {
            videoBitrate = min(videoBitrate, originalVideoBitrate)
        }
        guard videoBitrate >= 80_000 else {
            throw CompressionError.targetTooSmall
        }

        // 解像度候補（元の高さ→段階的に下げる）
        let candidates = Self.candidateSizes(naturalSize: naturalSize)
        var outputSize: CGSize
        switch mode {
        case .quality:
            // 解像度は元のまま（上限2160p）。下げるのは最後の手段として再試行時に段階的に
            outputSize = candidates[0]
        case .balanced, .speed:
            // 映像ビットレートで無理なく出せる一番高い解像度を bpp から選ぶ
            outputSize = Self.pickSize(candidates: candidates, videoBitrate: videoBitrate,
                                       fps: fps, bppThreshold: tuning.bppThreshold)
        }

        var useHEVC = tuning.preferHEVC
        var lastOutput: URL?
        var smallestOutput: URL?
        var smallestSize: Int64 = .max

        for attempt in 0..<tuning.maxAttempts {
            if isCancelled { throw CompressionError.cancelled }
            progress(0)

            // 画質優先: 終盤は最後の手段として解像度を1段ずつ下げる
            // （目標が極端に小さい場合は少し早めに解像度を下げ始める）
            let stepDownStart = targetRatio < 0.15 ? 3 : 4
            if mode == .quality, attempt >= stepDownStart {
                let idx = min(attempt - stepDownStart + 1, candidates.count - 1)
                outputSize = candidates[idx]
            }

            let output = FileManager.default.temporaryDirectory
                .appendingPathComponent("sizedown-\(UUID().uuidString).mp4")
            do {
                try await encodeOnce(asset: asset,
                                     videoTrack: videoTrack,
                                     output: output,
                                     outputSize: outputSize,
                                     transform: transform,
                                     videoBitrate: Int(videoBitrate.rounded()),
                                     audioBitrate: cappedAudio,
                                     audioSampleRate: audioSampleRate,
                                     audioChannels: audioChannels,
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
            if size <= targetBytes {
                if let smallestOutput, smallestOutput != output {
                    try? FileManager.default.removeItem(at: smallestOutput)
                }
                return output
            }
            // 収まらなかった場合は一番小さい結果を覚えておき、次を試す
            if size < smallestSize {
                if let smallestOutput { try? FileManager.default.removeItem(at: smallestOutput) }
                smallestSize = size
                smallestOutput = output
            } else {
                try? FileManager.default.removeItem(at: output)
            }
            lastOutput = smallestOutput
            if attempt == tuning.maxAttempts - 1 {
                // 最後の試行でも収まらなかった場合は、最も小さい結果を返す
                if let smallestOutput { return smallestOutput }
                return output
            }
            videoBitrate *= tuning.bitrateScale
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
                            audioSampleRate: Int,
                            audioChannels: Int,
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
                AVSampleRateKey: audioSampleRate,
                AVNumberOfChannelsKey: audioChannels,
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

    /// 解像度候補: 元の高さ（上限2160p）から段階的に下げたリスト
    static func candidateSizes(naturalSize: CGSize) -> [CGSize] {
        let originalHeight = abs(naturalSize.height)
        guard originalHeight > 0 else { return [CGSize(width: 1280, height: 720)] }
        var heights: [CGFloat] = [min(originalHeight, 2160)]
        for h in [1440, 1080, 720, 540, 480, 360] as [CGFloat] where h < heights[0] {
            heights.append(h)
        }
        return heights.map { outputSize(naturalSize: naturalSize, maxHeight: $0) }
    }

    /// 映像ビットレートで bpp（1画素・1フレームあたりのビット数）の下限を満たす一番高い解像度を選ぶ
    static func pickSize(candidates: [CGSize], videoBitrate: Double, fps: Double, bppThreshold: Double) -> CGSize {
        guard let first = candidates.first else { return CGSize(width: 1280, height: 720) }
        for size in candidates {
            let pixels = Double(size.width) * Double(size.height)
            guard pixels > 0 else { continue }
            let bpp = videoBitrate / (pixels * max(fps, 1))
            if bpp >= bppThreshold { return size }
        }
        return candidates.last ?? first
    }

    static func fileSize(_ url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        if let size = values?.fileSize { return Int64(size) }
        return 0
    }
}
