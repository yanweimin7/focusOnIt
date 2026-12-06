import Cocoa
import FlutterMacOS

public class MonitoringPlugin: NSObject, FlutterPlugin {
    public static func register(with registrar: FlutterPluginRegistrar) {
        let instance = MonitoringPlugin()
        instance.setup(with: registrar)
        registrar.addMethodCallDelegate(instance, channel: instance.channel)
    }

    private var channel: FlutterMethodChannel!
    private var windowChannel: FlutterMethodChannel?
    private var eventSink: FlutterEventSink?

    private let monitor = AppMonitor()
    private let interceptor = FocusInterceptor()
    private let passwordGate = PasswordGate()
    private let biometric = BiometricAuth()
    private lazy var menuBar = MenuBarController(passwordGate: passwordGate, biometric: biometric)
    private var whitelist: Set<String> = []

    // MARK: - 看门狗

    /// 优雅退出请求可能被目标 App 吞掉（如 Chrome 拖拽 tab 时主线程处于
    /// 模态跟踪循环，不处理 quit Apple Event），激活通知也可能丢失。
    /// 定时轮询前台 App 兜底补杀；已杀过但进程仍存活的，宽限后升级强杀。
    private struct KillRecord {
        var date = Date()
        var forceAttempted = false
    }

    /// 宽限时间：优雅退出后的等待上限，超过即 SIGKILL
    private let killGraceSeconds: TimeInterval = 3
    private var watchdogTimer: Timer?
    private var killRecords: [pid_t: KillRecord] = [:]

    private func startWatchdog() {
        guard watchdogTimer == nil else { return }
        // .common 模式：即便主线程忙于界面交互也能照常触发
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.checkFrontmost()
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdogTimer = timer
    }

    private func stopWatchdog() {
        watchdogTimer?.invalidate()
        watchdogTimer = nil
        killRecords.removeAll()
    }

    private func checkFrontmost() {
        guard monitor.isRunning else { return }
        pruneKillRecords()
        guard
            let app = monitor.frontmostRunningApp(),
            interceptor.shouldIntercept(bundleId: app.bundleIdentifier ?? "")
        else { return }

        let pid = app.processIdentifier
        if var record = killRecords[pid] {
            // 已经发起过杀进程但进程还活着：宽限后升级强杀
            guard !record.forceAttempted,
                  Date().timeIntervalSince(record.date) > killGraceSeconds else { return }
            record.forceAttempted = true
            killRecords[pid] = record
            // 优雅退出可能刚刚生效，pid 已不存在就无需强杀（避免重复事件）
            guard let live = NSWorkspace.shared.runningApplications.first(
                where: { $0.processIdentifier == pid }
            ) else { return }
            interceptor.forceTerminate(live)
            return
        }
        // 通知丢失 / 监控开启前就处于前台等场景：按前台切换处理（完整拦截流程）
        handleActivated(app)
    }

    private func pruneKillRecords() {
        let alive = Set(
            NSWorkspace.shared.runningApplications.map(\.processIdentifier)
        )
        killRecords = killRecords.filter { alive.contains($0.key) }
    }

    private func setup(with registrar: FlutterPluginRegistrar) {
        let messenger = registrar.messenger

        channel = FlutterMethodChannel(
            name: "com.focusonit/monitoring",
            binaryMessenger: messenger
        )

        let eventChannel = FlutterEventChannel(
            name: "com.focusonit/monitoring/events",
            binaryMessenger: messenger
        )
        eventChannel.setStreamHandler(self)

        // 窗口 / 菜单栏控制（在插件 setup 时注册，messenger 必然可用）
        let window = FlutterMethodChannel(
            name: "com.focusonit/window",
            binaryMessenger: messenger
        )
        window.setMethodCallHandler { [weak self] call, result in
            guard let self else {
                result(FlutterMethodNotImplemented)
                return
            }
            switch call.method {
            case "collapseToMenuBar":
                self.menuBar.collapse()
                result(true)
            case "restoreFromMenuBar":
                self.menuBar.restore()
                result(true)
            case "isCollapsed":
                result(self.menuBar.isCollapsed())
            default:
                result(FlutterMethodNotImplemented)
            }
        }
        windowChannel = window

        // 原生 → 插件 → Flutter 事件链路
        monitor.onFrontmostChanged = { [weak self] app in
            self?.handleActivated(app)
        }
        interceptor.onEvent = { [weak self] event, data in
            self?.send(event: event, data: data)
        }
        interceptor.restore()
        whitelist = interceptor.allowedBundleIds
        menuBar.updateMonitoring(monitor.isRunning)
    }

