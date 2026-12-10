import Cocoa
@preconcurrency import Contacts
import EventKit
import FlutterMacOS
import UniformTypeIdentifiers
import UserNotifications
import desktop_multi_window

class MainFlutterWindow: NSWindow, UNUserNotificationCenterDelegate {
  // Each window (main + every desktop_multi_window secondary window) gets its
  // own FlutterEngine and binary messenger, so we must register the contacts
  // channel on every messenger.  Channels must be stored — FlutterMethodChannel
  // unregisters its handler in dealloc, so letting one go out of scope silently
  // removes the handler and causes MissingPluginException.
  private var allChannels: [FlutterMethodChannel] = []
  private var calendarNotifyChannels: [FlutterMethodChannel] = []
  private var draftsRefreshChannels: [FlutterMethodChannel] = []
  private var badgeChannel: FlutterMethodChannel?
  private var mainNotificationChannel: FlutterMethodChannel?
  private var systemEventsChannel: FlutterMethodChannel?
  private var appLifecycleChannel: FlutterMethodChannel?
  private var appMenuChannel: FlutterMethodChannel?
  private let eventStore = EKEventStore()

  // Cmd-Q sends -[NSApplication terminate:] straight to the app delegate's
  // applicationShouldTerminate(_:) — it does NOT go through this window's
  // windowShouldClose, so AppDelegate needs a way to reach back into the main
  // window's Flutter engine to ask Dart to shut down cleanly first.
  static weak var shared: MainFlutterWindow?

  /// Asks the Dart side to run its graceful-shutdown path (closing the drift
  /// cache database, saving window state) before the process is allowed to
  /// terminate. Calls [completion] once Dart replies, or immediately if the
  /// channel isn't available.
  func notifyWillTerminate(completion: @escaping () -> Void) {
    guard let channel = appLifecycleChannel else {
      completion()
      return
    }
    channel.invokeMethod("applicationWillTerminate", arguments: nil) { _ in
      completion()
    }
  }

  /// Invoked by AppDelegate's "About NightMail" menu action. The default
  /// orderFrontStandardAboutPanel: box has nothing useful in it (no update
  /// status, no account info), so the menu routes to Settings > About
  /// instead, which already opens on that section by default.
  func showAboutFromMenu() {
    appMenuChannel?.invokeMethod("showAbout", arguments: nil)
  }

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    registerContactsChannel(messenger: flutterViewController.engine.binaryMessenger)
    registerEventKitChannel(messenger: flutterViewController.engine.binaryMessenger)

    // Register the notification channel on the main window only.
    mainNotificationChannel = FlutterMethodChannel(
      name: "au.com.sharpblue.nightmail/notifications",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    mainNotificationChannel?.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(FlutterMethodNotImplemented); return }
      switch call.method {
      case "requestPermission":
        self.handleNotificationPermission(result: result)
      case "showMailNotification":
        let args = call.arguments as? [String: Any] ?? [:]
        self.handleShowMailNotification(args: args, result: result)
      case "showTaskNotification":
        let args = call.arguments as? [String: Any] ?? [:]
        self.handleShowTaskNotification(args: args, result: result)
      case "showTasksSummaryNotification":
        let args = call.arguments as? [String: Any] ?? [:]
        self.handleShowTasksSummaryNotification(args: args, result: result)
      case "showChatNotification":
        let args = call.arguments as? [String: Any] ?? [:]
        self.handleShowChatNotification(args: args, result: result)
      case "scheduleReminder":
        let args = call.arguments as? [String: Any] ?? [:]
        self.handleScheduleReminder(args: args, result: result)
      case "cancelReminder":
        let args = call.arguments as? [String: Any] ?? [:]
        self.handleCancelReminder(args: args, result: result)
      case "pendingReminderIds":
        let args = call.arguments as? [String: Any] ?? [:]
        self.handlePendingReminderIds(args: args, result: result)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    if let ch = mainNotificationChannel { allChannels.append(ch) }

    // Set this window as the UNUserNotificationCenter delegate so we receive
    // foreground and tap callbacks.
    UNUserNotificationCenter.current().delegate = self

    // Same category/action identifiers as NotificationService's Darwin
    // registration on iOS (mailCategoryIdentifier / dismissActionId /
    // markReadActionId / deleteActionId) — this is the macOS desktop half of
    // the mail-notification actions; iOS's own registration is what a paired
    // Apple Watch mirrors, no watchOS app needed for that side.
    let markReadAction = UNNotificationAction(
      identifier: "MAIL_MARK_READ", title: "Mark Read", options: []
    )
    let deleteAction = UNNotificationAction(
      identifier: "MAIL_DELETE", title: "Delete", options: [.destructive]
    )
    let dismissAction = UNNotificationAction(
      identifier: "MAIL_DISMISS", title: "Dismiss", options: []
    )
    let mailCategory = UNNotificationCategory(
      identifier: "MAIL_CATEGORY",
      actions: [dismissAction, markReadAction, deleteAction],
      intentIdentifiers: [],
      options: []
    )
    UNUserNotificationCenter.current().setNotificationCategories([mailCategory])

    // The main window gets the same relay as every secondary window, not just a
    // channel to broadcast *into*: the calendar pane lives in this window, so a
    // cancel or reschedule made here invokes notifyEventSaved on this
    // messenger. A handler-less channel answers that with
    // MissingPluginException and the sub-windows are never told.
    registerCalendarRefreshRelay(messenger: flutterViewController.engine.binaryMessenger)
    registerDraftsRefreshRelay(messenger: flutterViewController.engine.binaryMessenger)

    registerWindowUtilsChannel(messenger: flutterViewController.engine.binaryMessenger) { [weak self] in self }
    registerBrowserLauncherChannel(messenger: flutterViewController.engine.binaryMessenger)
    registerClipboardChannel(messenger: flutterViewController.engine.binaryMessenger)

    // Register contacts + plugins for every secondary window too.
    FlutterMultiWindowPlugin.setOnWindowCreatedCallback { [weak self] controller in
      let channelsBefore = self?.allChannels.count ?? 0
      RegisterGeneratedPlugins(registry: controller)
      // FlutterLocalNotificationsPlugin.register(with:) sets itself as the
      // UNUserNotificationCenter delegate every time it is registered, so the
      // line above hands every notification callback to a plugin instance
      // that only answers for alerts it scheduled itself — and returns
      // without calling the completion handler for ours. Take the delegate
      // back at once; see macos/CLAUDE.md "The Notification Delegate Is
      // Stolen by Every Sub-Window".
      if let self { UNUserNotificationCenter.current().delegate = self }
      self?.registerContactsChannel(messenger: controller.engine.binaryMessenger)
      self?.registerEventKitChannel(messenger: controller.engine.binaryMessenger)
      self?.registerCalendarRefreshRelay(messenger: controller.engine.binaryMessenger)
      self?.registerDraftsRefreshRelay(messenger: controller.engine.binaryMessenger)
      self?.registerNotificationRelay(messenger: controller.engine.binaryMessenger)
      self?.registerWindowUtilsChannel(
        messenger: controller.engine.binaryMessenger,
        windowProvider: { [weak controller] in controller?.view.window }
      )
      self?.registerBrowserLauncherChannel(messenger: controller.engine.binaryMessenger)
      self?.registerClipboardChannel(messenger: controller.engine.binaryMessenger)
      self?.registerDesktopDrop(on: controller)
      if let self {
        self.tearDownEngineWhenClosed(
          controller, channels: Array(self.allChannels[channelsBefore...]))
      }
    }

    badgeChannel = FlutterMethodChannel(
      name: "au.com.sharpblue.nightmail/badge",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    badgeChannel?.setMethodCallHandler { call, result in
      if call.method == "setBadgeCount" {
        let count = call.arguments as? Int ?? 0
        NSApp.dockTile.badgeLabel = count > 0 ? "\(count)" : nil
        result(nil)
      } else {
        result(FlutterMethodNotImplemented)
      }
    }

    systemEventsChannel = FlutterMethodChannel(
      name: "au.com.sharpblue.nightmail/system_events",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didWakeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.systemEventsChannel?.invokeMethod("systemDidWake", arguments: nil)
    }

    appLifecycleChannel = FlutterMethodChannel(
      name: "au.com.sharpblue.nightmail/app_lifecycle",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )

    // Main window only — the "About" menu action always targets the main
    // window's Settings dialog, regardless of which window is key.
    appMenuChannel = FlutterMethodChannel(
      name: "au.com.sharpblue.nightmail/app_menu",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    MainFlutterWindow.shared = self

    super.awakeFromNib()
  }

  // MARK: - UNUserNotificationCenter

  private func handleNotificationPermission(result: @escaping FlutterResult) {
    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
      DispatchQueue.main.async { result(granted ? "granted" : "denied") }
    }
  }

  private func handleShowMailNotification(args: [String: Any], result: @escaping FlutterResult) {
    let id        = args["id"]        as? String ?? ""
    let title     = args["title"]     as? String ?? ""
    let body      = args["body"]      as? String ?? ""
    let emailId   = args["emailId"]   as? String ?? id
    let accountId = args["accountId"] as? String ?? ""

    let content            = UNMutableNotificationContent()
    content.title          = title
    content.body           = body
    content.sound          = .default
    content.categoryIdentifier = "MAIL_CATEGORY"
    content.userInfo       = ["type": "email", "emailId": emailId, "accountId": accountId]

    // Use a time-interval trigger of 0.1s — UNUserNotificationCenter requires
    // a trigger; immediate display is not supported.
    let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 0.1, repeats: false)
    let request = UNNotificationRequest(
      identifier: "new_email_\(emailId)",
      content: content,
      trigger: trigger
    )
    UNUserNotificationCenter.current().add(request) { _ in
      DispatchQueue.main.async { result(nil) }
    }
  }

