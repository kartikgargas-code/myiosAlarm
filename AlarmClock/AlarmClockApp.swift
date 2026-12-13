import SwiftUI
import AppIntents
import AlarmKit
import AlarmClockShared
import UserNotifications
import WidgetKit

@main
struct AlarmClockApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    
    init() {
        // Shrink large title font from ~34 to 28
        UINavigationBar.appearance().largeTitleTextAttributes = [.font: UIFont.systemFont(ofSize: 28, weight: .bold)]
        
        // Register the Live Activity alarm service for the main app
        // App @main entry points already run on the main thread
        MainActor.assumeIsolated {
            LiveActivityAlarmServiceProvider.shared = SharedAlarmService()
        }

        // Keep the Lock Screen battery widget's figure fresh
        BatteryReporter.start()
        // What did the phone actually grant us? Written to the log so the Diagnostics
        // screen answers it without a Mac, and the shared alarm copy is put back so the
        // widgets have something to show even when nothing has been edited.
        SmartWakeDebugLog.log("APPGROUP " + AppGroupResolver.describe(), force: true)
        SharedStorage.republish()
        
        let info = Bundle.main.infoDictionary
        let v = info?["CFBundleShortVersionString"] as? String ?? "?"
        let b = info?["CFBundleVersion"] as? String ?? "?"
        let stamp = info?["AlarmClockBuildStamp"] as? String ?? "unknown"
        SmartWakeDebugLog.log("BUILD: v\(v) (\(b)) commit=\(stamp)")
        
        // Log previous day's silent loop total
        SmartWakeService.shared.logPreviousDayTotal()
        
        // Automatic cleanup at app launch
        Task { @MainActor in
            AlarmCoordinator.sharedInstance?.pruneStitchCacheNow()
        }
        
        // HEARTBEAT timer will be started/stopped via scenePhase in ContentView
        // No timer started here - it will be managed by scene phase changes
    }
    
    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(SoundsUIState())
        }
    }
}

/// Handles orientation and any notification actions delivered by an earlier build.
class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    @MainActor private static var clockLandscapeAllowed = false
    private static let snoozeFiveTitle = "\u{1F7E2} 05 Mins \u{1F634}" // Previous title: "🟢 5 Mins 😴"
    private static let snoozeTenTitle = "\u{1F7E1} 10 Mins \u{1F634}"
    private static let snoozeFifteenTitle = "\u{1F7E0} 15 Mins \u{1F634}"

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        AppDelegate.clockLandscapeAllowed ? .all : .portrait
    }

    @MainActor
    static func setClockLandscapeAllowed(_ allowed: Bool) {
        clockLandscapeAllowed = allowed
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else { return }
        let preferences = UIWindowScene.GeometryPreferences.iOS(
            interfaceOrientations: allowed ? .all : .portrait
        )
        scene.requestGeometryUpdate(preferences) { _ in }
    }

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        AppDelegate.registerNotificationCategories()
        HomeQuickActions.register()
        return true
    }

    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        if connectingSceneSession.role == .windowApplication {
            configuration.delegateClass = AlarmQuickActionSceneDelegate.self
        }
        return configuration
    }

    /// The hold-to-choose snooze notice carries three snooze choices. They run in the
    /// background without unlocking and without opening the app. No custom dismiss
    /// action, so swiping the notice away is inert.
    private static func registerNotificationCategories() {
        let choiceTitles: [(minutes: Int, title: String)] = [
            (5, snoozeFiveTitle),
            (10, snoozeTenTitle),
            (15, snoozeFifteenTitle)
        ]
        let choices = choiceTitles.map { choice in
            UNNotificationAction(
                identifier: "SNOOZE_CHOICE_\(choice.minutes)",
                title: choice.title,
                options: []
            )
        }
        let category = UNNotificationCategory(
            identifier: AlarmNotificationIDs.snoozeChoiceCategory,
            actions: choices,
            intentIdentifiers: [],
            options: []
        )
        UNUserNotificationCenter.current().setNotificationCategories([category])
        SmartWakeDebugLog.log("SNOOZE CHOICE category registered minutes=5,10,15 titles=\(choiceTitles.map { $0.title }.joined(separator: " | "))")
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let identifier = notification.request.identifier
        if identifier == "confirm-skip" || identifier == "confirm-plus10" || identifier == "confirm-minus10" {
            completionHandler([.banner])
        } else {
            completionHandler([])
        }
    }
    
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        let actionId = response.actionIdentifier
        let userInfo = response.notification.request.content.userInfo
        let alarmIDString = userInfo["alarmID"] as? String ?? ""
        let occurrenceKey = userInfo["occurrenceKey"] as? String ?? ""
        
        if let alarmID = UUID(uuidString: alarmIDString) {
            if actionId == "STOP_ALARM" {
                // Stop action: stops this ringing alarm only (playback + its backup alarm)
                SmartWakeDebugLog.log("NOTIFY ALARM action=stop alarm=\(alarmIDString)")
                Task { @MainActor in
                    AlarmPlaybackService.shared.stopRingingAlarmFromNotification(
                        alarmID: alarmID,
                        occurrenceKey: occurrenceKey
                    )
                }
            } else if actionId == "SNOOZE_ALARM" {
                // Snooze tapped on a notice from an earlier build: same shared routine
                SmartWakeDebugLog.log("NOTIFY ALARM action=snooze alarm=\(alarmIDString)")
                Task { @MainActor in
                    await snoozeAlarm(alarmID: alarmID, occurrenceKey: occurrenceKey)
                }
            } else if actionId.hasPrefix("SNOOZE_CHOICE_") {
                // Hold-to-choose snooze: the chosen minutes apply to this ring only
                let minutes = Int(actionId.replacingOccurrences(of: "SNOOZE_CHOICE_", with: "")) ?? 10
                Task { @MainActor in
                    AlarmPlaybackService.shared.snoozeRingingAlarmFromNotification(
                        alarmID: alarmID,
                        occurrenceKey: occurrenceKey,
                        minutes: minutes
                    )
                }
            } else if actionId == UNNotificationDismissActionIdentifier {
                // Swiping the notification away must never silence the alarm
                SmartWakeDebugLog.log("NOTIFY ALARM action=dismissed alarm=\(alarmIDString)")
            }
        }
        
        completionHandler()
    }
    
    @MainActor
    private func snoozeAlarm(alarmID: UUID, occurrenceKey: String) async {
        // Old handler kept for notifications posted by an earlier build. It no longer
        // schedules anything itself: it hands the tap to the one shared snooze routine
        // with the alarm's saved snooze length.
        let savedMinutes = AlarmCoordinator.sharedInstance?
            .alarms.first(where: { $0.id == alarmID })?
            .snoozeDurationMinutes ?? 10
        AlarmPlaybackService.shared.snoozeRingingAlarmFromNotification(
            alarmID: alarmID,
            occurrenceKey: occurrenceKey,
            minutes: savedMinutes
        )
    }
}

