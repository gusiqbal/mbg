import Foundation
import IOKit

/// What the whole Mac has used since it started, as the system counts it.
struct Counters {
    var at = Date()
    var user: UInt32 = 0, system: UInt32 = 0, idle: UInt32 = 0   // CPU ticks; these wrap around
    var read = 0, written = 0
    var net: [String: (received: UInt32, sent: UInt32)] = [:]    // per interface; these wrap around too
    var gpu = 0.0, gpuBytes = 0                                  // in use now, not a count
    var memory = Memory()

    struct Memory { var used = 0, compressed = 0, wired = 0, cached = 0 }   // bytes

    static func now() -> Counters {
        var c = Counters()
        c.readCPU(); c.readMemory(); c.readNetwork()
        // ponytail: only the disk with the most reads, the one macOS runs from; mounted disk images would count twice
        let disks = registry("IOBlockStorageDriver", "Statistics").map { ($0["Bytes (Read)"] as? Int ?? 0, $0["Bytes (Write)"] as? Int ?? 0) }
        (c.read, c.written) = disks.max { $0.0 < $1.0 } ?? (0, 0)
        for gpu in registry("IOAccelerator", "PerformanceStatistics") {
            c.gpu = max(c.gpu, Double(gpu["Device Utilization %"] as? Int ?? 0) / 100)
            c.gpuBytes += gpu["In use system memory"] as? Int ?? 0
        }
        return c
    }

    private static func registry(_ service: String, _ key: String) -> [[String: Any]] {
        var found: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(service), &found) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(found) }
        var all: [[String: Any]] = []
        while case let entry = IOIteratorNext(found), entry != 0 {
            defer { IOObjectRelease(entry) }
            if let v = IORegistryEntryCreateCFProperty(entry, key as CFString, nil, 0)?.takeRetainedValue() as? [String: Any] { all.append(v) }
        }
        return all
    }

    /// Fills a plain C struct from one of the host_statistics calls.
    private static func host<T>(_ value: T, _ call: (host_t, host_info64_t, UnsafeMutablePointer<mach_msg_type_number_t>) -> kern_return_t) -> T? {
        var value = value, count = mach_msg_type_number_t(MemoryLayout<T>.size / MemoryLayout<integer_t>.size)
        let port = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, port) }
        let r = withUnsafeMutablePointer(to: &value) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { call(port, $0, &count) }
        }
        return r == KERN_SUCCESS ? value : nil
    }

    private mutating func readCPU() {
        guard let t = Self.host(host_cpu_load_info(), { host_statistics($0, HOST_CPU_LOAD_INFO, $1, $2) })?.cpu_ticks else { return }
        (user, system, idle) = (t.0 &+ t.3, t.1, t.2)   // user + nice
    }

    /// "Used" is what Activity Monitor calls memory used: apps, wired and compressed.
    private mutating func readMemory() {
        guard let v = Self.host(vm_statistics64(), { host_statistics64($0, HOST_VM_INFO64, $1, $2) }) else { return }
        let page = Int(vm_kernel_page_size)
        let wired = Int(v.wire_count) * page, compressed = Int(v.compressor_page_count) * page
        let apps = (Int(v.internal_page_count) - Int(v.purgeable_count)) * page
        memory = Memory(used: apps + wired + compressed, compressed: compressed, wired: wired, cached: (Int(v.external_page_count) + Int(v.purgeable_count)) * page)
    }

    private mutating func readNetwork() {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return }
        defer { freeifaddrs(list) }
        for i in sequence(first: list, next: { $0?.pointee.ifa_next }).compactMap({ $0?.pointee }) {
            let name = String(cString: i.ifa_name)
            // en: Wi-Fi and cables. A VPN's traffic goes through one of these as well.
            guard name.hasPrefix("en"), i.ifa_addr?.pointee.sa_family == UInt8(AF_LINK), let data = i.ifa_data?.assumingMemoryBound(to: if_data.self).pointee else { continue }
            net[name] = (data.ifi_ibytes, data.ifi_obytes)
        }
    }
}

/// One second of the whole Mac. Shares are 0 to 1, rates are bytes a second.
struct Sample {
    var user = 0.0, system = 0.0, read = 0.0, written = 0.0, received = 0.0, sent = 0.0, gpu = 0.0, gpuBytes = 0
    var readTotal = 0, writtenTotal = 0   // since the Mac started
    var memory = Counters.Memory()
    var cpu: Double { user + system }

    init(_ a: Counters, _ b: Counters) {
        let secs = max(0.001, b.at.timeIntervalSince(a.at))
        let user = Double(b.user &- a.user), system = Double(b.system &- a.system), idle = Double(b.idle &- a.idle)
        let ticks = max(1, user + system + idle)
        self.user = user / ticks; self.system = system / ticks
        read = Double(max(0, b.read - a.read)) / secs
        written = Double(max(0, b.written - a.written)) / secs
        for (name, now) in b.net {
            guard let before = a.net[name] else { continue }
            received += Double(now.received &- before.received) / secs
            sent += Double(now.sent &- before.sent) / secs
        }
        gpu = b.gpu; gpuBytes = b.gpuBytes; memory = b.memory; readTotal = b.read; writtenTotal = b.written
    }
}

/// The last minute of the whole Mac, for the Activity tab. Kept apart from Model so that
/// a new sample every second redraws only the views that show one.
@MainActor final class Metrics: ObservableObject {
    static let seconds = 60
    @Published var history: [Sample] = []   // newest last

    let ram = Int(ProcessInfo.processInfo.physicalMemory)
    let cores = ProcessInfo.processInfo.processorCount
    let chip = sysctlString("machdep.cpu.brand_string")
    /// "8 performance, 4 efficiency", or just the number on a Mac with one kind.
    let coreKinds: String = {
        let n = (0..<max(1, sysctlInt("hw.nperflevels"))).map { (sysctlInt("hw.perflevel\($0).physicalcpu"), sysctlString("hw.perflevel\($0).name").lowercased()) }
        return n.count > 1 ? n.map { "\($0.0) \($0.1)" }.joined(separator: ", ") : String(ProcessInfo.processInfo.processorCount)
    }()
    let started = Date(timeIntervalSince1970: Double(sysctlInt("kern.boottime")))   // the struct starts with the seconds

    /// Reads a sample every second until its task is cancelled.
    func run() async {
        history = []
        var last = Counters.now()
        while (try? await Task.sleep(nanoseconds: 1_000_000_000)) != nil {
            let now = Counters.now()
            history = (history + [Sample(last, now)]).suffix(Self.seconds)
            last = now
        }
    }
}

private func sysctlString(_ name: String) -> String {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "" }
    var bytes = [CChar](repeating: 0, count: size)
    return sysctlbyname(name, &bytes, &size, nil, 0) == 0 ? String(cString: bytes) : ""
}

/// The first number in a sysctl value, whether it is 4 or 8 bytes or the start of a struct.
private func sysctlInt(_ name: String) -> Int {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return 0 }
    var bytes = [UInt8](repeating: 0, count: max(size, 8))
    guard sysctlbyname(name, &bytes, &size, nil, 0) == 0 else { return 0 }
    return Int(bytes.withUnsafeBytes { $0.loadUnaligned(as: Int64.self) })
}
