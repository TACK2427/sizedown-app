import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @StateObject private var vm = CompressorViewModel()
    @State private var pickerItem: PhotosPickerItem?
    @State private var showFileImporter = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    pickSection
                    if vm.mediaKind != nil {
                        mediaInfoSection
                        targetSection
                        modeSection
                        actionSection
                    }
                    statusSection
                }
                .padding(16)
            }
            .navigationTitle("サイズダウン")
            .navigationBarTitleDisplayMode(.inline)
        }
        .onChange(of: pickerItem) { newItem in
            guard let newItem else { return }
            Task { await vm.loadFromPhotosPicker(item: newItem) }
        }
        .fileImporter(isPresented: $showFileImporter,
                      allowedContentTypes: [.movie, .video, .image, .audiovisualContent],
                      allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first {
                Task { await vm.loadFromFile(url: url) }
            }
        }
    }

    // MARK: - 選択

    private var pickSection: some View {
        VStack(spacing: 12) {
            PhotosPicker(selection: $pickerItem,
                         matching: .any(of: [.videos, .images]),
                         photoLibrary: .shared()) {
                Label("写真・動画を選ぶ", systemImage: "photo.on.rectangle.angled")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 56)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(vm.isBusy)

            Button {
                showFileImporter = true
            } label: {
                Label("ファイルから選ぶ", systemImage: "folder")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.bordered)
            .disabled(vm.isBusy)

            if vm.phase == .empty {
                Text("動画や写真を選んで、目標サイズまで小さくします。\n圧縮が終わると自動で写真ライブラリに保存されます。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
    }

    // MARK: - メディア情報

    private var mediaInfoSection: some View {
        GroupBox {
            HStack(spacing: 14) {
                if let thumb = vm.thumbnail {
                    Image(uiImage: thumb)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 64, height: 64)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                } else {
                    Image(systemName: vm.mediaKind == .video ? "film" : "photo")
                        .font(.largeTitle)
                        .frame(width: 64, height: 64)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(vm.fileName)
                        .font(.subheadline.bold())
                        .lineLimit(2)
                    Text("元のサイズ: \(formatBytes(vm.originalBytes))")
                        .font(.subheadline)
                    if !vm.detailText.isEmpty {
                        Text(vm.detailText)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }
        } label: {
            Label(vm.mediaKind == .video ? "選択中の動画" : "選択中の写真",
                  systemImage: vm.mediaKind == .video ? "video" : "photo")
        }
    }

    // MARK: - 目標サイズ

    private var targetSection: some View {
        GroupBox {
            VStack(spacing: 12) {
                HStack(spacing: 8) {
                    ForEach(vm.presetsMB, id: \.self) { preset in
                        Button {
                            vm.targetMB = preset
                        } label: {
                            Text("\(Int(preset))MB")
                                .font(.subheadline.bold())
                                .frame(maxWidth: .infinity, minHeight: 40)
                        }
                        .buttonStyle(.bordered)
                        .tint(vm.targetMB == preset ? .accentColor : .gray)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(vm.targetMB == preset ? Color.accentColor.opacity(0.18) : Color.clear)
                        )
                    }
                }
                HStack {
                    Text("目標サイズ")
                        .font(.subheadline)
                    Spacer()
                    Text("\(Int(vm.targetMB)) MB")
                        .font(.headline.monospacedDigit())
                }
                Slider(value: $vm.targetMB, in: 1...200, step: 1)
                    .accessibilityLabel("目標サイズ")
                if vm.originalBytes > 0, vm.targetBytes >= vm.originalBytes {
                    Text("元のサイズ以下ではないため、圧縮せずそのまま保存します。")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            }
        } label: {
            Label("目標サイズ", systemImage: "arrow.down.right.and.arrow.up.left")
        }
        .disabled(vm.isBusy)
    }

    // MARK: - モード

    private var modeSection: some View {
        GroupBox {
            VStack(spacing: 10) {
                Picker("モード", selection: $vm.mode) {
                    ForEach(CompressionMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: vm.mode.icon)
                        .foregroundStyle(.tint)
                    Text(vm.mode.detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            }
        } label: {
            Label("圧縮モード", systemImage: "slider.horizontal.3")
        }
        .disabled(vm.isBusy)
    }

    // MARK: - 実行

    private var actionSection: some View {
        VStack(spacing: 12) {
            if vm.isBusy {
                ProgressView(value: vm.progress) {
                    Text("圧縮中… \(Int(vm.progress * 100))%")
                        .font(.headline)
                }
                .progressViewStyle(.linear)
                Button(role: .destructive) {
                    vm.cancelCompression()
                } label: {
                    Text("キャンセル")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
            } else {
                Button {
                    vm.startCompression()
                } label: {
                    Label("圧縮して保存", systemImage: "arrow.down.circle.fill")
                        .font(.title3.bold())
                        .frame(maxWidth: .infinity, minHeight: 60)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
        }
    }

    // MARK: - 結果・エラー

    @ViewBuilder
    private var statusSection: some View {
        if vm.phase == .done {
            GroupBox {
                VStack(spacing: 10) {
                    Label("写真ライブラリに保存しました", systemImage: "checkmark.circle.fill")
                        .font(.headline)
                        .foregroundStyle(.green)
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(formatBytes(vm.originalBytes))
                            .font(.title3)
                            .foregroundStyle(.secondary)
                        Image(systemName: "arrow.right")
                        Text(formatBytes(vm.resultBytes))
                            .font(.title2.bold())
                    }
                    Text(String(format: "%.0f%% 小さくなりました", vm.reductionPercent))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if let note = vm.noteText {
                        Text(note)
                            .font(.footnote)
                            .foregroundStyle(.orange)
                            .multilineTextAlignment(.center)
                    }
                    if let url = vm.resultURL {
                        ShareLink(item: url) {
                            Label("ファイルに保存 / 共有", systemImage: "square.and.arrow.up")
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .frame(maxWidth: .infinity)
            }
        } else if case .error(let message) = vm.phase {
            GroupBox {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.leading)
            }
        }
    }
}