  private func handleShowTaskNotification(args: [String: Any], result: @escaping FlutterResult) {
    let id        = args["id"]        as? String ?? ""
    let title     = args["title"]     as? String ?? ""
    let body      = args["body"]      as? String ?? ""
    let taskId    = args["taskId"]    as? String ?? ""
    let listId    = args["listId"]    as? String ?? ""
    let accountId = args["accountId"] as? String ?? ""

    let content       = UNMutableNotificationContent()
    content.title     = title
    content.body      = body
    content.sound     = .default
    content.userInfo  = [
      "type": "task", "taskId": taskId, "listId": listId, "accountId": accountId,
    ]

    let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 0.1, repeats: false)
    let request = UNNotificationRequest(
      identifier: "task_reminder_\(id)",
      content: content,
      trigger: trigger
    )
    UNUserNotificationCenter.current().add(request) { _ in
      DispatchQueue.main.async { result(nil) }
    }
  }

  private func handleShowTasksSummaryNotification(args: [String: Any], result: @escaping FlutterResult) {
    let id        = args["id"]        as? String ?? ""
    let title     = args["title"]     as? String ?? ""
    let body      = args["body"]      as? String ?? ""
    let accountId = args["accountId"] as? String ?? ""

    let content       = UNMutableNotificationContent()
    content.title     = title
    content.body      = body
    content.sound     = .default
    content.userInfo  = ["type": "tasksSummary", "accountId": accountId]

    let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 0.1, repeats: false)
    let request = UNNotificationRequest(
      identifier: "tasks_summary_\(id)",
      content: content,
      trigger: trigger
    )
    UNUserNotificationCenter.current().add(request) { _ in
      DispatchQueue.main.async { result(nil) }
    }
  }

  /// Schedules a calendar reminder ("event", the default) or a task due alert
  /// ("task", passed as `kind`). The two differ only in the userInfo they
  /// carry — which decides the tap route — and in the identifier namespace, so
  /// a cancel for one kind can never remove the other's pending request.
  private func handleScheduleReminder(args: [String: Any], result: @escaping FlutterResult) {
    let id        = args["id"]       as? String ?? ""
    let kind      = args["kind"]     as? String ?? "event"
    let title     = args["title"]    as? String ?? ""
    let body      = args["body"]     as? String ?? ""
    let triggerMs = (args["triggerMs"] as? NSNumber)?.int64Value ?? 0

    let triggerDate = Date(timeIntervalSince1970: Double(triggerMs) / 1000.0)
    let interval    = triggerDate.timeIntervalSinceNow
    guard interval > 0 else { result(nil); return }

    let content       = UNMutableNotificationContent()
    content.title     = title
    content.body      = body
    content.sound     = .default

    var userInfo: [String: Any]
    if kind == "task" {
      userInfo = [
        "type": "task",
        "taskId": args["taskId"] as? String ?? "",
        "listId": args["listId"] as? String ?? "",
        "accountId": args["accountId"] as? String ?? "",
      ]
    } else {
      userInfo = [
        "type": "reminder",
        "eventId": args["eventId"] as? String ?? id,
        "eventTitle": title,
      ]
      if let iso = args["startIso"] as? String { userInfo["startIso"] = iso }
      // A reminder is one alert in a series counting down to the start. The
      // countdown travels with the request so `reconcileSeries` can tell a
      // replayed, older alert from the newest one.
      if let mins = args["minutesUntilStart"] as? NSNumber {
        userInfo["minutesUntilStart"] = mins.intValue
      }
      // One thread per meeting. A reminder is a countdown of several alerts;
      // threading them makes Notification Center stack them as one group,
      // which is the only tidying that also happens when the app is not
      // running to do it itself (see `reconcileSeries`).
      content.threadIdentifier = "\(kind)_reminder_\(Self.reminderSeriesKey(id))"
    }
    content.userInfo  = userInfo

    let trigger = UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false)
    let request = UNNotificationRequest(
      identifier: "\(kind)_reminder_\(id)",
      content: content,
      trigger: trigger
    )

    UNUserNotificationCenter.current().add(request) { error in
      DispatchQueue.main.async {
        if let e = error {
          result(FlutterError(code: "SCHEDULE_ERROR", message: e.localizedDescription, details: nil))
        } else {
          result(nil)
        }
      }
    }
  }

  /// The key a whole reminder series shares: `acct::event::5` → `acct::event`.
  /// The first alert of a series carries the bare key already, so it is
  /// returned unchanged. Mirrors `_followUpKey` on the Dart side.
  private static func reminderSeriesKey(_ key: String) -> String {
    guard let range = key.range(of: #"::\d+$"#, options: .regularExpression) else {
      return key
    }
    return String(key[..<range.lowerBound])
  }

  /// The minutes-before-start a reminder alert stands for, so two alerts of
  /// one series can be ordered. Read from the request's `minutesUntilStart`;
  /// a request scheduled before that key existed falls back to the `::offset`
  /// suffix of its identifier, and the bare first alert — the lead-time
  /// warning, the earliest of any series — to `Int.max`.
  private static func countdownOffset(of request: UNNotificationRequest) -> Int {
    if let mins = request.content.userInfo["minutesUntilStart"] as? Int { return mins }
    if let range = request.identifier.range(of: #"::\d+$"#, options: .regularExpression) {
      return Int(request.identifier[range].dropFirst(2)) ?? Int.max
    }
    return Int.max
  }

  /// Folds a meeting's countdown into one banner at delivery time. Given the
  /// alert about to be presented, looks at what of the same series is already
  /// in Notification Center and calls `completion` with `true` when this alert
  /// should be shown: the earlier alerts ("Starting in 10 minutes") are then
  /// removed so "Starting in 5 minutes" replaces them and "Starting now"
  /// stands alone. `false` means a *later* alert of the series is already
  /// delivered — the Mac slept through the countdown and the daemon is
  /// replaying it out of order on wake — so this one is stale and the caller
  /// presents nothing rather than replace the newer banner with an older one.
  ///
  /// Only the alerts of *this* series are touched: the identifier namespace is
  /// `event_reminder_<acct>::<event>[::<offset>]`, event ids never contain
  /// `::`, and the alert being presented is excluded by id. Runs from
  /// `willPresent`, which fires only while the app is running (and only while
  /// this window is still the delegate — see the sub-window callback in
  /// `awakeFromNib`); a countdown delivered with NightMail closed is left to
  /// the thread grouping set at scheduling time. `completion` is called on the
  /// main thread.
  private func reconcileSeries(
    presenting request: UNNotificationRequest,
    completion: @escaping (_ present: Bool) -> Void
  ) {
    let prefix = "event_reminder_"
    let identifier = request.identifier
    guard identifier.hasPrefix(prefix) else {
      DispatchQueue.main.async { completion(true) }
      return
    }
    let series = prefix + Self.reminderSeriesKey(String(identifier.dropFirst(prefix.count)))
    let offset = Self.countdownOffset(of: request)
    let center = UNUserNotificationCenter.current()
    center.getDeliveredNotifications { delivered in
      let siblings = delivered.map { $0.request }.filter {
        $0.identifier != identifier
          && ($0.identifier == series || $0.identifier.hasPrefix(series + "::"))
      }
      let superseded = siblings.contains { Self.countdownOffset(of: $0) < offset }
      if !superseded, !siblings.isEmpty {
        center.removeDeliveredNotifications(withIdentifiers: siblings.map { $0.identifier })
      }
      DispatchQueue.main.async { completion(!superseded) }
    }
  }

  /// Removes pending alerts by id. A calendar reminder is a *series* — the
  /// lead-time alert plus a countdown to the start — so `ids` cancels the whole
  /// set in one call; `id` is the single-alert form task reminders use.
  private func handleCancelReminder(args: [String: Any], result: @escaping FlutterResult) {
    let kind = args["kind"] as? String ?? "event"
    let ids  = (args["ids"] as? [String]) ?? [args["id"] as? String ?? ""]
    UNUserNotificationCenter.current().removePendingNotificationRequests(
      withIdentifiers: ids.map { "\(kind)_reminder_\($0)" }
    )
    result(nil)
  }

  /// The identifiers UNUserNotificationCenter is still holding for this app,
  /// stripped back to the keys Dart scheduled them under.
  ///
  /// `add` reports success for a request the system discards — every platform
  /// caps how many pending alerts one app may hold — so this is the only way
  /// the Dart side can tell what it asked for from what is actually queued.
  private func handlePendingReminderIds(args: [String: Any], result: @escaping FlutterResult) {
    let kind = args["kind"] as? String ?? "event"
    let prefix = "\(kind)_reminder_"
    UNUserNotificationCenter.current().getPendingNotificationRequests { requests in
      let ids = requests.compactMap { request -> String? in
        guard request.identifier.hasPrefix(prefix) else { return nil }
        return String(request.identifier.dropFirst(prefix.count))
      }
      DispatchQueue.main.async { result(ids) }
    }
  }

  /// A new chat message. One identifier per conversation, so a newer
  /// message replaces its banner; a thread per chat system stacks them.
  /// `target` is opaque JSON handed back to Dart on a tap.
  private func handleShowChatNotification(args: [String: Any], result: @escaping FlutterResult) {
    let id     = args["id"]     as? String ?? ""
    let group  = args["group"]  as? String ?? ""
    let title  = args["title"]  as? String ?? ""
    let body   = args["body"]   as? String ?? ""
    let target = args["target"] as? String ?? ""

    let content              = UNMutableNotificationContent()
    content.title            = title
    content.body             = body
    content.sound            = .default
    content.threadIdentifier = "chat_\(group)"
    content.userInfo         = ["type": "chat", "target": target]

    let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 0.1, repeats: false)
    let request = UNNotificationRequest(
      identifier: "chat_\(id)",
      content: content,
      trigger: trigger
    )
    UNUserNotificationCenter.current().add(request) { _ in
      DispatchQueue.main.async { result(nil) }
    }
  }

  // Called when a notification is delivered while the app is in the foreground.
  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    let userInfo = notification.request.content.userInfo
    let type = userInfo["type"] as? String

    let present: () -> Void = {
      if #available(macOS 11.0, *) {
        completionHandler([.banner, .sound])
      } else {
        completionHandler([.alert, .sound])
      }
    }

    guard type == "reminder" else { present(); return }

    // The meeting-reminders dialog is not opened from here: the main
    // window's Dart side drives it off wall-clock time on every platform
    // (`MeetingReminderBoard`), since this is the only platform with a
    // delivery hook to drive it from.
    reconcileSeries(presenting: notification.request) { show in
      // A later alert of this countdown is already on screen: this one is
      // stale, so no banner.
      guard show else { completionHandler([]); return }
      present()
    }
  }

  // Called when the user taps a delivered notification (app was in background or closed).
  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    let userInfo = response.notification.request.content.userInfo
    let type = userInfo["type"] as? String

    // Mark Read / Delete mutate in place and must not steal focus — the
    // point of an action button is not opening the app. Dismiss needs no
    // native call at all; the OS already removes the banner for any action
    // tap. Falls through to the open-on-tap branches below only for the
    // default tap (and any other userInfo type), which still activates.
    if type == "email", response.actionIdentifier == "MAIL_MARK_READ" {
      let emailId   = userInfo["emailId"]   as? String ?? ""
      let accountId = userInfo["accountId"] as? String ?? ""
      mainNotificationChannel?.invokeMethod(
        "markEmailRead",
        arguments: ["emailId": emailId, "accountId": accountId]
      )
      completionHandler()
      return
    }
    if type == "email", response.actionIdentifier == "MAIL_DELETE" {
      let emailId   = userInfo["emailId"]   as? String ?? ""
      let accountId = userInfo["accountId"] as? String ?? ""
      mainNotificationChannel?.invokeMethod(
        "deleteEmailNotification",
        arguments: ["emailId": emailId, "accountId": accountId]
      )
      completionHandler()
      return
    }
    if response.actionIdentifier == "MAIL_DISMISS" {
      completionHandler()
      return
    }

    NSApp.activate(ignoringOtherApps: true)

    if type == "email" {
      let emailId   = userInfo["emailId"]   as? String ?? ""
      let accountId = userInfo["accountId"] as? String ?? ""
      mainNotificationChannel?.invokeMethod(
        "openEmail",
        arguments: ["emailId": emailId, "accountId": accountId]
      )
    } else if type == "task" {
      let taskId    = userInfo["taskId"]    as? String ?? ""
      let listId    = userInfo["listId"]    as? String ?? ""
      let accountId = userInfo["accountId"] as? String ?? ""
      mainNotificationChannel?.invokeMethod(
        "openTask",
        arguments: ["taskId": taskId, "listId": listId, "accountId": accountId]
      )
    } else if type == "tasksSummary" {
      let accountId = userInfo["accountId"] as? String ?? ""
      mainNotificationChannel?.invokeMethod(
        "openTasks",
        arguments: ["accountId": accountId]
      )
    } else if type == "chat" {
      let target = userInfo["target"] as? String ?? ""
      mainNotificationChannel?.invokeMethod(
        "openChat",
        arguments: ["target": target]
      )
    } else {
      // Calendar reminder tap (or legacy notification without a type).
      let eventId  = userInfo["eventId"]  as? String ?? ""
      let startIso = userInfo["startIso"] as? String
      var args: [String: Any] = ["eventId": eventId]
      if let iso = startIso { args["startIso"] = iso }
      mainNotificationChannel?.invokeMethod("openCalendarEvent", arguments: args)
    }
    completionHandler()
  }

  // MARK: - Calendar refresh relay

  private func registerCalendarRefreshRelay(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(
      name: "au.com.sharpblue.nightmail/calendar_refresh",
      binaryMessenger: messenger
    )
    channel.setMethodCallHandler { [weak self] call, result in
      if call.method == "notifyEventSaved" {
        // Broadcast eventSaved to all registered Flutter engines.
        self?.calendarNotifyChannels.forEach { $0.invokeMethod("eventSaved", arguments: nil) }
        result(nil)
      } else {
        result(FlutterMethodNotImplemented)
      }
    }
    calendarNotifyChannels.append(channel)
    allChannels.append(channel)
  }

  // MARK: - Drafts refresh relay

  private func registerDraftsRefreshRelay(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(
      name: "au.com.sharpblue.nightmail/drafts_refresh",
      binaryMessenger: messenger
    )
    channel.setMethodCallHandler { [weak self] call, result in
      if call.method == "notifyDraftChanged" {
        // Broadcast draftChanged to all registered Flutter engines.
        self?.draftsRefreshChannels.forEach { $0.invokeMethod("draftChanged", arguments: nil) }
        result(nil)
      } else {
        result(FlutterMethodNotImplemented)
      }
    }
    draftsRefreshChannels.append(channel)
    allChannels.append(channel)
  }

  // MARK: - Notification relay for secondary windows

  /// Registers a notifications channel on a secondary window's messenger so that
  /// scheduleReminder / cancelReminder calls from those windows reach the same Swift
  /// handlers.
  private func registerNotificationRelay(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(
      name: "au.com.sharpblue.nightmail/notifications",
      binaryMessenger: messenger
    )
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(FlutterMethodNotImplemented); return }
      switch call.method {
      case "showMailNotification":
        let args = call.arguments as? [String: Any] ?? [:]
        self.handleShowMailNotification(args: args, result: result)
      case "showTaskNotification":
        let args = call.arguments as? [String: Any] ?? [:]
        self.handleShowTaskNotification(args: args, result: result)
      case "showTasksSummaryNotification":
        let args = call.arguments as? [String: Any] ?? [:]
        self.handleShowTasksSummaryNotification(args: args, result: result)
      case "showChatNotification":
        let args = call.arguments as? [String: Any] ?? [:]
        self.handleShowChatNotification(args: args, result: result)
      case "scheduleReminder":
        let args = call.arguments as? [String: Any] ?? [:]
        self.handleScheduleReminder(args: args, result: result)
      case "cancelReminder":
        let args = call.arguments as? [String: Any] ?? [:]
        self.handleCancelReminder(args: args, result: result)
      case "pendingReminderIds":
        let args = call.arguments as? [String: Any] ?? [:]
        self.handlePendingReminderIds(args: args, result: result)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    allChannels.append(channel)
  }

  // MARK: - EventKit channel

  private func registerEventKitChannel(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(
      name: "au.com.sharpblue.nightmail/eventkit",
      binaryMessenger: messenger
    )
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(FlutterMethodNotImplemented); return }
      switch call.method {
      case "requestPermission":
        self.handleEventKitRequestPermission(result: result)
      case "getEvents":
        let args = call.arguments as? [String: Any] ?? [:]
        let startMs = (args["startMs"] as? NSNumber)?.int64Value ?? 0
        let endMs = (args["endMs"] as? NSNumber)?.int64Value ?? 0
        self.handleGetEvents(startMs: startMs, endMs: endMs, result: result)
      case "createEvent":
        let args = call.arguments as? [String: Any] ?? [:]
        self.handleCreateEvent(args: args, result: result)
      case "updateEvent":
        let args = call.arguments as? [String: Any] ?? [:]
        self.handleUpdateEvent(args: args, result: result)
      case "deleteEvent":
        let id = (call.arguments as? [String: Any])?["id"] as? String ?? ""
        self.handleDeleteEvent(id: id, result: result)
      case "deleteEventSeries":
        let id = (call.arguments as? [String: Any])?["id"] as? String ?? ""
        self.handleDeleteEventSeries(id: id, result: result)
      case "deleteEventByUID":
        let args = call.arguments as? [String: Any]
        let uid = args?["uid"] as? String ?? ""
        let occurrenceStartMs = (args?["occurrenceStartMs"] as? NSNumber)?.int64Value
        self.handleDeleteEventByUID(
          uid: uid, occurrenceStartMs: occurrenceStartMs, result: result)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    allChannels.append(channel)
  }

  private func handleEventKitRequestPermission(result: @escaping FlutterResult) {
    let status = EKEventStore.authorizationStatus(for: .event)
    switch status {
    case .authorized:
      result("granted")
      return
    case .denied, .restricted:
      result("permanentlyDenied")
      return
    default:
      break
    }

    if #available(macOS 14.0, *) {
      eventStore.requestFullAccessToEvents { granted, _ in
        DispatchQueue.main.async { result(granted ? "granted" : "denied") }
      }
    } else {
      eventStore.requestAccess(to: .event) { granted, _ in
        DispatchQueue.main.async { result(granted ? "granted" : "denied") }
      }
    }
  }

  private func handleGetEvents(startMs: Int64, endMs: Int64, result: @escaping FlutterResult) {
    guard EKEventStore.authorizationStatus(for: .event) == .authorized else {
      result([])
      return
    }
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      guard let self else { result([]); return }
      let start = Date(timeIntervalSince1970: Double(startMs) / 1000.0)
      let end   = Date(timeIntervalSince1970: Double(endMs)   / 1000.0)
      let predicate = self.eventStore.predicateForEvents(
        withStart: start, end: end,
        calendars: self.eventStore.calendars(for: .event)
      )
      let events = self.eventStore.events(matching: predicate)
      let maps: [[String: Any]] = events.compactMap { e in
        guard let eid = e.eventIdentifier else { return nil }
        var m: [String: Any] = [
          "id":      eid,
          "title":   e.title ?? "",
          "startMs": Int64(e.startDate.timeIntervalSince1970 * 1000),
          "endMs":   Int64(e.endDate.timeIntervalSince1970   * 1000),
          "isAllDay": e.isAllDay,
        ]
        if let loc = e.location, !loc.isEmpty  { m["location"] = loc }
        if let notes = e.notes, !notes.isEmpty { m["notes"]    = notes }
        if let minutes = self.reminderMinutes(for: e) { m["reminderMinutes"] = minutes }
        return m
      }
      DispatchQueue.main.async { result(maps) }
    }
  }

  private func handleCreateEvent(args: [String: Any], result: @escaping FlutterResult) {
    guard EKEventStore.authorizationStatus(for: .event) == .authorized else {
      result(FlutterError(code: "PERMISSION_DENIED", message: "Calendar access not granted", details: nil))
      return
    }
    guard let defaultCalendar = eventStore.defaultCalendarForNewEvents else {
      result(FlutterError(code: "NO_CALENDAR", message: "No default calendar found", details: nil))
      return
    }
    let event = EKEvent(eventStore: eventStore)
    event.title    = args["title"]    as? String ?? ""
    event.isAllDay = args["isAllDay"] as? Bool   ?? false
    event.location = args["location"] as? String
    event.notes    = args["notes"]    as? String
    let startMs = (args["startMs"] as? NSNumber)?.int64Value ?? 0
    let endMs   = (args["endMs"]   as? NSNumber)?.int64Value ?? 0
    event.startDate = Date(timeIntervalSince1970: Double(startMs) / 1000.0)
    event.endDate   = Date(timeIntervalSince1970: Double(endMs)   / 1000.0)
    event.calendar  = defaultCalendar
    do {
      try eventStore.save(event, span: .thisEvent)
      result(self.eventMap(event))
    } catch {
      result(FlutterError(code: "SAVE_ERROR", message: error.localizedDescription, details: nil))
    }
  }

  private func handleUpdateEvent(args: [String: Any], result: @escaping FlutterResult) {
    let id = args["id"] as? String ?? ""
    guard let event = eventStore.event(withIdentifier: id) else {
      result(FlutterError(code: "NOT_FOUND", message: "Event not found: \(id)", details: nil))
      return
    }
    event.title    = args["title"]    as? String ?? event.title
    event.isAllDay = args["isAllDay"] as? Bool   ?? event.isAllDay
    event.location = args["location"] as? String
    event.notes    = args["notes"]    as? String
    if let startMs = (args["startMs"] as? NSNumber)?.int64Value {
      event.startDate = Date(timeIntervalSince1970: Double(startMs) / 1000.0)
    }
    if let endMs = (args["endMs"] as? NSNumber)?.int64Value {
      event.endDate = Date(timeIntervalSince1970: Double(endMs) / 1000.0)
    }
    do {
      try eventStore.save(event, span: .thisEvent)
      result(self.eventMap(event))
    } catch {
      result(FlutterError(code: "SAVE_ERROR", message: error.localizedDescription, details: nil))
    }
  }

  private func handleDeleteEvent(id: String, result: @escaping FlutterResult) {
    guard let event = eventStore.event(withIdentifier: id) else {
      result(nil)  // already gone
      return
    }
    do {
      try eventStore.remove(event, span: .thisEvent)
      result(nil)
    } catch {
      result(FlutterError(code: "DELETE_ERROR", message: error.localizedDescription, details: nil))
    }
  }

  private func handleDeleteEventSeries(id: String, result: @escaping FlutterResult) {
    guard let event = eventStore.event(withIdentifier: id) else {
      result(nil)  // already gone
      return
    }
    do {
      try eventStore.remove(event, span: .futureEvents)
      result(nil)
    } catch {
      result(FlutterError(code: "DELETE_ERROR", message: error.localizedDescription, details: nil))
    }
  }

  /// Removes the meeting a cancellation names, and only that.
  ///
  /// `calendarItems(withExternalIdentifier:)` resolves a recurring meeting to
  /// its master, and removing the master with `.thisEvent` removes the
  /// series' *first* occurrence — whichever one was cancelled. With
  /// [occurrenceStartMs] (the cancellation's RECURRENCE-ID) the occurrence is
  /// found by its original date and removed alone; without it the whole
  /// meeting was cancelled, so a series goes with `.futureEvents` from its
  /// master. See lib/infrastructure/calendar/CLAUDE.md.
  private func handleDeleteEventByUID(
    uid: String, occurrenceStartMs: Int64?, result: @escaping FlutterResult
  ) {
    let items = eventStore.calendarItems(withExternalIdentifier: uid)
      .compactMap { $0 as? EKEvent }
    if let ms = occurrenceStartMs {
      let occurrence = Date(timeIntervalSince1970: Double(ms) / 1000)
      let calendars = Array(Set(items.compactMap { $0.calendar }))
      if !calendars.isEmpty {
        let predicate = eventStore.predicateForEvents(
          withStart: occurrence.addingTimeInterval(-86_400),
          end: occurrence.addingTimeInterval(86_400),
          calendars: calendars)
        for event in eventStore.events(matching: predicate)
        where event.calendarItemExternalIdentifier == uid
          && abs((event.occurrenceDate ?? event.startDate)
            .timeIntervalSince(occurrence)) < 1 {
          try? eventStore.remove(event, span: .thisEvent)
        }
      }
    } else {
      for event in items {
        // Detached occurrences go with their series; removing them again throws.
        try? eventStore.remove(
          event, span: event.hasRecurrenceRules ? .futureEvents : .thisEvent)
      }
    }
    // Nothing matched — not in the local store, or already removed.
    result(nil)
  }

  private func eventMap(_ e: EKEvent) -> [String: Any] {
    var m: [String: Any] = [
      "id":       e.eventIdentifier as Any,
      "title":    e.title           as Any,
      "startMs":  Int64(e.startDate.timeIntervalSince1970 * 1000),
      "endMs":    Int64(e.endDate.timeIntervalSince1970   * 1000),
      "isAllDay": e.isAllDay,
    ]
    if let loc   = e.location, !loc.isEmpty   { m["location"] = loc }
    if let notes = e.notes,    !notes.isEmpty { m["notes"]    = notes }
    if let minutes = reminderMinutes(for: e)  { m["reminderMinutes"] = minutes }
    return m
  }

  /// Minutes before start of the earliest-firing alarm on [e], if any.
  /// EKAlarm.relativeOffset is negative for "before start", in seconds.
  private func reminderMinutes(for e: EKEvent) -> Int? {
    guard let alarms = e.alarms, !alarms.isEmpty else { return nil }
    let minutesValues = alarms.compactMap { alarm -> Int? in
      let offset = alarm.relativeOffset
      guard offset < 0 else { return nil }
      return Int((-offset / 60.0).rounded())
    }
    return minutesValues.max()
  }

  // MARK: - Contacts channel

  private func registerContactsChannel(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(
      name: "au.com.sharpblue.nightmail/contacts",
      binaryMessenger: messenger
    )
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(FlutterMethodNotImplemented); return }
      switch call.method {
      case "requestPermission":
        self.handleRequestPermission(result: result)
      case "search":
        let query = (call.arguments as? [String: Any])?["query"] as? String ?? ""
        self.handleSearch(query: query, result: result)
      case "fetchAll":
        self.handleFetchAll(result: result)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    allChannels.append(channel)
  }

  private func handleRequestPermission(result: @escaping FlutterResult) {
    Task { @MainActor in
      let current = CNContactStore.authorizationStatus(for: .contacts)
      NSLog("[NightMail] CNContactStore status raw=%d", current.rawValue)

      switch current {
      case .authorized:
        result("granted")
        return
      case .denied:
        result("permanentlyDenied")
        return
      case .restricted:
        result("permanentlyDenied")
        return
      default:
        break
      }

      // Bring the app to the front so macOS can show the permission dialog.
      NSApp.activate(ignoringOtherApps: true)

      let store = CNContactStore()
      // The async/await form throws CNError.authorizationDenied on macOS 15 for notDetermined
      // apps, so this deliberately stays on the completion-handler overload. Calling it via a
      // non-async wrapper keeps the compiler from suggesting the (broken) async alternative,
      // since that warning only fires for calls made directly from async code.
      requestContactsAccess(store) { granted, error in
        DispatchQueue.main.async {
          let after = CNContactStore.authorizationStatus(for: .contacts)
          if let e = error as? NSError {
            NSLog("[NightMail] CNContactStore requestAccess error: domain=%@ code=%d desc=%@",
                  e.domain, e.code, e.localizedDescription)
          }
          NSLog("[NightMail] CNContactStore after requestAccess: granted=%d raw=%d",
                granted ? 1 : 0, after.rawValue)
          result(granted ? "granted" : "denied")
        }
      }
    }
  }

  private func requestContactsAccess(
    _ store: CNContactStore,
    completionHandler: @escaping (Bool, Error?) -> Void
  ) {
    store.requestAccess(for: .contacts, completionHandler: completionHandler)
  }

  // MARK: - Window utilities channel

  private func registerWindowUtilsChannel(
    messenger: FlutterBinaryMessenger,
    windowProvider: @escaping () -> NSWindow?
  ) {
    let channel = FlutterMethodChannel(
      name: "au.com.sharpblue.nightmail/window_utils",
      binaryMessenger: messenger
    )
    channel.setMethodCallHandler { call, result in
      if call.method == "getMyScreenInfo" {
        let screen = windowProvider()?.screen ?? NSScreen.screens.first
        let frame = screen?.visibleFrame ?? .zero
        guard !NSScreen.screens.isEmpty else { result(nil); return }
        let mainScreenHeight = NSScreen.screens[0].frame.height
        result([
          "x": frame.origin.x,
          "y": frame.origin.y,
          "width": frame.size.width,
          "height": frame.size.height,
          "mainScreenHeight": mainScreenHeight,
        ])
      } else if call.method == "getDoubleClickIntervalMs" {
        // The user's own setting (System Settings > Mouse), which Flutter's
        // 300 ms DoubleTapGestureRecognizer is shorter than by default.
        result(NSEvent.doubleClickInterval * 1000)
      } else {
        result(FlutterMethodNotImplemented)
      }
    }
    allChannels.append(channel)
  }

  // MARK: - Clipboard pictures (chat paste)

  /// `readImage`: the picture a paste would give, for the chat composer —
  /// Flutter's `Clipboard` reads text only — and `readHtml`, the HTML a
  /// copied list carries. Same channel and answer on
  /// Windows (`windows/runner/clipboard_image.cpp`) and Linux
  /// (`linux/runner/clipboard_image.cc`).
  private func registerClipboardChannel(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(
      name: "au.com.sharpblue.nightmail/clipboard",
      binaryMessenger: messenger
    )
    channel.setMethodCallHandler { call, result in
      if call.method == "readImage" {
        result(MainFlutterWindow.clipboardImage())
      } else if call.method == "readHtml" {
        // The HTML version of a copy (`readClipboardHtml`): a copied list
        // pastes one line per item, where its plain text has blank lines.
        result(NSPasteboard.general.string(forType: .html))
      } else if call.method == "writeImage" {
        // A chat picture's right-click Copy Image (`writeClipboardImage`).
        let args = call.arguments as? [String: Any]
        guard let data = (args?["bytes"] as? FlutterStandardTypedData)?.data
        else { result(false); return }
        result(MainFlutterWindow.writeClipboardImage(data))
      } else if call.method == "writeFiles" {
        // A chat file's right-click Copy (`writeClipboardFiles`): the file
        // itself, as Finder's Copy puts it.
        let args = call.arguments as? [String: Any]
        let urls = (args?["paths"] as? [String] ?? [])
          .map { URL(fileURLWithPath: $0) as NSURL }
        guard !urls.isEmpty else { result(false); return }
        NSPasteboard.general.clearContents()
        result(NSPasteboard.general.writeObjects(urls))
      } else {
        result(FlutterMethodNotImplemented)
      }
    }
    allChannels.append(channel)
  }

  /// [data] on the general pasteboard as PNG and TIFF (what other apps and
  /// `clipboardImage` read), plus the original GIF so a paste keeps it
  /// moving where the target takes GIFs. False when it is not a picture.
  private static func writeClipboardImage(_ data: Data) -> Bool {
    guard let rep = NSBitmapImageRep(data: data),
          let png = rep.representation(using: .png, properties: [:])
    else { return false }
    let item = NSPasteboardItem()
    item.setData(png, forType: .png)
    if let tiff = rep.tiffRepresentation { item.setData(tiff, forType: .tiff) }
    if data.starts(with: [0x47, 0x49, 0x46]) {  // "GIF"
      item.setData(data, forType: NSPasteboard.PasteboardType(UTType.gif.identifier))
    }
    let pb = NSPasteboard.general
    pb.clearContents()
    return pb.writeObjects([item])
  }

  /// Largest picture handed to a chat paste. Graph takes a whole request of
  /// 4 MB with the bytes as base64, so a bigger one is re-encoded as JPEG
  /// and, failing that, scaled down.
  private static let clipboardImageLimit = 2_800_000

  /// The picture on the general pasteboard as `{bytes, mimeType, name,
  /// width, height}`, or nil when a paste there is text: anything carrying
  /// a plain string (Word's copy also holds a PDF and PNG rendition of the
  /// text) pastes as text. A file copied in Finder pastes its contents when
  /// it is a picture, never its icon.
  private static func clipboardImage() -> [String: Any]? {
    let pb = NSPasteboard.general
    if let urls = pb.readObjects(forClasses: [NSURL.self],
                                 options: [.urlReadingFileURLsOnly: true]) as? [URL],
       let url = urls.first {
      guard urls.count == 1,
            let type = UTType(filenameExtension: url.pathExtension),
            type.conforms(to: .image),
            let data = try? Data(contentsOf: url),
            let rep = NSBitmapImageRep(data: data) else { return nil }
      let passThrough = type.conforms(to: .png) || type.conforms(to: .jpeg)
        || type.conforms(to: .gif)
      if passThrough && data.count <= clipboardImageLimit {
        return [
          "bytes": FlutterStandardTypedData(bytes: data),
          "mimeType": type.preferredMIMEType ?? "image/png",
          "name": url.lastPathComponent,
          "width": rep.pixelsWide,
          "height": rep.pixelsHigh,
        ]
      }
      return encoded(rep, name: url.deletingPathExtension().lastPathComponent)
    }
    if pb.string(forType: .string) != nil { return nil }
    guard let data = pb.data(forType: .png) ?? pb.data(forType: .tiff),
          let rep = NSBitmapImageRep(data: data) else { return nil }
    return encoded(rep, name: "image")
  }

  /// [rep] as PNG, or as JPEG — halved until it fits — when the PNG is over
  /// [clipboardImageLimit].
  private static func encoded(_ rep: NSBitmapImageRep, name: String) -> [String: Any]? {
    if let png = rep.representation(using: .png, properties: [:]),
       png.count <= clipboardImageLimit {
      return [
        "bytes": FlutterStandardTypedData(bytes: png),
        "mimeType": "image/png",
        "name": "\(name).png",
        "width": rep.pixelsWide,
        "height": rep.pixelsHigh,
      ]
    }
    var current = rep
    for _ in 0..<4 {
      if let jpeg = current.representation(
           using: .jpeg, properties: [.compressionFactor: 0.82]),
         jpeg.count <= clipboardImageLimit {
        return [
          "bytes": FlutterStandardTypedData(bytes: jpeg),
          "mimeType": "image/jpeg",
          "name": "\(name).jpg",
          "width": current.pixelsWide,
          "height": current.pixelsHigh,
        ]
      }
      guard let half = halved(current) else { return nil }
      current = half
    }
    return nil
  }

  private static func halved(_ rep: NSBitmapImageRep) -> NSBitmapImageRep? {
    let w = max(1, rep.pixelsWide / 2), h = max(1, rep.pixelsHigh / 2)
    guard let out = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
    else { return nil }
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: out)
    NSGraphicsContext.current?.imageInterpolation = .high
    rep.draw(in: NSRect(x: 0, y: 0, width: w, height: h))
    return out
  }

  // MARK: - Browser launcher (OAuth sign-in)

  /// Chrome, in the order we would rather have it. A machine with only a
  /// pre-release channel installed still gets Chrome rather than the default
  /// browser.
  private static let chromeBundleIdentifiers = [
    "com.google.Chrome",
    "com.google.Chrome.beta",
    "com.google.Chrome.dev",
    "com.google.Chrome.canary",
  ]

  /// Opens a sign-in URL in Chrome for `AuthBrowserLauncher`, and brings this
  /// app back to the front once the loopback redirect has landed.
  ///
  /// Deliberately NSWorkspace and not `open -a "Google Chrome"`: release builds
  /// run under the App Sandbox, which denies spawning a process but does permit
  /// LaunchServices. `openInChrome` answers `false` rather than erroring when
  /// Chrome is absent, and Dart falls back to the default browser.
  private func registerBrowserLauncherChannel(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(
      name: "au.com.sharpblue.nightmail/browser_launcher",
      binaryMessenger: messenger
    )
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "openInChrome":
        guard
          let args = call.arguments as? [String: Any],
          let urlString = args["url"] as? String,
          let url = URL(string: urlString)
        else {
          result(FlutterError(code: "bad_arguments", message: "A url is required", details: nil))
          return
        }
        let workspace = NSWorkspace.shared
        let chrome = MainFlutterWindow.chromeBundleIdentifiers
          .lazy
          .compactMap { workspace.urlForApplication(withBundleIdentifier: $0) }
          .first
        guard let chrome else {
          result(false)
          return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        workspace.open([url], withApplicationAt: chrome, configuration: configuration) { _, error in
          // FlutterResult must be answered on the platform thread.
          DispatchQueue.main.async { result(error == nil) }
        }
      case "activate":
        NSApp.activate(ignoringOtherApps: true)
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    allChannels.append(channel)
  }

  // MARK: - desktop_drop secondary window fix

  // MARK: - Secondary window teardown

  /// desktop_multi_window ends a secondary window's engine by letting the
  /// NSWindow deallocate: its `willCloseNotification` observer only drops the
  /// window from the plugin's registry. That never happened here. window_manager
  /// keeps a strong reference to the NSWindow from inside the engine's own plugin
  /// registry, so window -> contentViewController -> engine -> plugins -> window
  /// is a cycle, and every closed compose, email-view, event-edit and reminder
  /// window kept its engine, isolate and WKWebView alive and running: the compose
  /// window logged "ignored 3 close requests" after every close, because the
  /// engine it expected to die inside the wait was still there to print it, and
  /// FlutterWindow's "Child window deinit" never appeared.
  ///
  /// So the engine is shut down explicitly when its window closes, the channels
  /// this window registered on that messenger are forgotten (a broadcast to a
  /// dead engine only logs "Invalid engine handle"), and the controller is
  /// detached so the cycle can unwind.
  private func tearDownEngineWhenClosed(
    _ controller: FlutterViewController, channels: [FlutterMethodChannel]
  ) {
    guard let window = controller.view.window else { return }
    var token: NSObjectProtocol?
    token = NotificationCenter.default.addObserver(
      forName: NSWindow.willCloseNotification, object: window, queue: .main
    ) { [weak self, weak controller, weak window] _ in
      if let token { NotificationCenter.default.removeObserver(token) }
      // The notification fires from inside window_manager's `close` handler,
      // which still has to answer the Dart call that asked for the close, so the
      // engine must outlive the current turn of the run loop.
      DispatchQueue.main.async {
        controller?.engine.shutDownEngine()
        self?.forgetChannels(channels)
        // Dropping the controller is what frees the FlutterEngine object —
        // nothing else owns it (the engine's view-controller table is weak, and
        // plugin channels reach it through a relay whose parent is weak) — and
        // the compositor goes with it. But the engine's last frame may still be
        // queued: FlutterCompositor::Present hands FlutterSurfaceManager a block
        // that captures the compositor unretained, and frame pacing defers that
        // block by up to half a frame interval on the process-wide
        // FlutterRunLoop. Freeing the engine under it was a SIGSEGV in
        // `presenters_.find` on the main thread when a sub-window closed
        // (1.37.2, 2026-10-01). Nothing new can be queued once shutDownEngine
        // has joined the raster thread, so holding the shut-down shell for a
        // second is enough for that block to find it.
        let shell = controller
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.engineReleaseDelay) {
          window?.contentViewController = nil
          withExtendedLifetime(shell) {}
        }
      }
    }
  }

  /// How long a closed sub-window's shut-down engine is kept before it is
  /// released. The frame-present block it can still have queued fires within
  /// one frame interval; see `tearDownEngineWhenClosed`.
  private static let engineReleaseDelay: TimeInterval = 1

  private func forgetChannels(_ channels: [FlutterMethodChannel]) {
    let isGone = { (c: FlutterMethodChannel) in channels.contains { $0 === c } }
    allChannels.removeAll(where: isGone)
    calendarNotifyChannels.removeAll(where: isGone)
    draftsRefreshChannels.removeAll(where: isGone)
  }

  private func registerDesktopDrop(on viewController: FlutterViewController) {
    let channel = FlutterMethodChannel(
      name: "desktop_drop",
      binaryMessenger: viewController.engine.binaryMessenger
    )
    let overlay = SecondaryWindowDropOverlay(frame: viewController.view.bounds, channel: channel)
    overlay.autoresizingMask = [.width, .height]
    viewController.view.addSubview(overlay)
  }

  private func handleSearch(query: String, result: @escaping FlutterResult) {
    // Substring filter applied during enumeration, matching the Dart-side
    // fallback path. Only reached before the contact cache has been populated
    // or when compose has no account selected; the typeahead normally reads
    // the cache that fetchAll fills.
    let q = query.lowercased()
    enumerateContacts(result: result) { displayName, address in
      address.lowercased().contains(q) || displayName.lowercased().contains(q)
    }
  }

  /// Returns the whole address book for the daily contact-cache refresh, so
  /// the typeahead never has to walk CNContactStore on a keystroke.
  private func handleFetchAll(result: @escaping FlutterResult) {
    enumerateContacts(result: result) { _, _ in true }
  }

  /// Walks CNContactStore off the main thread, emitting one `(name, address)`
  /// entry per email address that passes `include`. Replies on the main
  /// thread, as FlutterResult requires.
  private func enumerateContacts(
    result: @escaping FlutterResult,
    include: @escaping (String, String) -> Bool
  ) {
    guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else {
      result([])
      return
    }
    DispatchQueue.global(qos: .userInitiated).async {
      let store = CNContactStore()
      let keysToFetch: [CNKeyDescriptor] = [
        CNContactGivenNameKey as CNKeyDescriptor,
        CNContactFamilyNameKey as CNKeyDescriptor,
        CNContactOrganizationNameKey as CNKeyDescriptor,
        CNContactEmailAddressesKey as CNKeyDescriptor,
      ]
      let fetchRequest = CNContactFetchRequest(keysToFetch: keysToFetch)
      var matches: [[String: String]] = []
      try? store.enumerateContacts(with: fetchRequest) { contact, _ in
        // Company entries in the address book have no given/family name, so
        // fall back to the organisation rather than showing a bare address.
        var displayName = [contact.givenName, contact.familyName]
          .filter { !$0.isEmpty }
          .joined(separator: " ")
        if displayName.isEmpty {
          displayName = contact.organizationName
        }
        for email in contact.emailAddresses {
          let address = email.value as String
          if include(displayName, address) {
            matches.append(["address": address, "name": displayName])
          }
        }
      }
      DispatchQueue.main.async {
        result(matches)
      }
    }
  }
}

