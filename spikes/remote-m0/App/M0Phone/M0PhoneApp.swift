import SwiftUI

@main
struct M0PhoneApp: App {
    @StateObject private var model = Model()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                .onOpenURL { model.accept(pairingText: $0.absoluteString) }
                .task { await model.connect() }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active { Task { await model.connect() } }
                }
        }
    }
}
