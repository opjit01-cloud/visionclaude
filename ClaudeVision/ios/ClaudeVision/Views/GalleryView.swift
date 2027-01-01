import SwiftUI
import AVKit
import PhotosUI
import UniformTypeIdentifiers

struct GalleryView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var items: [MediaItem] = []
    @State private var selectedItem: MediaItem?
    @State private var thumbnails: [String: UIImage] = [:]
    @State private var pickedItem: PhotosPickerItem?
    @State private var isImporting = false
    @State private var importError: String?

    private let columns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10)
    ]

    var body: some View {
        NavigationStack {
            Group {
                if items.isEmpty {
                    VStack(spacing: 16) {
                        Image(systemName: "photo.on.rectangle.angled")
                            .font(.system(size: 48, weight: .thin))
                            .foregroundStyle(Color.anthropicOrange)
                        Text("No Glasses Media Yet")
                            .font(.headline)
                        Text("Use Photo or Rec on the main screen, or tap Import to bring your native Ray-Ban Meta videos/photos from iPhone Photos for 4K Night De-Grain editing.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        if let importError {
                            Text(importError)
                                .font(.caption)
                                .foregroundStyle(.red)
                                .padding(.horizontal)
                        }
                        LazyVGrid(columns: columns, spacing: 10) {
                            ForEach(items) { item in
                                Button {
                                    selectedItem = item
                                } label: {
                                    ZStack(alignment: .bottomTrailing) {
                                        if let thumb = thumbnails[item.id] {
                                            Image(uiImage: thumb)
                                                .resizable()
                                                .scaledToFill()
                                                .frame(height: 120)
                                                .clipped()
                                        } else {
                                            Rectangle()
                                                .fill(Color.white.opacity(0.08))
                                                .frame(height: 120)
                                                .overlay {
                                                    ProgressView()
                                                }
                                        }

                                        HStack(spacing: 4) {
                                            Image(systemName: item.kind == .video ? "video.fill" : "camera.fill")
                                                .font(.system(size: 10, weight: .semibold))
                                            Text(item.kind == .video ? "VIDEO" : "PHOTO")
                                                .font(.system(size: 9, weight: .bold))
                                        }
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 3)
                                        .background(.black.opacity(0.65), in: Capsule())
                                        .padding(6)
                                    }
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                }
                                .contextMenu {
                                    Button(role: .destructive) {
                                        MediaStorageManager.shared.deleteItem(item)
                                        reload()
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                            }
                        }
                        .padding(12)
                    }
                }
            }
            .navigationTitle("Glasses Gallery")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if isImporting {
                        ProgressView()
                    } else {
                        PhotosPicker(selection: $pickedItem, matching: .any(of: [.videos, .images])) {
                            Label("Import", systemImage: "square.and.arrow.down")
                        }
                    }
                }
            }
            .onAppear { reload() }
            .onChange(of: pickedItem) { _, newItem in
                guard let newItem else { return }
                importFromPhotos(newItem)
            }
            .sheet(item: $selectedItem, onDismiss: { reload() }) { item in
                MediaEditorView(item: item)
            }
        }
    }

    private func importFromPhotos(_ item: PhotosPickerItem) {
        isImporting = true
        importError = nil
        Task {
            defer {
                DispatchQueue.main.async {
                    isImporting = false
                    pickedItem = nil
                }
            }
            do {
                if let data = try await item.loadTransferable(type: Data.self) {
                    let isVideo = item.supportedContentTypes.contains { $0.conforms(to: .movie) || $0.conforms(to: .video) }
                    let ext = isVideo ? "mp4" : "jpg"
                    _ = try MediaStorageManager.shared.importMedia(data: data, fileExtension: ext)
                    DispatchQueue.main.async { reload() }
                }
            } catch {
                DispatchQueue.main.async {
                    importError = "Import failed: \(error.localizedDescription)"
                }
            }
        }
    }

    private func reload() {
        let loaded = MediaStorageManager.shared.listItems()
        items = loaded
        for item in loaded where thumbnails[item.id] == nil {
            DispatchQueue.global(qos: .userInitiated).async {
                let img: UIImage?
                if item.kind == .photo {
                    img = UIImage(contentsOfFile: item.url.path)
                } else {
                    img = MediaStorageManager.shared.generateVideoThumbnail(url: item.url)
                }
                if let img {
                    DispatchQueue.main.async {
                        thumbnails[item.id] = img
                    }
                }
            }
        }
    }
}

struct MediaEditorView: View {
    let item: MediaItem
    @Environment(\.dismiss) private var dismiss

    @State private var edits = MediaEditSettings()
    @State private var sourceImage: UIImage?
    @State private var previewImage: UIImage?
    @State private var player: AVPlayer?
    @State private var showEditedFramePreview = false
    @State private var isExporting = false
    @State private var statusMessage: String?

