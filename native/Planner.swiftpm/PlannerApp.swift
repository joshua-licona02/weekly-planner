import SwiftUI

@main
struct PlannerApp: App {
    @StateObject private var model = PlannerModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                .onChange(of: scenePhase) { phase in
                    if phase == .active { model.refreshCalendar() }     // pick up edits made on your phone
                }
        }
    }
}
