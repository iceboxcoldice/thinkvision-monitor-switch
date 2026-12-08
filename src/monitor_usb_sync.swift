import Foundation
import IOKit
import IOKit.usb

// Target: Lenovo ThinkVision P32p-20 Internal Realtek USB Hub
let targetVendor = 0x0bda
let targetProduct = 0x5411

// Monitor Display Inputs
let macInput = 17       // HDMI (Mac Mini)
let windowsInput = 16   // USB-C (Windows Laptop)
let m1ddcPath = "/opt/homebrew/bin/m1ddc"

let logDateFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return formatter
}()

let ddcQueue = DispatchQueue(label: "com.hbl.monitor_usb_sync.ddc", qos: .userInitiated)
var switchGeneration: UInt64 = 0
let generationLock = NSLock()

func nextSwitchGeneration() -> UInt64 {
    generationLock.lock()
    defer { generationLock.unlock() }
    switchGeneration &+= 1
    return switchGeneration
}

func isCurrentGeneration(_ generation: UInt64) -> Bool {
    generationLock.lock()
    defer { generationLock.unlock() }
    return switchGeneration == generation
}

func logMessage(_ message: String) {
    let timestamp = logDateFormatter.string(from: Date())
    print("[\(timestamp)] \(message)")
    fflush(stdout)
}

/// Runs a subprocess synchronously with a timeout and returns its exit code, or nil on timeout/launch error.
func runProcess(executablePath: String, arguments: [String], timeoutSeconds: Int = 5) -> Int32? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executablePath)
    process.arguments = arguments

    do {
        try process.run()
        let deadline = DispatchTime.now() + .seconds(timeoutSeconds)
        let group = DispatchGroup()
        group.enter()
        process.terminationHandler = { _ in group.leave() }
        if group.wait(timeout: deadline) == .timedOut {
            process.terminate()
            logMessage("Warning: \(executablePath) timed out after \(timeoutSeconds)s")
            return nil
        }
        return process.terminationStatus
    } catch {
        logMessage("Error executing \(executablePath): \(error.localizedDescription)")
        return nil
    }
}

/// Asserts brief user activity so macOS exits DarkWake and brings the display online for DDC/CI.
func wakeDisplayIfNeeded() {
    _ = runProcess(executablePath: "/usr/bin/caffeinate", arguments: ["-u", "-t", "2"], timeoutSeconds: 3)
}

func switchDisplay(to input: Int, reason: String) {
    let generation = nextSwitchGeneration()
    logMessage("Trigger: \(reason) -> Switching display to input \(input)...")

    ddcQueue.async {
        guard isCurrentGeneration(generation) else { return }

        if input == macInput {
            wakeDisplayIfNeeded()
        }

        let maxAttempts = 6
        let retryDelaySeconds: TimeInterval = 1.5

        for attempt in 1...maxAttempts {
            guard isCurrentGeneration(generation) else {
                logMessage("Cancelled switch to input \(input) (superseded by newer USB event).")
                return
            }

            let status = runProcess(
                executablePath: m1ddcPath,
                arguments: ["set", "input", String(input)],
                timeoutSeconds: 5
            )

            if status == 0 {
                logMessage("Successfully switched display to input \(input)\(attempt > 1 ? " (attempt \(attempt))" : "").")
                return
            }

            if let status {
                logMessage("Warning: m1ddc exited with code \(status) (attempt \(attempt)/\(maxAttempts))")
            }

            if attempt < maxAttempts {
                // On first failure, also nudge display wake in case macOS was in DarkWake
                if attempt == 1 {
                    wakeDisplayIfNeeded()
                }
                Thread.sleep(forTimeInterval: retryDelaySeconds)
            }
        }

        logMessage("Error: Failed to switch display to input \(input) after \(maxAttempts) attempts.")
    }
}

func matchesTarget(device: io_service_t) -> Bool {
    guard let vendorRef = IORegistryEntryCreateCFProperty(device, "idVendor" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Int,
          let productRef = IORegistryEntryCreateCFProperty(device, "idProduct" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Int else {
        return false
    }
    return vendorRef == targetVendor && productRef == targetProduct
}

var initialScanComplete = false
var isCurrentlyAttached = false
var debounceWorkItem: DispatchWorkItem?

func handleStateChange(attached: Bool) {
    if !initialScanComplete {
        isCurrentlyAttached = attached
        logMessage("Initial state: Monitor USB Hub is \(attached ? "CONNECTED (Mac active)" : "DISCONNECTED (Windows active)")")
        return
    }
    
    guard attached != isCurrentlyAttached else { return }
    isCurrentlyAttached = attached
    
    debounceWorkItem?.cancel()
    let workItem = DispatchWorkItem {
        if attached {
            switchDisplay(to: macInput, reason: "Monitor USB switched back to Mac")
        } else {
            switchDisplay(to: windowsInput, reason: "Monitor USB switched to Windows laptop")
        }
    }
    debounceWorkItem = workItem
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: workItem)
}

let notifyPort = IONotificationPortCreate(kIOMainPortDefault)
let runLoopSource = IONotificationPortGetRunLoopSource(notifyPort).takeRetainedValue()
CFRunLoopAddSource(CFRunLoopGetCurrent(), runLoopSource, .defaultMode)

let matchedCallback: IOServiceMatchingCallback = { (refcon, iterator) in
    var found = false
    while case let device = IOIteratorNext(iterator), device != 0 {
        if matchesTarget(device: device) {
            found = true
        }
        IOObjectRelease(device)
    }
    if found {
        handleStateChange(attached: true)
    }
}

let terminatedCallback: IOServiceMatchingCallback = { (refcon, iterator) in
    var found = false
    while case let device = IOIteratorNext(iterator), device != 0 {
        if matchesTarget(device: device) {
            found = true
        }
        IOObjectRelease(device)
    }
    if found {
        handleStateChange(attached: false)
    }
}

var matchIterator: io_iterator_t = 0
var termIterator: io_iterator_t = 0

let matchDict = IOServiceMatching("IOUSBHostDevice") as NSMutableDictionary
matchDict["idVendor"] = targetVendor
matchDict["idProduct"] = targetProduct

IOServiceAddMatchingNotification(notifyPort, kIOMatchedNotification, matchDict, matchedCallback, nil, &matchIterator)
matchedCallback(nil, matchIterator)

let termDict = IOServiceMatching("IOUSBHostDevice") as NSMutableDictionary
termDict["idVendor"] = targetVendor
termDict["idProduct"] = targetProduct

IOServiceAddMatchingNotification(notifyPort, kIOTerminatedNotification, termDict, terminatedCallback, nil, &termIterator)
terminatedCallback(nil, termIterator)

// Mark initial scan complete after seeding current hardware state
initialScanComplete = true
logMessage("Monitor USB sync service initialized and actively watching for USB KVM events...")

RunLoop.main.run()