    private let enhancer = VideoEnhancer()

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Preview / Video Player
                ZStack {
                    Color.black
                    if item.kind == .video && !showEditedFramePreview {
                        if let player {
                            VideoPlayer(player: player)
                        } else {
                            ProgressView()
                        }
                    } else if let img = previewImage ?? sourceImage {
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFit()
                    } else {
                        ProgressView()
                    }

                    if item.kind == .video {
                        VStack {
                            HStack {
                                Spacer()
                                Button {
                                    showEditedFramePreview.toggle()
                                    if showEditedFramePreview {
                                        player?.pause()
                                        updatePreview()
                                    }
                                } label: {
                                    Text(showEditedFramePreview ? "Play Video" : "Preview Edits")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(.black.opacity(0.75), in: Capsule())
                                }
                                .padding(8)
                            }
                            Spacer()
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 280)

                if let statusMessage {
                    Text(statusMessage)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(statusMessage.hasPrefix("Error") ? .red : .green)
                        .padding(.vertical, 6)
                }

                // Edit Controls
                Form {
                    Section("Framing, 4K Export & De-Grain") {
                        Picker("Orientation", selection: $edits.orientation) {
                            ForEach(ShootOrientation.allCases) { o in
                                Text(o.displayName).tag(o)
                            }
                        }

                        if item.kind == .video {
                            Picker("Export Quality", selection: $edits.resolution) {
                                ForEach(VideoResolutionPreset.allCases) { res in
                                    Text(res.displayName).tag(res)
                                }
                            }
                        }

                        sliderRow(title: "De-Grain", value: $edits.deGrainStrength, range: 0...1)
                        sliderRow(title: "Sharpness", value: $edits.sharpness, range: 0...1)
                    }

                    Section("Tone & Color") {
                        sliderRow(title: "Low-Light / Exposure", value: $edits.exposure, range: -1.0...1.5)
                        sliderRow(title: "Contrast", value: $edits.contrast, range: 0.7...1.5)
                        sliderRow(title: "Saturation", value: $edits.saturation, range: 0.5...1.6)
                    }
                }
            }
            .navigationTitle(item.kind == .video ? "Edit Video (4K)" : "Edit Photo")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        saveEdits()
                    } label: {
                        if isExporting {
                            ProgressView()
                        } else {
                            Text("Save Copy")
                                .fontWeight(.semibold)
                        }
                    }
                    .disabled(isExporting)
                }
            }
            .onAppear { loadSource() }
            .onDisappear { player?.pause() }
            .onChange(of: edits.orientation) { _, _ in onEditChanged() }
            .onChange(of: edits.deGrainStrength) { _, _ in onEditChanged() }
            .onChange(of: edits.sharpness) { _, _ in onEditChanged() }
            .onChange(of: edits.exposure) { _, _ in onEditChanged() }
            .onChange(of: edits.contrast) { _, _ in onEditChanged() }
            .onChange(of: edits.saturation) { _, _ in onEditChanged() }
        }
    }

    private func onEditChanged() {
        if item.kind == .video {
            showEditedFramePreview = true
            player?.pause()
        }
        updatePreview()
    }

    private func sliderRow(title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                Spacer()
                Text(String(format: "%.2f", value.wrappedValue))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range, step: 0.05)
        }
    }

    private func loadSource() {
        if item.kind == .photo {
            sourceImage = UIImage(contentsOfFile: item.url.path)
            updatePreview()
        } else {
            player = AVPlayer(url: item.url)
            DispatchQueue.global(qos: .userInitiated).async {
                let thumb = MediaStorageManager.shared.generateVideoThumbnail(url: item.url)
                DispatchQueue.main.async {
                    sourceImage = thumb
                    updatePreview()
                }
            }
        }
    }

    private func updatePreview() {
        guard let src = sourceImage else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let rendered = enhancer.renderEditedPhoto(src, edits: edits)
            DispatchQueue.main.async {
                if let rendered {
                    previewImage = rendered
                }
            }
        }
    }

    private func saveEdits() {
        isExporting = true
        statusMessage = nil
        if item.kind == .photo {
            guard let src = sourceImage,
                  let rendered = enhancer.renderEditedPhoto(src, edits: edits) else {
                isExporting = false
                return
            }
            MediaStorageManager.shared.savePhoto(rendered) { result in
                isExporting = false
                switch result {
                case .success:
                    statusMessage = "Saved edited photo to Gallery & Photos!"
                case .failure(let err):
                    statusMessage = "Error: \(err.localizedDescription)"
                }
            }
        } else {
            enhancer.exportEditedVideo(sourceURL: item.url, edits: edits) { result in
                isExporting = false
                switch result {
                case .success:
                    statusMessage = "Exported \(edits.resolution.displayName) video to Gallery & Photos!"
                case .failure(let err):
                    statusMessage = "Error: \(err.localizedDescription)"
                }
            }
        }
    }
}
