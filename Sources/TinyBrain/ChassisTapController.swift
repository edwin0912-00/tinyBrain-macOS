import AppKit
import CoreFoundation
import IOKit
import IOKit.hid
import TinyBrainCore

@MainActor final class ChassisTapController: ObservableObject {
    @Published private(set) var enabled = false
    @Published private(set) var requestedEnabled:Bool
    @Published private(set) var status = "Вимкнено"
    @Published private(set) var signal = 0.0
    @Published private(set) var reportCount = 0
    @Published private(set) var lastTap: Date?
    @Published var requiredTaps: Int {
        didSet {
            preferences.set(requiredTaps == 1 ? 1 : 2, forKey: "chassisTap.requiredTaps")
            resetDetector()
        }
    }
    @Published var sensitivity: Double {
        didSet {
            preferences.set(min(1, max(0, sensitivity)), forKey: "chassisTap.sensitivity")
            resetDetector()
        }
    }
    var onTrigger: (() -> Void)?
    var thresholdG: Double { 0.45 - 0.39 * min(1, max(0, sensitivity)) }

    private let preferences: UserDefaults
    private var detector: ChassisTapDetector
    private var driver: io_service_t = 0
    private var device: IOHIDDevice?
    private var reportBuffer: UnsafeMutablePointer<UInt8>?
    private var originalInterval: Int32 = 0
    private var originalReporting: Int32 = 0
    private var originalPower: Int32 = 0
    private var timer: Timer?
    private var startedAt = 0.0
    private var lastReportAt: TimeInterval?
    private var lastPublishedAt = 0.0
    private var peakSincePublish = 0.0
    private var receivedReports = 0
    private var terminationObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?

    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
        requestedEnabled=preferences.bool(forKey:"chassisTap.enabled")
        let taps = preferences.integer(forKey: "chassisTap.requiredTaps") == 1 ? 1 : 2
        let sensitivity = min(1, max(0, preferences.object(forKey: "chassisTap.sensitivity") as? Double ?? 0.75))
        self.requiredTaps = taps
        self.sensitivity = sensitivity
        self.detector = ChassisTapDetector(requiredTaps: taps, thresholdG: 0.45 - 0.39 * sensitivity)
        terminationObserver = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop(reason: "Mac засинає. Увімкніть після пробудження.") }
        }
    }

    func setEnabled(_ wanted: Bool) {
        requestedEnabled=wanted
        preferences.set(wanted,forKey:"chassisTap.enabled")
        if wanted { start() } else { stop() }
    }

    func resumeIfRequested(permissionGranted:Bool) {
        guard requestedEnabled, !enabled else { return }
        guard permissionGranted else {
            status="Тап увімкнено в налаштуваннях, але потрібні Accessibility і запис екрана."
            return
        }
        start()
    }

    private func resetDetector() {
        detector = ChassisTapDetector(requiredTaps: requiredTaps, thresholdG: thresholdG)
        signal = 0
    }

    private func start() {
        guard !enabled else { return }
        guard let driver = matchingService("AppleSPUHIDDriver") else {
            status = "Акселерометр Apple Silicon недоступний на цьому Mac."
            return
        }
        self.driver = driver
        guard let service = matchingService("AppleSPUHIDDevice") else {
            status = "Пристрій акселерометра недоступний."
            releaseDriver()
            return
        }
        defer { IOObjectRelease(service) }
        originalInterval = Int32(property(driver, "ReportInterval") ?? 0)
        originalReporting = Int32(property(driver, "SensorPropertyReportingState") ?? 0)
        originalPower = Int32(property(driver, "SensorPropertyPowerState") ?? 0)

        guard let hid = IOHIDDeviceCreate(kCFAllocatorDefault, service), IOHIDDeviceOpen(hid, 0) == KERN_SUCCESS else {
            status = "Не вдалося відкрити акселерометр без адміністратора."
            releaseDriver()
            return
        }
        device = hid
        reportBuffer = .allocate(capacity: 4096)
        reportBuffer?.initialize(repeating: 0, count: 4096)
        guard let reportBuffer else { stop(reason: "Немає буфера датчика."); return }
        IOHIDDeviceRegisterInputReportWithTimeStampCallback(hid, reportBuffer, 4096, { context, result, _, _, _, bytes, length, _ in
            guard let context, result == KERN_SUCCESS, length == 22 else { return }
            MainActor.assumeIsolated {
                Unmanaged<ChassisTapController>.fromOpaque(context).takeUnretainedValue().handleReport(bytes)
            }
        }, Unmanaged.passUnretained(self).toOpaque())
        IOHIDDeviceScheduleWithRunLoop(hid, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)

        let reporting = set(driver, "SensorPropertyReportingState", 1)
        let power = set(driver, "SensorPropertyPowerState", 1)
        let interval = set(driver, "ReportInterval", 1000)
        guard reporting == KERN_SUCCESS, power == KERN_SUCCESS, interval == KERN_SUCCESS else {
            stop(reason: "Датчик не вдалося активувати: \(reporting), \(power), \(interval).")
            return
        }
        resetDetector()
        enabled = true
        startedAt = ProcessInfo.processInfo.systemUptime
        peakSincePublish = 0
        receivedReports = 0
        reportCount = 0
        lastReportAt = nil
        status = "Слухаю \(requiredTaps == 1 ? "один" : "два") тапи по корпусу"
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        self.timer=timer
        RunLoop.main.add(timer,forMode:.common)
    }

    func stop(reason: String = "Вимкнено") {
        timer?.invalidate()
        timer = nil
        if let device {
            IOHIDDeviceUnscheduleFromRunLoop(device, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            IOHIDDeviceClose(device, 0)
            self.device = nil
        }
        if let reportBuffer {
            reportBuffer.deinitialize(count: 4096)
            reportBuffer.deallocate()
            self.reportBuffer = nil
        }
        if driver != 0 {
            // AppleSPU accepts these writes without reflecting effective values in IORegistry.
            _ = set(driver, "SensorPropertyReportingState", originalReporting)
            _ = set(driver, "SensorPropertyPowerState", originalPower)
            _ = set(driver, "ReportInterval", originalInterval)
            releaseDriver()
        }
        enabled = false
        signal = 0
        status = reason
        lastReportAt = nil
    }

    private func releaseDriver() {
        if driver != 0 { IOObjectRelease(driver); driver = 0 }
    }

    private func handleReport(_ bytes: UnsafeMutablePointer<UInt8>) {
        let time = ProcessInfo.processInfo.systemUptime
        lastReportAt = time
        receivedReports += 1
        func coordinate(_ offset: Int) -> Double {
            let raw = UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
            return Double(Int32(bitPattern: raw)) / 65536
        }
        if detector.sample(x: coordinate(6), y: coordinate(10), z: coordinate(14), at: time) { trigger() }
        peakSincePublish = max(peakSincePublish, detector.lastImpulseG)
        if time - lastPublishedAt >= 0.08 {
            signal = max(signal * 0.80, min(1, peakSincePublish / thresholdG))
            reportCount = receivedReports
            peakSincePublish = 0
            lastPublishedAt = time
        }
    }

    private func tick() {
        let time = ProcessInfo.processInfo.systemUptime
        if let lastReportAt, time - lastReportAt > 1.2 { stop(reason: "Потік датчика перервався."); return }
        if lastReportAt == nil, time - startedAt > 2.0 { stop(reason: "Датчик відкрився, але не надсилає даних."); return }
        if detector.advance(to: time) { trigger() }
    }

    private func trigger() {
        lastTap = Date()
        status = "Тап розпізнано · знімаю активне вікно"
        onTrigger?()
    }

    private func matchingService(_ name: String) -> io_service_t? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(name), &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            if property(service, "PrimaryUsagePage") == 0xFF00 && property(service, "PrimaryUsage") == 3 { return service }
            IOObjectRelease(service)
        }
        return nil
    }

    private func property(_ service: io_service_t, _ key: String) -> Int? {
        guard let value = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else { return nil }
        return (value as? NSNumber)?.intValue
    }

    private func set(_ service: io_service_t, _ key: String, _ value: Int32) -> kern_return_t {
        var number = value
        return IORegistryEntrySetCFProperty(service, key as CFString, CFNumberCreate(kCFAllocatorDefault, .sInt32Type, &number)!)
    }
}
