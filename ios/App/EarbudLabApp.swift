import SwiftUI

@main
struct EarbudLabApp: App {
    var body: some Scene {
        WindowGroup {
            if Self.reviewPreviousInstall {
                ContentView()
            } else {
                Container().preferredColorScheme(.dark)
            }
        }
    }

    // A TestFlight upgrade can arrive between a commit and its readback.
    // Keep the original verification screen available until the old receipt clears.
    private static var reviewPreviousInstall: Bool {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--legacy-ui") { return true }
        #endif
        do { return try ReceiptStore.load() != nil }
        catch { return true }
    }
}