    // MARK: - MethodChannel

    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "start":
            monitor.start()
            startWatchdog()
            menuBar.updateMonitoring(true)
            result(true)

        case "stop":
            monitor.stop()
            stopWatchdog()
            menuBar.updateMonitoring(false)
            result(true)

        case "isRunning":
            result(monitor.isRunning)

        case "getRunningApps":
            result(monitor.runningApps())

        case "getFrontmostApp":
            result(monitor.frontmostApp())

        case "setWhitelist":
            guard let ids = call.arguments as? [String] else {
                result(FlutterError(code: "bad_args", message: "expected [String]", details: nil))
                return
            }
            whitelist = Set(ids)
            interceptor.allowedBundleIds = whitelist
            result(true)

        case "getWhitelist":
            result(Array(interceptor.allowedBundleIds))

        case "activateApp":
            guard let bid = call.arguments as? String else {
                result(false)
                return
            }
            result(activate(bundleId: bid))

        case "hideApp":
            guard let bid = call.arguments as? String else {
                result(false)
                return
            }
            guard let app = monitor.runningApp(bundleId: bid) else {
                result(false)
                return
            }
            result(app.hide())

        case "terminateApp":
            guard let bid = call.arguments as? String else {
                result(false)
                return
            }
            interceptor.terminate(bid)
            result(true)

        case "getPasswordStatus":
            result(passwordGate.isSet)

        case "setPassword":
            guard let pwd = call.arguments as? String, !pwd.isEmpty else {
                result(FlutterError(code: "bad_args", message: "expected non-empty String", details: nil))
                return
            }
            passwordGate.set(pwd)
            result(true)

        case "verifyPassword":
            guard let pwd = call.arguments as? String else {
                result(false)
                return
            }
            result(passwordGate.verify(pwd))

        case "getBiometricStatus":
            result(biometric.status)

        case "authenticateBiometric":
            let raw = (call.arguments as? String) ?? ""
            let reason = raw.isEmpty ? "验证指纹以解锁 FocusOnIt" : raw
            biometric.authenticate(reason: reason) { ok, code in
                result(["ok": ok, "code": code])
            }

        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private func activate(bundleId: String) -> Bool {
        if bundleId.isEmpty || bundleId == Bundle.main.bundleIdentifier {
            NSApp.activate(ignoringOtherApps: true)
            NSApp.windows.first?.makeKeyAndOrderFront(nil)
            return true
        }
        guard let app = monitor.runningApp(bundleId: bundleId) else { return false }
        return app.activate(options: [.activateAllWindows])
    }

    // MARK: - 前台切换处理

    private func handleActivated(_ app: NSRunningApplication) {
        let info = MonitoredApp(
            runningApp: app,
            iconPNG: monitor.iconPNG(for: app)
        ).json

        if interceptor.shouldIntercept(bundleId: info["bundleId"] as? String ?? "") {
            // 记录本次杀进程，供看门狗宽限后升级强杀
            killRecords[app.processIdentifier] = KillRecord()
            // 触发拦截（拦截即杀，无宽限期）
            interceptor.runInterception(app)
        } else {
            // 白名单 / 自身：仅广播激活事件
            send(event: "appActivated", data: info)
        }
    }

    // MARK: - EventChannel

    private func send(event: String, data: [String: Any]) {
        eventSink?(["event": event, "data": data])
    }
}

// MARK: - FlutterStreamHandler

extension MonitoringPlugin: FlutterStreamHandler {
    public func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        eventSink = events
        return nil
    }

    public func onCancel(withArguments arguments: Any?) -> FlutterError? {
        eventSink = nil
        return nil
    }
}