final class AlarmQuickActionSceneDelegate: NSObject, UIWindowSceneDelegate {
    func sceneDidBecomeActive(_ scene: UIScene) {
        HomeQuickActions.register()
    }

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let type = connectionOptions.shortcutItem?.type else { return }
        SmartWakeDebugLog.log("QUICK ACTION received type=\(type) source=cold")
        Task { @MainActor in
            _ = await HomeQuickActions.perform(type)
        }
    }

    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem, completionHandler: @escaping (Bool) -> Void) {
        let type = shortcutItem.type
        SmartWakeDebugLog.log("QUICK ACTION received type=\(type) source=running")
        Task { @MainActor in
            completionHandler(await HomeQuickActions.perform(type))
        }
    }
}

@MainActor
enum HomeQuickActions {
    static func register() {
        UIApplication.shared.shortcutItems = [
            UIApplicationShortcutItem(type: "skip", localizedTitle: "\u{1F7E0} Skip next alarm",
                                      localizedSubtitle: nil, icon: UIApplicationShortcutIcon(systemImageName: "forward.end.fill"), userInfo: nil),
            UIApplicationShortcutItem(type: "plus10", localizedTitle: "\u{1F7E2} +10 mins",
                                      localizedSubtitle: nil, icon: UIApplicationShortcutIcon(systemImageName: "plus"), userInfo: nil),
            UIApplicationShortcutItem(type: "minus10", localizedTitle: "\u{1F7E1} -10 mins",
                                      localizedSubtitle: nil, icon: UIApplicationShortcutIcon(systemImageName: "minus"), userInfo: nil)
        ]
        let plistCount = (Bundle.main.object(forInfoDictionaryKey: "UIApplicationShortcutItems") as? [Any])?.count ?? 0
        let dynamicCount = UIApplication.shared.shortcutItems?.count ?? 0
        SmartWakeDebugLog.log("QUICK ACTION registered plistCount=\(plistCount) dynamicCount=\(dynamicCount)")
    }

    private static var coordinatorWaiters: [CheckedContinuation<AlarmCoordinator, Never>] = []

    static func coordinatorReady(_ coordinator: AlarmCoordinator) {
        let waiters = coordinatorWaiters
        coordinatorWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(returning: coordinator)
        }
    }

    private static func readyCoordinator() async -> AlarmCoordinator {
        if let coordinator = AlarmCoordinator.sharedInstance { return coordinator }
        return await withCheckedContinuation { continuation in
            coordinatorWaiters.append(continuation)
        }
    }

    static func perform(_ type: String) async -> Bool {
        guard type == "skip" || type == "plus10" || type == "minus10" else { return false }
        let coordinator = await readyCoordinator()
        let pendingSnooze = coordinator.nextAlarmSnapshot.flatMap { snapshot -> UUID? in
            guard type == "skip", snapshot.isSnooze == true,
                  snapshot.nextOccurrenceDate > Date(),
                  AlarmPlaybackService.shared.hasPendingSnooze(for: snapshot.alarmID) else { return nil }
            return snapshot.alarmID
        }
        let nextRegular = coordinator.nextOccurrence.flatMap { occurrence -> UUID? in
            occurrence.effectiveDate > Date() ? occurrence.alarmID : nil
        }
        guard let alarmID = pendingSnooze ?? nextRegular else {
            SmartWakeDebugLog.log("QUICK ACTION type=\(type) result=no-alarm")
            return true
        }

        let confirmation: String
        switch type {
        case "skip":
            await coordinator.skipNext(id: alarmID)
            confirmation = "Next alarm skipped"
        case "plus10":
            await coordinator.adjustNext(id: alarmID, minutes: 10)
            confirmation = "Alarm moved +10 min"
        default:
            await coordinator.adjustNext(id: alarmID, minutes: -10)
            confirmation = "Alarm moved -10 min"
        }
        AlarmPlaybackService.shared.postQuickActionConfirmation(action: type, text: confirmation)
        SmartWakeDebugLog.log("QUICK ACTION type=\(type) result=ok")
        return true
    }
}

