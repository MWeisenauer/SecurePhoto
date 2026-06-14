//
//  UploadManager.swift
//  SecurePhoto
//

import Foundation
import UIKit
import Combine

struct UploadRecord: Identifiable {
    let id = UUID()
    let filename: String
    let date: Date
    let status: Status

    enum Status {
        case success
        case failure(String)
    }
}

@MainActor
final class UploadManager: ObservableObject {
    @Published var uploads: [UploadRecord] = []
    @Published var isUploading = false
    @Published var uploadProgress: Double = 0.0
    @Published var errorMessage: String?

    private let client = FTPSClient()

    func uploadPhoto(_ image: UIImage, config: FTPSConfig) async {
        guard !config.host.isEmpty else {
            errorMessage = "Bitte zuerst den FTP-Server in den Einstellungen konfigurieren."
            return
        }

        isUploading = true
        uploadProgress = 0.0
        errorMessage = nil

        let filename = "photo_\(Int(Date().timeIntervalSince1970)).jpg"

        // Exponential-Annäherung: progress = 1 - e^(-t/τ) mit τ = 45 s.
        // Der Balken läuft nie von allein auf 100 % — nur die Server-Bestätigung
        // (226) setzt ihn auf 1.0. So sieht man echten Fortschritt, egal wie
        // schnell der lokale TCP-Buffer die Daten annimmt.
        let startTime = Date()
        let tau = 45.0
        let progressTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let elapsed = Date().timeIntervalSince(startTime)
                self.uploadProgress = 1.0 - exp(-elapsed / tau)
                try? await Task.sleep(nanoseconds: 100_000_000) // 10 fps
            }
        }

        do {
            guard let imageData = image.jpegData(compressionQuality: 0.9) else {
                progressTask.cancel()
                throw FTPError.uploadFailed("Bild konnte nicht in JPEG konvertiert werden.")
            }
            try await client.connect(config: config)
            try await client.upload(data: imageData, filename: filename, remotePath: config.remotePath)
            await client.disconnect()
            progressTask.cancel()
            uploadProgress = 1.0
            uploads.insert(UploadRecord(filename: filename, date: Date(), status: .success), at: 0)
        } catch {
            progressTask.cancel()
            await client.disconnect()
            let msg = error.localizedDescription
            uploads.insert(UploadRecord(filename: filename, date: Date(), status: .failure(msg)), at: 0)
            errorMessage = msg
        }

        uploadProgress = 0.0
        isUploading = false
    }
}