// desktop_drop's DesktopDropPlugin.register(with:) always installs its drag overlay on
// app.mainFlutterWindow, so secondary desktop_multi_window windows never receive drop
// events.  This NSView replicates the plugin's DropTarget and is installed manually on
// each secondary FlutterViewController's view by registerDesktopDrop(on:).
private class SecondaryWindowDropOverlay: NSView {
  private let channel: FlutterMethodChannel

  private lazy var destinationURL: URL = {
    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("Drops")
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: nil)
    return url
  }()

  private lazy var workQueue: OperationQueue = {
    let q = OperationQueue()
    q.qualityOfService = .userInitiated
    return q
  }()

  init(frame: NSRect, channel: FlutterMethodChannel) {
    self.channel = channel
    super.init(frame: frame)
    registerForDraggedTypes(
      NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
      + [.fileURL]
    )
  }

  required init?(coder: NSCoder) { fatalError() }

  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    channel.invokeMethod("entered", arguments: flutterPoint(sender.draggingLocation))
    return .copy
  }

  override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
    channel.invokeMethod("updated", arguments: flutterPoint(sender.draggingLocation))
    return .copy
  }

  override func draggingExited(_ sender: NSDraggingInfo?) {
    channel.invokeMethod("exited", arguments: nil)
  }

  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    var urls = [String]()
    let searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
    let group = DispatchGroup()

    sender.enumerateDraggingItems(
      options: [], for: nil,
      classes: [NSFilePromiseReceiver.self, NSURL.self],
      searchOptions: searchOptions
    ) { item, _, _ in
      switch item.item {
      case let receiver as NSFilePromiseReceiver:
        group.enter()
        receiver.receivePromisedFiles(
          atDestination: self.destinationURL, options: [:],
          operationQueue: self.workQueue
        ) { fileURL, error in
          if error == nil { urls.append(fileURL.path) }
          group.leave()
        }
      case let url as URL:
        urls.append(url.path)
      default:
        break
      }
    }

    group.notify(queue: .main) {
      self.channel.invokeMethod("performOperation", arguments: urls)
    }
    return true
  }

  private func flutterPoint(_ location: NSPoint) -> [CGFloat] {
    [location.x, bounds.height - location.y]
  }
}
