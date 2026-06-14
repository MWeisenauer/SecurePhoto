//
//  FTPSConfig.swift
//  SecurePhoto
//

import Foundation

struct FTPSConfig: Codable, Sendable {
    var host: String = ""
    var port: Int = 42156
    var username: String = ""
    var password: String = ""
    var remotePath: String = "/"
    var passiveMode: Bool = true
    var allowSelfSigned: Bool = false

    static func load() -> FTPSConfig {
        guard let data = UserDefaults.standard.data(forKey: "ftpsConfig"),
              let config = try? JSONDecoder().decode(FTPSConfig.self, from: data) else {
            return FTPSConfig()
        }
        return config
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: "ftpsConfig")
        }
    }
}
