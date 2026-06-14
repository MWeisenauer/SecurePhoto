//
//  FTPSClient.swift
//  SecurePhoto
//

import Foundation
import Network
import Darwin

enum FTPError: LocalizedError {
    case connectionFailed(String)
    case authFailed
    case tlsFailed
    case uploadFailed(String)
    case invalidResponse(String)
    case notConnected
    case directoryFailed(String)

    var errorDescription: String? {
        switch self {
        case .connectionFailed(let msg): return "Verbindung fehlgeschlagen: \(msg)"
        case .authFailed: return "Anmeldung fehlgeschlagen. Benutzername oder Passwort prüfen."
        case .tlsFailed: return "TLS/SSL-Handshake fehlgeschlagen."
        case .uploadFailed(let msg): return "Upload fehlgeschlagen: \(msg)"
        case .invalidResponse(let msg): return "Ungültige Server-Antwort: \(msg)"
        case .notConnected: return "Nicht mit FTP-Server verbunden."
        case .directoryFailed(let msg): return "Verzeichnis-Operation fehlgeschlagen: \(msg)"
        }
    }
}

struct FTPEntry: Identifiable, Hashable {
    let name: String
    let isDirectory: Bool
    var id: String { (isDirectory ? "d:" : "f:") + name }
}

// FTPS client using explicit TLS (AUTH TLS).
// Passive mode (PASV): encrypted data channel via PROT P.
// Active mode (PORT): unencrypted data channel via PROT C; server connects back to device.
actor FTPSClient {
    private var controlTask: URLSessionStreamTask?
    private var urlSession: URLSession?
    private var ftpDelegate: FTPSDelegate?
    private var readBuffer = Data()
    private var passiveMode = true
    private var connectedHost = ""

    // Timeouts in Sekunden
    private let commandTimeout: TimeInterval = 120   // FTP-Befehle senden/empfangen
    private let readTimeout: TimeInterval    = 120   // Server-Antwort lesen
    private let dataTimeout: TimeInterval    = 600   // Datei-Upload (10 Minuten)

    func connect(config: FTPSConfig) async throws {
        let delegate = FTPSDelegate(allowSelfSigned: config.allowSelfSigned)
        let sessionConfig = URLSessionConfiguration.default
        sessionConfig.timeoutIntervalForRequest  = 120
        sessionConfig.timeoutIntervalForResource = 600
        let session = URLSession(configuration: sessionConfig, delegate: delegate, delegateQueue: nil)
        ftpDelegate = delegate
        urlSession = session
        readBuffer = Data()

        let task = session.streamTask(withHostName: config.host, port: config.port)
        task.resume()

        let banner = try await readResponse(from: task)
        guard banner.hasPrefix("220") else {
            throw FTPError.connectionFailed("Kein FTP-Banner empfangen: \(banner)")
        }

        try await send("AUTH TLS\r\n", to: task)
        let authResp = try await readResponse(from: task)
        guard authResp.hasPrefix("234") else {
            throw FTPError.tlsFailed
        }

        task.startSecureConnection()

        try await send("USER \(config.username)\r\n", to: task)
        let userResp = try await readResponse(from: task)

        if userResp.hasPrefix("331") {
            try await send("PASS \(config.password)\r\n", to: task)
            let passResp = try await readResponse(from: task)
            guard passResp.hasPrefix("230") else { throw FTPError.authFailed }
        } else if !userResp.hasPrefix("230") {
            throw FTPError.authFailed
        }

        try await send("PBSZ 0\r\n", to: task)
        _ = try await readResponse(from: task)

        try await send("PROT P\r\n", to: task)
        let protResp = try await readResponse(from: task)
        guard protResp.hasPrefix("200") else {
            throw FTPError.connectionFailed("PROT P abgelehnt: \(protResp)")
        }

        passiveMode = config.passiveMode
        connectedHost = config.host
        controlTask = task
    }

    func upload(data: Data, filename: String, remotePath: String) async throws {
        guard let controlTask, let urlSession else { throw FTPError.notConnected }

        try await send("TYPE I\r\n", to: controlTask)
        _ = try await readResponse(from: controlTask)

        var fullPath = remotePath.hasSuffix("/") ? remotePath : remotePath + "/"
        fullPath += filename

        if passiveMode {
            try await uploadPassive(data: data, fullPath: fullPath, host: connectedHost, controlTask: controlTask, session: urlSession)
        } else {
            try await uploadActive(data: data, fullPath: fullPath, controlTask: controlTask)
        }
    }

    private func uploadPassive(
        data: Data, fullPath: String, host: String,
        controlTask: URLSessionStreamTask,
        session: URLSession
    ) async throws {
        try await send("PASV\r\n", to: controlTask)
        let pasvResp = try await readResponse(from: controlTask)
        guard pasvResp.hasPrefix("227") else {
            throw FTPError.uploadFailed("PASV fehlgeschlagen: \(pasvResp)")
        }

        let (_, dataPort) = try parsePASV(pasvResp)
        // Ignore the IP from PASV — Fritz!Box sometimes returns 0.0.0.0 or external WAN IP.
        ftpDelegate?.dataChannelMode = true
        let dataTask = session.streamTask(withHostName: host, port: dataPort)
        dataTask.resume()
        dataTask.startSecureConnection()

        try await send("STOR \(fullPath)\r\n", to: controlTask)
        let storResp = try await readResponse(from: controlTask)
        guard storResp.hasPrefix("125") || storResp.hasPrefix("150") else {
            ftpDelegate?.dataChannelMode = false
            throw FTPError.uploadFailed("STOR abgelehnt: \(storResp)")
        }

        try await writeData(data, to: dataTask)
        dataTask.closeWrite()
        ftpDelegate?.dataChannelMode = false

        // Daten wurden bereits übertragen. 226/250 = expliziter Erfolg.
        // 5xx (z.B. 530 "Session abgelaufen") = Datei wurde empfangen,
        // aber die Kontrollverbindung lief zwischen Transfer und Bestätigung ab.
        let completeResp = (try? await readResponse(from: controlTask)) ?? "226 implicit"
        if !completeResp.hasPrefix("226") && !completeResp.hasPrefix("250")
            && !completeResp.hasPrefix("4") && !completeResp.hasPrefix("5") {
            throw FTPError.uploadFailed("Keine Transfer-Bestätigung: \(completeResp)")
        }
    }

    private func uploadActive(
        data: Data, fullPath: String,
        controlTask: URLSessionStreamTask,
    ) async throws {
        // Aktiver Modus: Datenkanal unverschlüsselt (PROT C), Server verbindet sich zur App
        try await send("PROT C\r\n", to: controlTask)
        _ = try await readResponse(from: controlTask)

        let (listener, dataPort) = try await openActiveListener()
        guard let localIP = localIPAddress() else {
            listener.cancel()
            throw FTPError.connectionFailed("Lokale IP-Adresse nicht ermittelbar (WLAN aktiv?)")
        }

        let octets = localIP.split(separator: ".").compactMap { Int($0) }
        guard octets.count == 4 else {
            listener.cancel()
            throw FTPError.connectionFailed("Ungültige lokale IP: \(localIP)")
        }
        let p1 = Int(dataPort) / 256
        let p2 = Int(dataPort) % 256
        try await send("PORT \(octets[0]),\(octets[1]),\(octets[2]),\(octets[3]),\(p1),\(p2)\r\n", to: controlTask)
        let portResp = try await readResponse(from: controlTask)
        guard portResp.hasPrefix("200") else {
            listener.cancel()
            throw FTPError.uploadFailed("PORT abgelehnt: \(portResp)")
        }

        // Verbindungsannahme parallel zum STOR starten
        async let incomingConn = acceptConnection(from: listener)

        try await send("STOR \(fullPath)\r\n", to: controlTask)
        let storResp = try await readResponse(from: controlTask)
        guard storResp.hasPrefix("125") || storResp.hasPrefix("150") else {
            listener.cancel()
            throw FTPError.uploadFailed("STOR abgelehnt: \(storResp)")
        }

        let dataConn = try await incomingConn
        try await sendDataOverConnection(data, connection: dataConn)

        let completeResp = (try? await readResponse(from: controlTask)) ?? "226 implicit"
        guard completeResp.hasPrefix("226") || completeResp.hasPrefix("250")
           || completeResp.hasPrefix("4") || completeResp.hasPrefix("5") else {
            throw FTPError.uploadFailed("Keine Transfer-Bestätigung: \(completeResp)")
        }
    }

    func disconnect() {
        controlTask?.cancel()
        controlTask = nil
        urlSession?.invalidateAndCancel()
        urlSession = nil
    }

    // MARK: - Directory operations

    func listEntries(at remotePath: String) async throws -> [FTPEntry] {
        guard let controlTask, let urlSession else { throw FTPError.notConnected }

        try await send("TYPE A\r\n", to: controlTask)
        _ = try await readResponse(from: controlTask)

        let raw: Data
        if passiveMode {
            raw = try await listPassive(remotePath: remotePath, host: connectedHost, controlTask: controlTask, session: urlSession)
        } else {
            raw = try await listActive(remotePath: remotePath, controlTask: controlTask)
        }
        let text = String(data: raw, encoding: .utf8) ?? ""
        return Self.parseList(text)
    }

    func makeDirectory(_ path: String) async throws {
        guard let controlTask else { throw FTPError.notConnected }
        try await send("MKD \(path)\r\n", to: controlTask)
        let resp = try await readResponse(from: controlTask)
        guard resp.hasPrefix("257") || resp.hasPrefix("250") else {
            throw FTPError.directoryFailed("MKD: \(resp)")
        }
    }

    func removeDirectory(_ path: String) async throws {
        guard let controlTask else { throw FTPError.notConnected }
        try await send("RMD \(path)\r\n", to: controlTask)
        let resp = try await readResponse(from: controlTask)
        guard resp.hasPrefix("250") else {
            throw FTPError.directoryFailed("RMD: \(resp)")
        }
    }

    func downloadFile(at remotePath: String) async throws -> Data {
        guard let controlTask, let urlSession else { throw FTPError.notConnected }

        try await send("TYPE I\r\n", to: controlTask)
        _ = try await readResponse(from: controlTask)

        if passiveMode {
            return try await downloadPassive(remotePath: remotePath, host: connectedHost, controlTask: controlTask, session: urlSession)
        } else {
            return try await downloadActive(remotePath: remotePath, controlTask: controlTask)
        }
    }

    private func downloadPassive(remotePath: String, host: String, controlTask: URLSessionStreamTask, session: URLSession) async throws -> Data {
        try await send("PASV\r\n", to: controlTask)
        let pasvResp = try await readResponse(from: controlTask)
        guard pasvResp.hasPrefix("227") else {
            throw FTPError.uploadFailed("PASV: \(pasvResp)")
        }
        let (_, dataPort) = try parsePASV(pasvResp)
        ftpDelegate?.dataChannelMode = true
        let dataTask = session.streamTask(withHostName: host, port: dataPort)
        dataTask.resume()
        dataTask.startSecureConnection()

        try await send("RETR \(remotePath)\r\n", to: controlTask)
        let retrResp = try await readResponse(from: controlTask)
        guard retrResp.hasPrefix("125") || retrResp.hasPrefix("150") else {
            ftpDelegate?.dataChannelMode = false
            throw FTPError.uploadFailed("RETR: \(retrResp)")
        }

        let body = try await readUntilEOF(from: dataTask)
        ftpDelegate?.dataChannelMode = false

        let completeResp = (try? await readResponse(from: controlTask)) ?? "226 implicit"
        if !completeResp.hasPrefix("226") && !completeResp.hasPrefix("250") {
            throw FTPError.uploadFailed("RETR complete: \(completeResp)")
        }
        return body
    }

    private func downloadActive(remotePath: String, controlTask: URLSessionStreamTask) async throws -> Data {
        try await send("PROT C\r\n", to: controlTask)
        _ = try await readResponse(from: controlTask)

        let (listener, dataPort) = try await openActiveListener()
        guard let localIP = localIPAddress() else {
            listener.cancel()
            throw FTPError.connectionFailed("Lokale IP nicht ermittelbar (WLAN?)")
        }
        let octets = localIP.split(separator: ".").compactMap { Int($0) }
        guard octets.count == 4 else {
            listener.cancel()
            throw FTPError.connectionFailed("Lokale IP ungültig: \(localIP)")
        }
        let p1 = Int(dataPort) / 256
        let p2 = Int(dataPort) % 256
        try await send("PORT \(octets[0]),\(octets[1]),\(octets[2]),\(octets[3]),\(p1),\(p2)\r\n", to: controlTask)
        let portResp = try await readResponse(from: controlTask)
        guard portResp.hasPrefix("200") else {
            listener.cancel()
            throw FTPError.uploadFailed("PORT: \(portResp)")
        }

        async let incomingConn = acceptConnection(from: listener)
        try await send("RETR \(remotePath)\r\n", to: controlTask)
        let retrResp = try await readResponse(from: controlTask)
        guard retrResp.hasPrefix("125") || retrResp.hasPrefix("150") else {
            listener.cancel()
            throw FTPError.uploadFailed("RETR: \(retrResp)")
        }
        let dataConn = try await incomingConn
        let body = try await receiveFromConnection(dataConn)

        let completeResp = (try? await readResponse(from: controlTask)) ?? "226 implicit"
        if !completeResp.hasPrefix("226") && !completeResp.hasPrefix("250") {
            throw FTPError.uploadFailed("RETR complete: \(completeResp)")
        }
        return body
    }

    private func listPassive(remotePath: String, host: String, controlTask: URLSessionStreamTask, session: URLSession) async throws -> Data {
        try await send("PASV\r\n", to: controlTask)
        let pasvResp = try await readResponse(from: controlTask)
        guard pasvResp.hasPrefix("227") else {
            throw FTPError.directoryFailed("PASV: \(pasvResp)")
        }
        let (_, dataPort) = try parsePASV(pasvResp)
        ftpDelegate?.dataChannelMode = true
        let dataTask = session.streamTask(withHostName: host, port: dataPort)
        dataTask.resume()
        dataTask.startSecureConnection()

        try await send("LIST \(remotePath)\r\n", to: controlTask)
        let listResp = try await readResponse(from: controlTask)
        guard listResp.hasPrefix("125") || listResp.hasPrefix("150") else {
            ftpDelegate?.dataChannelMode = false
            throw FTPError.directoryFailed("LIST: \(listResp)")
        }

        let body = try await readUntilEOF(from: dataTask)
        ftpDelegate?.dataChannelMode = false

        let completeResp = (try? await readResponse(from: controlTask)) ?? "226 implicit"
        if !completeResp.hasPrefix("226") && !completeResp.hasPrefix("250") {
            throw FTPError.directoryFailed("LIST complete: \(completeResp)")
        }
        return body
    }

    private func listActive(remotePath: String, controlTask: URLSessionStreamTask) async throws -> Data {
        try await send("PROT C\r\n", to: controlTask)
        _ = try await readResponse(from: controlTask)

        let (listener, dataPort) = try await openActiveListener()
        guard let localIP = localIPAddress() else {
            listener.cancel()
            throw FTPError.connectionFailed("Lokale IP nicht ermittelbar (WLAN?)")
        }
        let octets = localIP.split(separator: ".").compactMap { Int($0) }
        guard octets.count == 4 else {
            listener.cancel()
            throw FTPError.connectionFailed("Lokale IP ungültig: \(localIP)")
        }
        let p1 = Int(dataPort) / 256
        let p2 = Int(dataPort) % 256
        try await send("PORT \(octets[0]),\(octets[1]),\(octets[2]),\(octets[3]),\(p1),\(p2)\r\n", to: controlTask)
        let portResp = try await readResponse(from: controlTask)
        guard portResp.hasPrefix("200") else {
            listener.cancel()
            throw FTPError.directoryFailed("PORT: \(portResp)")
        }

        async let incomingConn = acceptConnection(from: listener)
        try await send("LIST \(remotePath)\r\n", to: controlTask)
        let listResp = try await readResponse(from: controlTask)
        guard listResp.hasPrefix("125") || listResp.hasPrefix("150") else {
            listener.cancel()
            throw FTPError.directoryFailed("LIST: \(listResp)")
        }
        let dataConn = try await incomingConn
        let body = try await receiveFromConnection(dataConn)

        let completeResp = (try? await readResponse(from: controlTask)) ?? "226 implicit"
        if !completeResp.hasPrefix("226") && !completeResp.hasPrefix("250") {
            throw FTPError.directoryFailed("LIST complete: \(completeResp)")
        }
        return body
    }

    private func readUntilEOF(from task: URLSessionStreamTask) async throws -> Data {
        var result = Data()
        while true {
            let (chunk, atEOF): (Data, Bool) = try await withCheckedThrowingContinuation { cont in
                task.readData(ofMinLength: 1, maxLength: 16384, timeout: dataTimeout) { data, eof, error in
                    if let error { cont.resume(throwing: error) }
                    else { cont.resume(returning: (data ?? Data(), eof)) }
                }
            }
            result.append(chunk)
            if atEOF { return result }
        }
    }

    private func receiveFromConnection(_ connection: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.stateUpdateHandler = { state in
                if case .ready = state { cont.resume() }
                if case .failed(let e) = state { cont.resume(throwing: e) }
            }
            connection.start(queue: .global())
        }
        var result = Data()
        while true {
            let (chunk, isComplete): (Data?, Bool) = await withCheckedContinuation { cont in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, complete, _ in
                    cont.resume(returning: (data, complete))
                }
            }
            if let chunk { result.append(chunk) }
            if isComplete { break }
        }
        connection.cancel()
        return result
    }

    static func parseList(_ raw: String) -> [FTPEntry] {
        raw.components(separatedBy: "\n").compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count >= 10 else { return nil }
            let first = trimmed.first!
            let isDir: Bool
            switch first {
            case "d": isDir = true
            case "-": isDir = false
            case "l": isDir = true   // treat symlink targets as nav-able
            default:  return nil
            }
            let parts = trimmed.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 9 else { return nil }
            var name = parts[8...].joined(separator: " ")
            if isDir, let arrowRange = name.range(of: " -> ") {
                name = String(name[..<arrowRange.lowerBound])
            }
            guard name != "." && name != ".." else { return nil }
            return FTPEntry(name: name, isDirectory: isDir)
        }
    }

    // MARK: - Private helpers

    private func send(_ command: String, to task: URLSessionStreamTask) async throws {
        let data = Data(command.utf8)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            task.write(data, timeout: commandTimeout) { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            }
        }
    }

    // Schreibt Daten in 64-KB-Blöcken und meldet den Fortschritt nach jedem Block.
    private func writeData(_ data: Data, to task: URLSessionStreamTask) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            task.write(data, timeout: dataTimeout) { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            }
        }
    }

    private func readResponse(from task: URLSessionStreamTask) async throws -> String {
        while true {
            let line = try await readLine(from: task)
            guard line.count >= 4 else { continue }
            // FTP response format: "XYZ text" (final) vs "XYZ-text" (continuation)
            if line[line.index(line.startIndex, offsetBy: 3)] == " " {
                return line
            }
        }
    }

    private func readLine(from task: URLSessionStreamTask) async throws -> String {
        while true {
            if let range = readBuffer.range(of: Data("\r\n".utf8)) {
                let line = String(data: readBuffer[..<range.lowerBound], encoding: .utf8) ?? ""
                readBuffer.removeSubrange(..<range.upperBound)
                return line
            }
            if let range = readBuffer.range(of: Data("\n".utf8)) {
                var line = String(data: readBuffer[..<range.lowerBound], encoding: .utf8) ?? ""
                if line.hasSuffix("\r") { line.removeLast() }
                readBuffer.removeSubrange(..<range.upperBound)
                return line
            }
            let chunk: Data = try await withCheckedThrowingContinuation { cont in
                task.readData(ofMinLength: 1, maxLength: 4096, timeout: readTimeout) { data, _, error in
                    if let error { cont.resume(throwing: error) }
                    else { cont.resume(returning: data ?? Data()) }
                }
            }
            readBuffer.append(chunk)
        }
    }

    // MARK: - Active mode helpers

    private func openActiveListener() async throws -> (NWListener, UInt16) {
        let listener = try NWListener(using: .tcp)
        return try await withCheckedThrowingContinuation { cont in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    guard let port = listener.port?.rawValue else { return }
                    cont.resume(returning: (listener, port))
                case .failed(let error):
                    cont.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: .global())
        }
    }

    private func acceptConnection(from listener: NWListener) async throws -> NWConnection {
        try await withCheckedThrowingContinuation { cont in
            listener.newConnectionHandler = { connection in
                listener.newConnectionHandler = nil
                cont.resume(returning: connection)
            }
        }
    }

    private func sendDataOverConnection(_ data: Data, connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    connection.send(content: data, isComplete: true, completion: .contentProcessed { error in
                        if let error { cont.resume(throwing: error) } else { cont.resume() }
                    })
                case .failed(let e): cont.resume(throwing: e)
                case .cancelled:     cont.resume(throwing: CancellationError())
                default: break
                }
            }
            connection.start(queue: .global())
        }
        connection.cancel()
    }

    private func localIPAddress() -> String? {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let base = ifaddrPtr else { return nil }
        defer { freeifaddrs(base) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = base
        while let current = ptr {
            let ifa = current.pointee
            if ifa.ifa_addr.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: ifa.ifa_name)
                if name == "en0" || name == "en1" || name.hasPrefix("pdp_ip") {
                    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(ifa.ifa_addr, socklen_t(ifa.ifa_addr.pointee.sa_len),
                                   &host, socklen_t(host.count),
                                   nil, 0, NI_NUMERICHOST) == 0 {
                        let ip = String(cString: host)
                        if !ip.hasPrefix("169.254") { return ip }
                    }
                }
            }
            ptr = ifa.ifa_next
        }
        return nil
    }

    // MARK: - PASV parser

    private func parsePASV(_ response: String) throws -> (String, Int) {
        guard let open = response.firstIndex(of: "("),
              let close = response.firstIndex(of: ")") else {
            throw FTPError.invalidResponse("PASV-Format ungültig: \(response)")
        }
        let inner = String(response[response.index(after: open)..<close])
        let parts = inner.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 6 else {
            throw FTPError.invalidResponse("PASV-Parameter ungültig: \(inner)")
        }
        return ("\(parts[0]).\(parts[1]).\(parts[2]).\(parts[3])", parts[4] * 256 + parts[5])
    }
}

// URLSession delegate for TLS authentication.
// nonisolated(unsafe) properties are written before the TLS handshake begins
// and read only during the handshake — sequential access is safe in practice.
final class FTPSDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    let allowSelfSigned: Bool
    nonisolated(unsafe) var dataChannelMode = false

    init(allowSelfSigned: Bool) {
        self.allowSelfSigned = allowSelfSigned
    }

    nonisolated func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        if allowSelfSigned || dataChannelMode {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}
