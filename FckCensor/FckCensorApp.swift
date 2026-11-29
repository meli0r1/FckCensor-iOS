import SwiftUI

@main
@MainActor
struct FckCensorApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var library = LibraryModel()
    @StateObject private var player = AudioPlayer()
    @StateObject private var offline = OfflineModel()
    @StateObject private var preferences = AudioPreferences()
    var body: some Scene {
        WindowGroup {
            MainView().environmentObject(library).environmentObject(player).environmentObject(offline).environmentObject(preferences)
                .preferredColorScheme(.dark).tint(.red)
        }
    }
}
