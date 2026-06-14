//
//  ContentView.swift
//  SecurePhoto
//

import SwiftUI

struct ContentView: View {
    @StateObject private var uploadManager = UploadManager()
    @State private var config = FTPSConfig.load()
    @State private var showCamera = false
    @State private var showSettings = false
    @State private var showFTPNav = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ftpLocationRow

                if uploadManager.uploads.isEmpty {
                    ContentUnavailableView(
                        "Noch keine Uploads",
                        systemImage: "photo.badge.arrow.up",
                        description: Text("Tippe auf das Kamera-Symbol, um ein Foto aufzunehmen und direkt auf den FTPS-Server hochzuladen.")
                    )
                    .frame(maxHeight: .infinity)
                } else {
                    List(uploadManager.uploads) { record in
                        HStack(spacing: 12) {
                            Image(systemName: record.statusIcon)
                                .foregroundStyle(record.statusColor)
                                .font(.title2)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(record.filename)
                                    .font(.caption)
                                    .lineLimit(1)
                                Text("\(record.date, style: .relative)")
                                    .foregroundStyle(.secondary)
                                    .font(.caption2)
                                if case .failure(let msg) = record.status {
                                    Text(msg)
                                        .font(.caption2)
                                        .foregroundStyle(.red)
                                        .lineLimit(2)
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("SecurePhoto")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button {
                    showCamera = true
                } label: {
                    Label("Foto aufnehmen", systemImage: "camera.fill")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .padding()
                .disabled(uploadManager.isUploading)
            }
            .overlay {
                if uploadManager.isUploading {
                    ZStack {
                        Color.black.opacity(0.35).ignoresSafeArea()
                        VStack(spacing: 12) {
                            Text("Wird hochgeladen…")
                                .foregroundStyle(.white)
                                .font(.subheadline.weight(.medium))
                            ProgressView(value: uploadManager.uploadProgress)
                                .progressViewStyle(.linear)
                                .tint(.white)
                                .frame(width: 220)
                                .animation(.easeInOut(duration: 0.2), value: uploadManager.uploadProgress)
                            Text("\(Int(uploadManager.uploadProgress * 100)) %")
                                .foregroundStyle(.white.opacity(0.85))
                                .font(.caption.monospacedDigit())
                                .contentTransition(.numericText())
                        }
                        .padding(.horizontal, 32)
                        .padding(.vertical, 24)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
                    }
                }
            }
            .alert("Fehler", isPresented: Binding(
                get: { uploadManager.errorMessage != nil },
                set: { if !$0 { uploadManager.errorMessage = nil } }
            )) {
                Button("OK") { uploadManager.errorMessage = nil }
            } message: {
                Text(uploadManager.errorMessage ?? "")
            }
        }
        .fullScreenCover(isPresented: $showCamera) {
            CameraView { image in
                Task {
                    await uploadManager.uploadPhoto(image, config: config)
                }
            }
        }
        .sheet(isPresented: $showSettings, onDismiss: {
            config = FTPSConfig.load()
        }) {
            FTPSSettingsView(config: $config)
        }
        .sheet(isPresented: $showFTPNav, onDismiss: {
            config = FTPSConfig.load()
        }) {
            FTPNavigationView(config: $config)
        }
    }

    private var ftpLocationRow: some View {
        Button {
            showFTPNav = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "folder.fill")
                    .foregroundStyle(.blue)
                    .font(.title3)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Speicherort")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(config.remotePath.isEmpty ? "/" : config.remotePath)
                        .font(.callout)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .foregroundStyle(.tertiary)
                    .font(.caption)
            }
            .padding(.horizontal)
            .padding(.vertical, 10)
            .background(Color(.secondarySystemGroupedBackground))
        }
        .buttonStyle(.plain)
        .disabled(uploadManager.isUploading)
    }
}

private extension UploadRecord {
    var statusIcon: String {
        switch status {
        case .success: return "checkmark.circle.fill"
        case .failure: return "exclamationmark.circle.fill"
        }
    }

    var statusColor: Color {
        switch status {
        case .success: return .green
        case .failure: return .red
        }
    }
}
