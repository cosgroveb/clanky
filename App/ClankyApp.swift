import SwiftUI

@main
struct ClankyApp: App {
    var body: some Scene {
        WindowGroup {
            #if DEBUG && CLANKY_SYNTHETIC && targetEnvironment(simulator)
            if ProcessInfo.processInfo.arguments.contains("--synthetic-simulator") {
                SimulatorTurnView()
            } else {
                ContentUnavailableView("Clanky", systemImage: "terminal",
                                       description: Text("Model setup is unavailable."))
            }
            #else
            LiveAgentView()
            #endif
        }
    }
}
