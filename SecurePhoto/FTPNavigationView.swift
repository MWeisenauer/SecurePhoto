//
//  FTPNavigationView.swift
//  SecurePhoto
//

import SwiftUI

struct FTPNavigationView: View {
    @Binding var config: FTPSConfig
    @Environment(\.dismiss) private var dismiss

    @State private var currentPath: String = "/"
    @State private var entries: [FTPEntry] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var showNewFolderAlert = false
    @State private var newFolderName: String = ""
    @State private var pendingDelete: FTPEntry?
    @State private var previewImage: UIImage?
    @State private var previewFilename: String = ""
    @State private var isPreviewing = false

    private let client = FTPSClient()

    private static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "gif", "heic", "heif", "webp", "bmp", "tiff", "tif"
    ]

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 8) {
                        Image(systemName: "folder.fill").foregroundStyle(.blue)
                        Text(currentPath)
                            .font(.system(.callout, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                } header: {
                    Text("Aktueller Pfad")
                }

                Section {
                    if currentPath != "/" {
                        Button {
                            Task { await navigate(to: parentPath(currentPath)) }
                        } label: {
                            Label("..", systemImage: "arrow.up.left.square")
                        }
                    }
                    ForEach(entries) { entry in
                        if entry.isDirectory {
                            Button {
                                Task { await navigate(to: join(currentPath, entry.name)) }
                            } label: {
                                Label(entry.name, systemImage: "folder")
                                    .foregroundStyle(.primary)
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    pendingDelete = entry
                                } label: {
                                    Label("Löschen", systemImage: "trash")
                                }
                            }
                        } else if Self.isImageFile(entry.name) {
                            Button {
                                Task { await preview(entry) }
                            } label: {
                                Label(entry.name, systemImage: "photo")
                                    .foregroundStyle(.primary)
                            }
                        } else {
                            Label(entry.name, systemImage: "doc")
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("Inhalt")
                } footer: {
                    if entries.isEmpty && !isLoading {
                        Text("Leeres Verzeichnis").font(.caption)
                    }
                }
            }
            .navigationTitle("FTP-Navigation")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Abbrechen") { close() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            newFolderName = ""
                            showNewFolderAlert = true
                        } label: {
                            Label("Neuer Ordner", systemImage: "folder.badge.plus")
                        }
                        Button {
                            useCurrent()
                        } label: {
                            Label("Diesen Pfad verwenden", systemImage: "checkmark.circle.fill")
                        }
                        Button {
                            Task { await reload() }
                        } label: {
                            Label("Aktualisieren", systemImage: "arrow.clockwise")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
            .overlay {
                if isLoading {
                    ProgressView().controlSize(.large)
                }
            }
            .alert("Neuer Ordner", isPresented: $showNewFolderAlert) {
                TextField("Name", text: $newFolderName)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                Button("Anlegen") {
                    Task { await createFolder() }
                }
                Button("Abbrechen", role: .cancel) {}
            }
            .alert("Ordner löschen?",
                   isPresented: Binding(
                    get: { pendingDelete != nil },
                    set: { if !$0 { pendingDelete = nil } }
                   )) {
                Button("Löschen", role: .destructive) {
                    if let entry = pendingDelete { Task { await delete(entry) } }
                    pendingDelete = nil
                }
                Button("Abbrechen", role: .cancel) { pendingDelete = nil }
            } message: {
                if let entry = pendingDelete {
                    Text("\(entry.name)\n\nDer Server löscht nur leere Verzeichnisse.")
                }
            }
            .alert("Fehler", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK") { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
            .sheet(isPresented: $isPreviewing) {
                if let img = previewImage {
                    ImagePreviewView(image: img, filename: previewFilename)
                }
            }
            .task {
                await openSession()
            }
        }
    }

    private static func isImageFile(_ name: String) -> Bool {
        imageExtensions.contains((name as NSString).pathExtension.lowercased())
    }

    // MARK: - Session

    private func openSession() async {
        guard !config.host.isEmpty else {
            errorMessage = "FTP-Server nicht konfiguriert. Bitte erst Einstellungen ausfüllen."
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            try await client.connect(config: config)
            currentPath = config.remotePath.isEmpty ? "/" : config.remotePath
            await reload()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func close() {
        Task {
            await client.disconnect()
            dismiss()
        }
    }

    private func useCurrent() {
        config.remotePath = currentPath
        config.save()
        close()
    }

    // MARK: - Operations

    private func reload() async {
        isLoading = true
        defer { isLoading = false }
        do {
            let list = try await client.listEntries(at: currentPath)
            entries = list.sorted { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
        } catch {
            errorMessage = error.localizedDescription
            entries = []
        }
    }

    private func navigate(to path: String) async {
        currentPath = path
        await reload()
    }

    private func createFolder() async {
        let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        guard !name.contains("/") else {
            errorMessage = "Ordnername darf keinen Slash enthalten."
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            try await client.makeDirectory(join(currentPath, name))
            await reload()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func delete(_ entry: FTPEntry) async {
        guard entry.isDirectory else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            try await client.removeDirectory(join(currentPath, entry.name))
            await reload()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func preview(_ entry: FTPEntry) async {
        isLoading = true
        defer { isLoading = false }
        do {
            let data = try await client.downloadFile(at: join(currentPath, entry.name))
            if let img = UIImage(data: data) {
                previewImage = img
                previewFilename = entry.name
                isPreviewing = true
            } else {
                errorMessage = "Bild konnte nicht dekodiert werden."
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Path helpers

    private func parentPath(_ path: String) -> String {
        if path == "/" { return "/" }
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        guard let lastSlash = trimmed.lastIndex(of: "/") else { return "/" }
        let parent = String(trimmed[..<lastSlash])
        return parent.isEmpty ? "/" : parent
    }

    private func join(_ base: String, _ name: String) -> String {
        let b = base.hasSuffix("/") ? String(base.dropLast()) : base
        return b + "/" + name
    }
}

private struct ImagePreviewView: View {
    let image: UIImage
    let filename: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZoomableImageView(image: image)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle(filename)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Fertig") { dismiss() }
                    }
                }
        }
    }
}

private struct ZoomableImageView: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> ZoomableScrollView {
        let sv = ZoomableScrollView()
        sv.imageView.image = image
        sv.backgroundColor = .black
        return sv
    }

    func updateUIView(_ uiView: ZoomableScrollView, context: Context) {}
}

private final class ZoomableScrollView: UIScrollView, UIScrollViewDelegate {
    let imageView = UIImageView()
    private var hasLaidOut = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        maximumZoomScale = 5
        minimumZoomScale = 1
        bouncesZoom = true
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        addSubview(imageView)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let img = imageView.image, bounds.width > 0, bounds.height > 0 else { return }
        if !hasLaidOut {
            let size = img.size
            imageView.frame = CGRect(origin: .zero, size: size)
            contentSize = size

            let widthScale = bounds.width / size.width
            let heightScale = bounds.height / size.height
            let fitScale = min(widthScale, heightScale)

            minimumZoomScale = fitScale
            maximumZoomScale = max(fitScale * 6, 4)
            zoomScale = fitScale
            hasLaidOut = true
        }
        centerImage()
    }

    private func centerImage() {
        let frameSize = imageView.frame.size
        let h = max(0, (bounds.width - frameSize.width) / 2)
        let v = max(0, (bounds.height - frameSize.height) / 2)
        contentInset = UIEdgeInsets(top: v, left: h, bottom: v, right: h)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) { centerImage() }
}
