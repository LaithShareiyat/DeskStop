import Foundation
import UserNotifications

/// Thin wrapper around `UNUserNotificationCenter` for the toast-style
/// notifications that confirm a save or restore. Errors and destructive
/// confirmations still use `NSAlert`: those need the user's attention.
final class Notifier: NSObject {
    static let shared = Notifier()
    private let center = UNUserNotificationCenter.current()

    /// Invoked when the user taps Undo on a restore notification.
    var onUndo: (() -> Void)?
    /// Invoked with the layout's id when the user taps Update on a
    /// desktop-changed notification.
    var onUpdateLayout: ((UUID) -> Void)?

    private static let restoreCategory = "restore"
    private static let undoAction = "undo"
    private static let desktopChangedCategory = "desktopChanged"
    private static let updateLayoutAction = "updateLayout"
    /// One identifier for every desktop-changed prompt, so a newer one
    /// replaces the last instead of stacking up.
    private static let desktopChangedID = "desktop-changed"
    private static let layoutIDKey = "layoutID"

    private override init() {
        super.init()
        center.delegate = self
        let undo = UNNotificationAction(identifier: Self.undoAction, title: "Undo",
                                        options: [.foreground])
        let category = UNNotificationCategory(identifier: Self.restoreCategory,
                                              actions: [undo], intentIdentifiers: [],
                                              options: [])
        let update = UNNotificationAction(identifier: Self.updateLayoutAction, title: "Update",
                                          options: [.foreground])
        let changed = UNNotificationCategory(identifier: Self.desktopChangedCategory,
                                             actions: [update], intentIdentifiers: [],
                                             options: [])
        center.setNotificationCategories([category, changed])
    }

    /// Whether macOS will actually put a banner on screen for us.
    ///
    /// `authorizationStatus` alone is not enough: an app can be authorized with
    /// its alert style set to None, so notifications are delivered but silently
    /// filed in Notification Centre.
    enum DeliveryStatus {
        /// A banner will appear.
        case willShow
        /// Never authorized, or denied.
        case notAuthorized
        /// Authorized, but macOS alert style is None — delivered, never shown.
        case bannersDisabled
    }

    /// Asks the OS for permission to post notifications. Safe to call on
    /// every launch — the system only prompts once, and a denied app is not
    /// re-prompted.
    func requestAuthorization() {
        center.requestAuthorization(options: [.alert, .sound]) { granted, error in
            if let error = error {
                NSLog("DeskStop notification auth error: \(error)")
            } else {
                NSLog("DeskStop notification auth granted: \(granted)")
            }
        }
    }

    func deliveryStatus(completion: @escaping (DeliveryStatus) -> Void) {
        center.getNotificationSettings { settings in
            let result: DeliveryStatus
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                result = settings.alertStyle == .none ? .bannersDisabled : .willShow
            default:
                result = .notAuthorized
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    /// Post a notification. When `undoable`, it carries an Undo action button
    /// that calls `onUndo`.
    func notify(title: String, body: String, undoable: Bool = false) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if undoable { content.categoryIdentifier = Self.restoreCategory }
        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )
        center.add(request) { error in
            if let error = error {
                NSLog("DeskStop notification deliver error: \(error)")
            }
        }
    }

    /// Asks whether to save the changed desktop into a layout. Not tied to
    /// Show Notifications: this question is the feature, not a confirmation.
    func askToUpdate(layoutID: UUID, title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.categoryIdentifier = Self.desktopChangedCategory
        content.userInfo = [Self.layoutIDKey: layoutID.uuidString]
        let request = UNNotificationRequest(identifier: Self.desktopChangedID,
                                            content: content, trigger: nil)
        center.add(request) { error in
            if let error = error {
                NSLog("DeskStop notification deliver error: \(error)")
            }
        }
    }

    /// Takes back the desktop-changed question, shown or not.
    func withdrawUpdatePrompt() {
        center.removeDeliveredNotifications(withIdentifiers: [Self.desktopChangedID])
        center.removePendingNotificationRequests(withIdentifiers: [Self.desktopChangedID])
    }
}

extension Notifier: UNUserNotificationCenterDelegate {
    /// Show banners even when our app is frontmost. Without this, notifications
    /// fired while the user is interacting with our (modal) recorder panel
    /// would be silently swallowed.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    /// Handle the Undo and Update action taps.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        switch response.actionIdentifier {
        case Self.undoAction:
            DispatchQueue.main.async { [weak self] in self?.onUndo?() }
        case Self.updateLayoutAction:
            let info = response.notification.request.content.userInfo
            if let id = (info[Self.layoutIDKey] as? String).flatMap(UUID.init(uuidString:)) {
                DispatchQueue.main.async { [weak self] in self?.onUpdateLayout?(id) }
            }
        default:
            break
        }
        completionHandler()
    }
}

extension UserDefaults {
    private static let notificationsKey = "showSuccessNotifications"

    var showSuccessNotifications: Bool {
        get { object(forKey: Self.notificationsKey) as? Bool ?? true }
        set { set(newValue, forKey: Self.notificationsKey) }
    }
}
