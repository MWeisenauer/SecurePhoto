//
//  SecurePhotoApp.swift
//  SecurePhoto
//
//  Created by Markus Weisenauer on 15.05.26.
//

import SwiftUI
import CoreData

@main
struct SecurePhotoApp: App {
    let persistenceController = PersistenceController.shared

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(\.managedObjectContext, persistenceController.container.viewContext)
        }
    }
}
