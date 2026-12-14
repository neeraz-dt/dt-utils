import AppKit
import UserNotifications

// One copy only: two would each write their own version of queue.json, and the last write would win.
if let id = Bundle.main.bundleIdentifier, NSRunningApplication.runningApplications(withBundleIdentifier: id).count > 1 {
    exit(0)
}
let app = NSApplication.shared
app.setActivationPolicy(.accessory)   // no Dock icon when run bare; the app bundle gets this from LSUIElement
let notes = NotificationDelegate()
if Bundle.main.bundleIdentifier != nil {
    UNUserNotificationCenter.current().delegate = notes   // permission is asked in the Settings window
    UNUserNotificationCenter.current().setNotificationCategories(noteCategories)
}
let controller = MainActor.assumeIsolated { MenuController() }
notes.onAction = { action, url in MainActor.assumeIsolated { controller.noteAction(action, url) } }
withExtendedLifetime((controller, notes)) { app.run() }
