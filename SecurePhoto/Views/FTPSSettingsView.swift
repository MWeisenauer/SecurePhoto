//
//  FTPSSettingsView.swift
//  SecurePhoto
//

import SwiftUI

struct FTPSSettingsView: View {
    @Binding var config: FTPSConfig
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Server") {
                    TextField("Host (z.B. ftp.example.com)", text: $config.host)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    HStack {
                        Text("Port")
                        Spacer()
                        TextField("42.156", value: $config.port, format: .number)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 80)
                    }
                }

                Section("Anmeldung") {
                    TextField("Benutzername", text: $config.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Passwort", text: $config.password)
                }

                Section("Upload-Pfad") {
                    TextField("Pfad (z.B. /fotos)", text: $config.remotePath)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section {
                    Toggle("Passiver Modus (PASV)", isOn: $config.passiveMode)
                    Toggle("Selbstsignierte Zertifikate erlauben", isOn: $config.allowSelfSigned)
                } header: {
                    Text("Verbindung")
                } footer: {
                    Text(config.passiveMode
                         ? "Passiver Modus: Das Gerät verbindet sich mit dem Server. Empfohlen für Mobilgeräte und NAT-Netzwerke."
                         : "Aktiver Modus: Der Server verbindet sich zurück mit dem Gerät (PORT-Befehl). Funktioniert nur im selben lokalen Netzwerk ohne NAT."
                    )
                }
            }
            .navigationTitle("FTP-Einstellungen")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Speichern") {
                        config.save()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Abbrechen", role: .cancel) {
                        dismiss()
                    }
                }
            }
        }
    }
}