/// App Intents are automatically discovered from the widget extension's Info.plist
/// and the AppIntent protocols used in the widget bundle.
/// No explicit configuration needed in iOS 17+.


enum BatteryReporter {
    static let batteryWidgetKind = "com.example.alarmclock.battery-widget"
    static let nextAlarmWidgetKind = "com.example.alarmclock.next-alarm-widget"
    
    /// The level a reload was last asked for, and when. iOS budgets widget reloads (about 40-70
    /// a day), so asking on every 1% step while charging spent the budget and the widget then
    /// froze on an old number. Only a 5% move, an hour of silence, or a moment that does not
    /// count against the budget gets a reload now.
    private static var lastReloadPercent: Int? = nil
    private static var lastReloadAt: Date = .distantPast
    private static var lastChargingState: Bool? = nil
    /// Count of widget reloads since app launch (for heartbeat)
    static var widgetReloadsSinceLaunch: Int = 0
    
    static func start() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        lastChargingState = UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full
        write(forceReload: true)
        NotificationCenter.default.addObserver(
            forName: UIDevice.batteryLevelDidChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            write(forceReload: false)
        }
        NotificationCenter.default.addObserver(
            forName: UIDevice.batteryStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            let newChargingState = UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full
            if lastChargingState != newChargingState {
                lastChargingState = newChargingState
                write(forceReload: true)
            }
        }
        // A reload asked for while the app is on the way to the background, is not
        // charged to the widget budget - so those are the moments worth spending.
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { _ in
            write(forceReload: true)
        }
        // Keep the stored number recent. No reload ask: the five-minute write is silent.
        Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { _ in
            write(forceReload: false)
        }
    }
    
    /// Called when an alarm is added, removed, or changed to trigger a widget reload
    static func notifyAlarmChanged() {
        write(forceReload: true)
    }
    
    static func write(forceReload: Bool) {
        let level = UIDevice.current.batteryLevel
        guard level >= 0 else { return }
        let defaults = WidgetSettingsStore.defaults
        defaults.set(Double(level), forKey: "appBatteryLevel")
        defaults.set(Date().timeIntervalSince1970, forKey: "appBatteryLevelAt")
        let percent = Int((level * 100).rounded())
        let movedFive = lastReloadPercent.map { abs(percent - $0) >= 5 } ?? true
        let silentTooLong = Date().timeIntervalSince(lastReloadAt) > 3600
        guard forceReload || movedFive || silentTooLong else { return }
        lastReloadPercent = percent
        lastReloadAt = Date()
        // Reload BOTH widget kinds that show battery: circular battery + inline next-alarm
        WidgetCenter.shared.reloadTimelines(ofKind: batteryWidgetKind)
        WidgetCenter.shared.reloadTimelines(ofKind: nextAlarmWidgetKind)
        widgetReloadsSinceLaunch += 2
        // Only log when a reload actually happens
        SmartWakeDebugLog.log("BATTERY reload asked n=\(percent)% force=\(forceReload) moved5=\(movedFive) silent=\(silentTooLong) kinds=\(batteryWidgetKind),\(nextAlarmWidgetKind)")
    }
}

/// The shared App Group the app and the widgets both read, kept in one place so the
/// Diagnostics screen can report exactly what the phone granted.
enum SharedStorage {
    static func resolve() -> String? {
        AppGroupResolver.resolve()
    }

    /// Copy the app's own alarm file into the shared container and reload the widget
    /// kinds. Best-effort: with no usable container there is nothing to do.
    static func republish() {
        guard let group = resolve(),
              let container = FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: group
              ) else {
            return
        }
        let source = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("alarms.json")
        if let data = try? Data(contentsOf: source) {
            try? data.write(to: container.appendingPathComponent("alarms.json"), options: .atomic)
        }

        var kinds = [BatteryReporter.batteryWidgetKind, "com.example.alarmclock.memory-widget"]
        if let nextAlarmKind = Bundle.main.object(forInfoDictionaryKey: "AlarmClockWidgetKind") as? String {
            kinds.append(nextAlarmKind)
        }
        for kind in kinds {
            WidgetCenter.shared.reloadTimelines(ofKind: kind)
        }
    }
}
