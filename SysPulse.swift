// SysPulse — 原生 macOS 桌面层实时系统监控组件
// 固定在壁纸之上、所有窗口之下；默认每秒采样；自动跟随系统浅色/深色。
// 数据全部直接读系统接口（mach / sysctl / IOKit / SMC / IOReport / CoreWLAN），不需要管理员权限。
import SwiftUI
import AppKit
import IOKit
import IOKit.ps
import CoreWLAN
import SystemConfiguration
import Darwin

// MARK: - 数据模型

struct WiFiLink {
    var generation: String  // "Wi-Fi 6"
    var standard: String    // "802.11ax"
    var band: String        // "2.4 GHz"
    var channel: Int
    var width: Int          // MHz，0 = 未知
    var rate: Double        // 协商发送速率 Mbps
    var rssi: Int
    var noise: Int
    var mcs: Int?
    var streams: Int?
}

struct Power {
    var percent: Int?           // nil = 没有电池
    var charging = false
    var onAC = false
    var minutesLeft: Int?       // 放电时到空、充电时到满
    var batteryWatts: Double?   // 正 = 充电，负 = 放电
    var systemWatts: Double?
    var inputWatts: Double?     // 适配器实际输入
    var adapterWatts: Int?      // 适配器额定
    var volts: Double?
    var amps: Double?
    var temperature: Double?
    var health: Int?
    var cycles: Int?
}

struct Proc: Identifiable {
    var pid: Int32
    var cpu: Double
    var memory: UInt64
    var name: String
    var id: Int32 { pid }
}

struct Snapshot {
    var time = Date()
    var cpuUser = 0.0, cpuSys = 0.0
    var cores: [Double] = []
    var eMHz: Double?, pMHz: Double?
    var cpuTemp: Double?, gpuTemp: Double?
    var load = [0.0, 0.0, 0.0]
    var uptime: TimeInterval = 0
    var thermal = ProcessInfo.ThermalState.nominal
    var gpu: Double?, gpuMHz: Double?, gpuWatts: Double?
    var gpuMem: UInt64 = 0
    var memTotal: UInt64 = 1, memUsed: UInt64 = 0, memApp: UInt64 = 0, memWired: UInt64 = 0, memCompressed: UInt64 = 0, memCached: UInt64 = 0
    var swap: UInt64 = 0
    var pressure = 1            // 1 正常 / 2 偏高 / 4 紧张
    var diskAvail: Int64 = 0, diskTotal: Int64 = 1
    var diskRead = 0.0, diskWrite = 0.0
    var down = 0.0, up = 0.0
    var interface: String?, ip: String?, router: String?
    var linkMbps: Double?       // 仅当主网络不是 Wi-Fi 时
    var wifi: WiFiLink?
    var power = Power()
    var processes: [Proc] = []

    var cpu: Double { cpuUser + cpuSys }
    var memPct: Double { Double(memUsed) / Double(max(memTotal, 1)) * 100 }
    var diskPct: Double { (1 - Double(diskAvail) / Double(max(diskTotal, 1))) * 100 }
}

// MARK: - SMC 传感器（功耗、温度；只读）

final class SMC {
    private var conn: io_connect_t = 0
    private var cache: [UInt32: (size: UInt32, type: UInt32)] = [:]

    init?() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard IOServiceOpen(service, mach_task_self_, 0, &conn) == KERN_SUCCESS else { return nil }
    }

    static func code(_ s: String) -> UInt32 { s.utf8.reduce(0) { $0 << 8 | UInt32($1) } }

    /// 按真实硬件判断（Intel 版在 Rosetta 下运行时，硬件仍是 Apple 芯片）
    static let appleSilicon: Bool = {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("hw.optional.arm64", &value, &size, nil, 0) == 0 && value == 1
    }()

    // 请求与应答都是 80 字节：key@0, dataSize@28, dataType@32, result@40, 命令@42, 序号@44, 数据@48
    private func call(_ key: UInt32, command: UInt8, size: UInt32 = 0, index: UInt32 = 0) -> [UInt8]? {
        var input = [UInt8](repeating: 0, count: 80)
        var output = input
        var outSize = 80
        for i in 0..<4 {
            input[i] = UInt8(truncatingIfNeeded: key >> (8 * i))
            input[28 + i] = UInt8(truncatingIfNeeded: size >> (8 * i))
            input[44 + i] = UInt8(truncatingIfNeeded: index >> (8 * i))
        }
        input[42] = command
        guard IOConnectCallStructMethod(conn, 2, &input, 80, &output, &outSize) == KERN_SUCCESS, output[40] == 0 else { return nil }
        return output
    }

    private static func word(_ a: [UInt8], _ offset: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { $0 | UInt32(a[offset + $1]) << (8 * $1) }
    }

    private func raw(_ key: UInt32) -> (type: UInt32, data: [UInt8])? {
        if cache[key] == nil {
            guard let o = call(key, command: 9) else { return nil }
            cache[key] = (SMC.word(o, 28), SMC.word(o, 32))
        }
        guard let k = cache[key], k.size > 0, k.size <= 32, let o = call(key, command: 5, size: k.size) else { return nil }
        return (k.type, Array(o[48..<48 + Int(k.size)]))
    }

    /// 浮点与整数键。整数在 Apple 芯片上按小端存放，在 Intel 上按大端
    func number(_ key: UInt32) -> Double? {
        guard let r = raw(key), r.data.count <= 8 else { return nil }
        let bits = r.data.count * 8
        let highFirst = SMC.appleSilicon ? Array(r.data.reversed()) : r.data
        let v = highFirst.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        switch r.type {
        case SMC.code("flt "): // 两种机型都是小端
            return bits == 32 ? Double(Float(bitPattern: r.data.reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) })) : nil
        case SMC.code("sp78"): // Intel 的温度：有符号定点数
            return bits == 16 ? Double(Int16(bitPattern: UInt16(r.data[0]) << 8 | UInt16(r.data[1]))) / 256 : nil
        case SMC.code("ui8 "), SMC.code("ui16"), SMC.code("ui32"): return Double(v)
        case SMC.code("si8 "), SMC.code("si16"), SMC.code("si32"): return Double(Int64(bitPattern: v << (64 - bits)) >> (64 - bits))
        default: return nil
        }
    }
    func number(_ key: String) -> Double? { number(SMC.code(key)) }

    /// 枚举名字以两个指定字符开头的键（只在启动时做一次）
    func keys(prefixes: [String]) -> [UInt32] {
        guard let r = raw(SMC.code("#KEY")) else { return [] }
        let total = r.data.reduce(UInt32(0)) { $0 << 8 | UInt32($1) } // 计数键是大端
        let wanted = prefixes.map { SMC.code($0) }
        return (0..<total).compactMap { i in
            guard let o = call(0, command: 8, index: i) else { return nil }
            let k = SMC.word(o, 0)
            return wanted.contains(k >> 16) ? k : nil
        }
    }
}

// MARK: - IOReport（系统私有库，免 root）：GPU 功耗与 CPU/GPU 实际频率

final class ChipReport {
    private typealias CopyFn = @convention(c) (CFString?, CFString?, UInt64, UInt64, UInt64) -> Unmanaged<CFMutableDictionary>?
    private typealias MergeFn = @convention(c) (CFMutableDictionary, CFMutableDictionary, CFTypeRef?) -> Void
    private typealias SubscribeFn = @convention(c) (UnsafeMutableRawPointer?, CFMutableDictionary, UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>, UInt64, CFTypeRef?) -> Unmanaged<AnyObject>?
    private typealias SampleFn = @convention(c) (AnyObject, CFMutableDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    private typealias DeltaFn = @convention(c) (CFDictionary, CFDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    private typealias StringFn = @convention(c) (CFDictionary) -> Unmanaged<CFString>?
    private typealias IntegerFn = @convention(c) (CFDictionary, Int32) -> Int64
    private typealias CountFn = @convention(c) (CFDictionary) -> Int32
    private typealias NameFn = @convention(c) (CFDictionary, Int32) -> Unmanaged<CFString>?

    struct Reading { var gpuWatts: Double?; var eMHz: Double?; var pMHz: Double?; var gpuMHz: Double? }

    private var subscription: AnyObject
    private var channels: CFMutableDictionary
    private let createSamples: SampleFn
    private let createDelta: DeltaFn
    private let group: StringFn, name: StringFn, unit: StringFn
    private let integer: IntegerFn, residency: IntegerFn
    private let stateCount: CountFn
    private let stateName: NameFn
    private let eTable = ChipReport.frequencies("voltage-states1-sram")
    private let pTable = ChipReport.frequencies("voltage-states5-sram")
    private let gTable = ChipReport.frequencies("voltage-states9")
    private var previous: (sample: CFDictionary, time: Date)?

    init?() {
        guard let lib = dlopen("/usr/lib/libIOReport.dylib", RTLD_NOW) else { return nil }
        func load<T>(_ symbol: String) -> T? { dlsym(lib, symbol).map { unsafeBitCast($0, to: T.self) } }
        guard let copy: CopyFn = load("IOReportCopyChannelsInGroup"),
              let merge: MergeFn = load("IOReportMergeChannels"),
              let subscribe: SubscribeFn = load("IOReportCreateSubscription"),
              let samples: SampleFn = load("IOReportCreateSamples"),
              let delta: DeltaFn = load("IOReportCreateSamplesDelta"),
              let group: StringFn = load("IOReportChannelGetGroup"),
              let name: StringFn = load("IOReportChannelGetChannelName"),
              let unit: StringFn = load("IOReportChannelGetUnitLabel"),
              let integer: IntegerFn = load("IOReportSimpleGetIntegerValue"),
              let residency: IntegerFn = load("IOReportStateGetResidency"),
              let stateCount: CountFn = load("IOReportStateGetCount"),
              let stateName: NameFn = load("IOReportStateGetNameForIndex"),
              let wanted = copy("Energy Model" as CFString, nil, 0, 0, 0)?.takeRetainedValue() else { return nil }
        for (g, sub) in [("CPU Stats", "CPU Core Performance States"), ("GPU Stats", "GPU Performance States")] {
            if let c = copy(g as CFString, sub as CFString, 0, 0, 0)?.takeRetainedValue() { merge(wanted, c, nil) }
        }
        var subscribed: Unmanaged<CFMutableDictionary>?
        guard let s = subscribe(nil, wanted, &subscribed, 0, nil)?.takeRetainedValue(),
              let ch = subscribed?.takeRetainedValue() else { return nil }
        subscription = s
        channels = ch
        createSamples = samples
        createDelta = delta
        self.group = group; self.name = name; self.unit = unit
        self.integer = integer; self.residency = residency
        self.stateCount = stateCount; self.stateName = stateName
    }

    /// pmgr 节点里的电压-频率表（每项 8 字节：频率, 电压），返回 MHz
    private static func frequencies(_ key: String) -> [Double] {
        let pmgr = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceNameMatching("pmgr"))
        guard pmgr != 0 else { return [] }
        defer { IOObjectRelease(pmgr) }
        guard let data = IORegistryEntryCreateCFProperty(pmgr, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Data else { return [] }
        let bytes = [UInt8](data)
        return stride(from: 0, to: bytes.count - 7, by: 8).compactMap { o in
            let f = (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[o + $1]) << (8 * $1) }
            guard f > 0 else { return nil }
            return f > 100_000_000 ? Double(f) / 1_000_000 : Double(f) / 1000 // Hz 或 kHz
        }
    }

    func sample() -> Reading {
        var out = Reading()
        guard let current = createSamples(subscription, channels, nil)?.takeRetainedValue() else { return out }
        let now = Date()
        defer { previous = (current, now) }
        guard let p = previous, now.timeIntervalSince(p.time) > 0,
              let delta = createDelta(p.sample, current, nil)?.takeRetainedValue(),
              let value = (delta as NSDictionary)["IOReportChannels"] else { return out }
        let dt = now.timeIntervalSince(p.time)
        let list = value as! CFArray
        var weighted = [0.0, 0.0, 0.0], active = [0.0, 0.0, 0.0] // E, P, GPU

        for i in 0..<CFArrayGetCount(list) {
            let ch = unsafeBitCast(CFArrayGetValueAtIndex(list, i), to: CFDictionary.self)
            let g = group(ch)?.takeUnretainedValue() as String? ?? ""
            let n = name(ch)?.takeUnretainedValue() as String? ?? ""
            if g == "Energy Model" {
                guard n == "GPU Energy" else { continue }
                let u = unit(ch)?.takeUnretainedValue() as String? ?? ""
                let scale = u == "nJ" ? 1e-9 : u == "uJ" ? 1e-6 : 1e-3
                out.gpuWatts = Double(integer(ch, 0)) * scale / dt
                continue
            }
            let cluster = g == "GPU Stats" ? 2 : n.hasPrefix("E") ? 0 : 1
            if cluster == 2 && n != "GPUPH" { continue }
            let table = [eTable, pTable, gTable][cluster]
            var index = 0
            for k in 0..<stateCount(ch) {
                let state = stateName(ch, k)?.takeUnretainedValue() as String? ?? ""
                if state == "IDLE" || state == "DOWN" || state == "OFF" { continue }
                if index < table.count {
                    let r = Double(residency(ch, k))
                    weighted[cluster] += r * table[index]
                    active[cluster] += r
                }
                index += 1
            }
        }
        out.eMHz = active[0] > 0 ? weighted[0] / active[0] : nil
        out.pMHz = active[1] > 0 ? weighted[1] / active[1] : nil
        out.gpuMHz = active[2] > 0 ? weighted[2] / active[2] : nil
        return out
    }
}

// MARK: - 采样器（只在后台队列上使用）

final class Sampler {
    let coreKinds: [String]     // 每个逻辑核："E" 能效核 / "P" 性能核 / "C" 不区分（Intel）
    var health: Int?
    var wantsProcesses = true

    private let smc: SMC?
    private let chip = ChipReport()
    private let cpuTempKeys: [UInt32]
    private let gpuTempKeys: [UInt32]
    private let wifi = CWWiFiClient.shared().interface()
    private let store = SCDynamicStoreCreate(nil, "SysPulse" as CFString, nil, nil)

    private var prevTime: Date?
    private var prevCores: [[UInt32]] = []
    private var prevNet: [String: (UInt32, UInt32)] = [:]
    private var prevDisk: (read: UInt64, write: UInt64)?
    private var capacity: (avail: Int64, total: Int64) = (0, 1)
    private var capacityAt = Date.distantPast
    private var processes: [Proc] = []
    private var processesAt = Date.distantPast

    init() {
        let smc = SMC()
        self.smc = smc
        // 这些温度键只在 Apple 芯片上确认过含义，Intel 机型不猜
        cpuTempKeys = SMC.appleSilicon ? smc?.keys(prefixes: ["Tp", "Te"]) ?? [] : []
        gpuTempKeys = SMC.appleSilicon ? smc?.keys(prefixes: ["Tg"]) ?? [] : []
        coreKinds = (0..<ProcessInfo.processInfo.processorCount).map { Sampler.clusterType($0) }
    }

    func sample() -> Snapshot {
        var x = Snapshot()
        let now = x.time
        let dt = prevTime.map { now.timeIntervalSince($0) } ?? 0
        prevTime = now

        cpu(&x)
        memory(&x)
        if let g = gpu() { x.gpu = g.util; x.gpuMem = g.mem }
        if let r = chip?.sample() { x.gpuWatts = r.gpuWatts; x.eMHz = r.eMHz; x.pMHz = r.pMHz; x.gpuMHz = r.gpuMHz }
        x.cpuTemp = average(cpuTempKeys)
        x.gpuTemp = average(gpuTempKeys)
        system(&x)

        let io = diskBytes()
        if let p = prevDisk, dt > 0 {
            x.diskRead = Double(io.read >= p.read ? io.read - p.read : 0) / dt
            x.diskWrite = Double(io.write >= p.write ? io.write - p.write : 0) / dt
        }
        prevDisk = io
        if now.timeIntervalSince(capacityAt) >= 10, let d = diskCapacity() { capacity = d; capacityAt = now }
        x.diskAvail = capacity.avail
        x.diskTotal = capacity.total

        network(&x, dt)
        x.wifi = wifiLink()
        if x.interface == wifi?.interfaceName { x.linkMbps = nil } // 主网络是 Wi-Fi 时只看协商速率
        x.power = power()

        if !wantsProcesses {
            processes = []
            processesAt = .distantPast
        } else if now.timeIntervalSince(processesAt) >= 3 {
            processes = Sampler.topProcesses(5)
            processesAt = now
        }
        x.processes = processes
        return x
    }

    // MARK: CPU

    private static func clusterType(_ core: Int) -> String {
        let entry = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/cpus/cpu\(core)")
        guard entry != 0 else { return "C" }
        defer { IOObjectRelease(entry) }
        let data = IORegistryEntryCreateCFProperty(entry, "cluster-type" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Data
        return data?.first.map { String(UnicodeScalar($0)) } ?? "C"
    }

    /// 每个核的 (user, system, idle, nice) 时钟计数
    private func coreTicks() -> [[UInt32]] {
        var count: natural_t = 0
        var info: processor_info_array_t?
        var length: mach_msg_type_number_t = 0
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &count, &info, &length) == KERN_SUCCESS, let info else { return [] }
        defer { vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: info)), vm_size_t(length) * vm_size_t(MemoryLayout<integer_t>.stride)) }
        return (0..<Int(count)).map { c in (0..<Int(CPU_STATE_MAX)).map { UInt32(bitPattern: info[c * Int(CPU_STATE_MAX) + $0]) } }
    }

    private func cpu(_ x: inout Snapshot) {
        let current = coreTicks()
        var user = 0.0, sys = 0.0, total = 0.0
        for (a, b) in zip(prevCores, current) {
            let d = (0..<4).map { Double(b[$0] &- a[$0]) }
            let t = d.reduce(0, +)
            x.cores.append(t > 0 ? (d[0] + d[1] + d[3]) / t * 100 : 0)
            user += d[0] + d[3]
            sys += d[1]
            total += t
        }
        prevCores = current
        if total > 0 { x.cpuUser = user / total * 100; x.cpuSys = sys / total * 100 }
    }

    // MARK: 内存与系统

    private func memory(_ x: inout Snapshot) {
        x.memTotal = ProcessInfo.processInfo.physicalMemory
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return }
        var pageSize: vm_size_t = 0
        host_page_size(mach_host_self(), &pageSize)
        let page = UInt64(pageSize)
        let internalPages = UInt64(stats.internal_page_count)
        let purgeable = UInt64(stats.purgeable_count)
        x.memApp = (internalPages > purgeable ? internalPages - purgeable : 0) * page
        x.memWired = UInt64(stats.wire_count) * page
        x.memCompressed = UInt64(stats.compressor_page_count) * page
        x.memCached = (UInt64(stats.external_page_count) + purgeable) * page
        // 「已使用内存」按实测与活动监视器对齐：物理内存 − 空闲 − 文件缓存
        // （比 App + 联动 + 压缩多出系统保留和可清除部分，约 1 GB）
        let free = stats.free_count > stats.speculative_count ? UInt64(stats.free_count - stats.speculative_count) : 0
        let unused = (free + UInt64(stats.external_page_count)) * page
        x.memUsed = x.memTotal > unused ? x.memTotal - unused : 0
    }

    private func system(_ x: inout Snapshot) {
        var xsw = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &xsw, &size, nil, 0) == 0 { x.swap = xsw.xsu_used }
        var level: Int32 = 1
        var levelSize = MemoryLayout<Int32>.size
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &levelSize, nil, 0) == 0 { x.pressure = Int(level) }
        var boot = timeval()
        var bootSize = MemoryLayout<timeval>.size
        if sysctlbyname("kern.boottime", &boot, &bootSize, nil, 0) == 0 { x.uptime = Date().timeIntervalSince1970 - Double(boot.tv_sec) }
        var load = [0.0, 0.0, 0.0]
        if getloadavg(&load, 3) == 3 { x.load = load }
        x.thermal = ProcessInfo.processInfo.thermalState
    }

    private func average(_ keys: [UInt32]) -> Double? {
        let v = keys.compactMap { smc?.number($0) }.filter { $0 > 10 && $0 < 130 }
        return v.isEmpty ? nil : v.reduce(0, +) / Double(v.count)
    }

    // MARK: GPU

    private func gpu() -> (util: Double, mem: UInt64)? {
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &it) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(it) }
        var util: Double? = nil
        var mem: UInt64 = 0
        var s = IOIteratorNext(it)
        while s != 0 {
            if let cf = IORegistryEntryCreateCFProperty(s, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0),
               let props = cf.takeRetainedValue() as? [String: Any] {
                if let u = props["Device Utilization %"] as? NSNumber { util = max(util ?? 0, u.doubleValue) }
                if let m = props["In use system memory"] as? NSNumber { mem = max(mem, m.uint64Value) }
            }
            IOObjectRelease(s)
            s = IOIteratorNext(it)
        }
        guard let u = util else { return nil }
        return (u, mem)
    }

    // MARK: 磁盘

    private func diskBytes() -> (read: UInt64, write: UInt64) {
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &it) == KERN_SUCCESS else { return (0, 0) }
        defer { IOObjectRelease(it) }
        var read: UInt64 = 0, write: UInt64 = 0
        var s = IOIteratorNext(it)
        while s != 0 {
            let proto = IORegistryEntrySearchCFProperty(s, kIOServicePlane, "Protocol Characteristics" as CFString, kCFAllocatorDefault,
                                                        IOOptionBits(kIORegistryIterateParents | kIORegistryIterateRecursively)) as? [String: Any]
            if proto?["Physical Interconnect"] as? String != "Virtual Interface", // 跳过磁盘映像
               let st = IORegistryEntryCreateCFProperty(s, "Statistics" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any] {
                read += (st["Bytes (Read)"] as? NSNumber)?.uint64Value ?? 0
                write += (st["Bytes (Write)"] as? NSNumber)?.uint64Value ?? 0
            }
            IOObjectRelease(s)
            s = IOIteratorNext(it)
        }
        return (read, write)
    }

    private func diskCapacity() -> (avail: Int64, total: Int64)? {
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey]
        guard let v = try? URL(fileURLWithPath: "/").resourceValues(forKeys: keys),
              let a = v.volumeAvailableCapacityForImportantUsage, let t = v.volumeTotalCapacity, t > 0 else { return nil }
        return (a, Int64(t))
    }

    // MARK: 网络

    /// 流量统计所有 en* 网卡；IP 和链路速率取当前主网络
    private func network(_ x: inout Snapshot, _ dt: Double) {
        if let store, let d = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any] {
            x.interface = d["PrimaryInterface"] as? String
            x.router = d["Router"] as? String
        }
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0 else { return }
        defer { freeifaddrs(ifaddr) }
        var cur: [String: (UInt32, UInt32)] = [:]
        var p = ifaddr
        while let a = p {
            p = a.pointee.ifa_next
            let name = String(cString: a.pointee.ifa_name)
            guard let addr = a.pointee.ifa_addr else { continue }
            if Int32(addr.pointee.sa_family) == AF_LINK, let data = a.pointee.ifa_data {
                let d = data.assumingMemoryBound(to: if_data.self).pointee
                if name.hasPrefix("en") { cur[name] = (d.ifi_ibytes, d.ifi_obytes) }
                if name == x.interface && name.hasPrefix("en") && d.ifi_baudrate > 0 { x.linkMbps = Double(d.ifi_baudrate) / 1_000_000 }
            } else if Int32(addr.pointee.sa_family) == AF_INET && name == x.interface {
                var sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil { x.ip = String(cString: buf) }
            }
        }
        if dt > 0 {
            var di: UInt64 = 0, dout: UInt64 = 0
            for (k, v) in cur {
                guard let old = prevNet[k] else { continue }
                di += UInt64(v.0 &- old.0)   // 系统只给普通进程 32 位计数，用回绕减法
                dout += UInt64(v.1 &- old.1)
            }
            x.down = Double(di) / dt
            x.up = Double(dout) / dt
        }
        prevNet = cur
    }

    /// Wi-Fi 链路参数（不读网络名称，因此不需要定位权限）
    private func wifiLink() -> WiFiLink? {
        guard let w = wifi, w.powerOn(), let ch = w.wlanChannel() else { return nil }
        let band = ch.channelBand.rawValue
        let modes: [Int: (String, String)] = [
            1: ("Wi-Fi", "802.11a"), 2: ("Wi-Fi", "802.11b"), 3: ("Wi-Fi", "802.11g"), 4: ("Wi-Fi 4", "802.11n"),
            5: ("Wi-Fi 5", "802.11ac"), 6: (band == 3 ? "Wi-Fi 6E" : "Wi-Fi 6", "802.11ax"), 7: ("Wi-Fi 7", "802.11be"),
        ]
        guard let mode = modes[w.activePHYMode().rawValue] else { return nil }
        // MCS 和空间流数没有公开接口，系统支持时才读取
        func hidden(_ key: String) -> Int? {
            w.responds(to: NSSelectorFromString(key)) ? (w.value(forKey: key) as? NSNumber)?.intValue : nil
        }
        return WiFiLink(generation: mode.0, standard: mode.1,
                        band: [1: "2.4 GHz", 2: "5 GHz", 3: "6 GHz"][band] ?? "—",
                        channel: ch.channelNumber,
                        width: [1: 20, 2: 40, 3: 80, 4: 160, 5: 320][ch.channelWidth.rawValue] ?? 0,
                        rate: w.transmitRate(), rssi: w.rssiValue(), noise: w.noiseMeasurement(),
                        mcs: hidden("mcsIndex"), streams: hidden("numberOfSpatialStreams"))
    }

    // MARK: 电源

    private func power() -> Power {
        var p = Power()
        p.health = health
        // 电量与状态：和菜单栏同一来源
        if let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [AnyObject] {
            for ps in list {
                guard let d = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any],
                      d["Type"] as? String == "InternalBattery", let cap = d["Current Capacity"] as? Int else { continue }
                p.percent = cap
                p.charging = d["Is Charging"] as? Bool ?? false
                p.onAC = d["Power Source State"] as? String == "AC Power"
                let t = d[p.charging ? "Time to Full Charge" : "Time to Empty"] as? Int ?? -1
                p.minutesLeft = t > 0 && (p.charging || !p.onAC) ? t : nil
            }
        }
        // 实时功率读 SMC（每秒更新；电池注册表里的电压电流几十秒才刷新一次）
        p.systemWatts = smc?.number("PSTR")
        guard p.percent != nil else { return p }
        p.batteryWatts = smc?.number("B0AP").map { $0 / 1000 }
        p.volts = smc?.number("B0AV").map { $0 / 1000 }
        p.amps = smc?.number("B0AC").map { $0 / 1000 }
        p.temperature = smc?.number("TB0T")
        if p.batteryWatts == nil, let v = p.volts, let a = p.amps { p.batteryWatts = v * a } // 部分 Intel 机型没有功率键
        if p.onAC { p.inputWatts = smc?.number("PDTR") }

        let battery = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        if battery != 0 {
            defer { IOObjectRelease(battery) }
            func property(_ key: String) -> Any? {
                IORegistryEntryCreateCFProperty(battery, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
            }
            p.cycles = property("CycleCount") as? Int
            if p.onAC { p.adapterWatts = (property("AdapterDetails") as? [String: Any])?["Watts"] as? Int }
        }
        return p
    }

    // MARK: 外部命令（进程列表、电池健康度）

    private static func run(_ path: String, _ arguments: [String]) -> Data? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = arguments
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return data
    }

    /// 按 CPU 占用排序的进程；用系统 ps，才能看到其他用户（如 WindowServer）的进程
    static func topProcesses(_ n: Int) -> [Proc] {
        guard let data = run("/bin/ps", ["-Aceo", "pid=,pcpu=,rss=,comm=", "-r"]) else { return [] }
        var out: [Proc] = []
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let f = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard f.count == 4, let pid = Int32(f[0]), let cpu = Double(f[1]), let rss = UInt64(f[2]) else { continue }
            let name = f[3].trimmingCharacters(in: .whitespaces)
            if name == "ps" { continue }
            out.append(Proc(pid: pid, cpu: cpu, memory: rss * 1024, name: name))
            if out.count == n { break }
        }
        return out
    }

    /// 与「系统设置」一致的电池最大容量百分比
    static func batteryHealth() -> Int? {
        guard let data = run("/usr/sbin/system_profiler", ["SPPowerDataType", "-json"]),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = root["SPPowerDataType"] as? [[String: Any]] else { return nil }
        for item in items {
            if let h = item["sppower_battery_health_info"] as? [String: Any],
               let s = h["sppower_battery_health_maximum_capacity"] as? String {
                return Int(s.replacingOccurrences(of: "%", with: ""))
            }
        }
        return nil
    }

    /// "Intel(R) Core(TM) i7-9750H CPU @ 2.60GHz" → "Intel Core i7-9750H"
    static func shortChip(_ brand: String) -> String {
        var s = brand
        for junk in ["(R)", "(TM)", " CPU"] { s = s.replacingOccurrences(of: junk, with: "") }
        if let at = s.range(of: " @") { s = String(s[..<at.lowerBound]) }
        return s.isEmpty ? "Mac" : s
    }

    static func sysctlString(_ name: String) -> String {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return "" }
        return String(cString: buf)
    }
}

// MARK: - 状态

struct History {
    var cpu: [Double] = [], down: [Double] = [], up: [Double] = [], gpu: [Double] = []
    var read: [Double] = [], write: [Double] = [], system: [Double] = [], battery: [Double] = []

    mutating func add(_ s: Snapshot) {
        func push(_ a: inout [Double], _ v: Double) {
            a.append(v)
            if a.count > Monitor.historyLength { a.removeFirst(a.count - Monitor.historyLength) }
        }
        push(&cpu, s.cpu); push(&gpu, s.gpu ?? 0)
        push(&down, s.down); push(&up, s.up)
        push(&read, s.diskRead); push(&write, s.diskWrite)
        push(&system, s.power.systemWatts ?? 0); push(&battery, abs(s.power.batteryWatts ?? 0))
    }
}

final class Monitor: ObservableObject {
    static let historyLength = 120
    @Published private(set) var s = Snapshot()
    @Published private(set) var h = History()

    let chip: String
    let host: String
    let coreKinds: [String]

    private let sampler = Sampler()
    private let queue = DispatchQueue(label: "com.syspulse.sampler", qos: .utility)
    private var timer: DispatchSourceTimer?

    init() {
        chip = Sampler.shortChip(Sampler.sysctlString("machdep.cpu.brand_string"))
        host = (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Mac" // 纯本地读取，不会触发网络解析
        coreKinds = sampler.coreKinds
        queue.async { [sampler] in _ = sampler.sample() } // 先取一次基准值
        DispatchQueue.global(qos: .utility).async { [queue, sampler] in
            let health = Sampler.batteryHealth()
            queue.async { sampler.health = health }
        }
        start(interval: UserDefaults.standard.double(forKey: "interval").nonZero ?? 1)
    }

    func start(interval: Double) {
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.5, repeating: interval, leeway: .milliseconds(50))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            self.sampler.wantsProcesses = WidgetSize.current.showsProcesses(full: WidgetSize.currentFull)
            let snapshot = self.sampler.sample()
            DispatchQueue.main.async { self.s = snapshot; self.h.add(snapshot) }
        }
        t.resume()
        timer = t
    }
}

extension Double { var nonZero: Double? { self == 0 ? nil : self } }

// MARK: - 格式化

func fmtBytes(_ v: Double) -> String {
    var b = v; let u = ["B", "KB", "MB", "GB", "TB"]; var i = 0
    while b >= 1024 && i < 4 { b /= 1024; i += 1 }
    return (i > 0 && b < 10 ? String(format: "%.1f", b) : String(Int(b.rounded()))) + " " + u[i]
}
func fmtRate(_ v: Double) -> String { fmtBytes(v) + "/s" }
/// 磁盘容量按 1000 进制，和访达、系统设置一致
func fmtDisk(_ v: Int64) -> String {
    let g = Double(v) / 1e9
    return g >= 1000 ? String(format: "%.2f TB", g / 1000) : String(format: g < 10 ? "%.1f GB" : "%.0f GB", g)
}
func gigabytes(_ v: UInt64) -> String { String(format: "%.1f", Double(v) / 1_073_741_824) }
func percent(_ v: Double?) -> String { v.map { "\(Int($0.rounded()))%" } ?? "—" }
func watts(_ v: Double?) -> String { v.map { String(format: $0 < 1 ? "%.2f W" : "%.1f W", $0) } ?? "—" }
func signedWatts(_ v: Double?) -> String {
    guard let v else { return "—" }
    return abs(v) < 0.05 ? "0.0 W" : (v > 0 ? "+" : "−") + String(format: "%.1f W", abs(v))
}
func celsius(_ v: Double?) -> String { v.map { "\(Int($0.rounded()))°C" } ?? "—" }
func gigahertz(_ mhz: Double?) -> String { mhz.map { String(format: "%.2f GHz", $0 / 1000) } ?? "—" }
func hourMinute(_ minutes: Int) -> String { String(format: "%d:%02d", minutes / 60, minutes % 60) }
func uptimeText(_ seconds: TimeInterval) -> String {
    let t = Int(seconds), d = t / 86400, h = t % 86400 / 3600, m = t % 3600 / 60
    return d > 0 ? "\(d) 天 \(h) 小时" : "\(h) 小时 \(m) 分"
}
func thermalText(_ t: ProcessInfo.ThermalState) -> String {
    switch t {
    case .nominal: return "散热正常"
    case .fair: return "轻微发热"
    case .serious: return "正在降频"
    case .critical: return "严重过热"
    @unknown default: return "—"
    }
}
func powerState(_ p: Power) -> String { p.charging ? "充电中" : p.onAC ? "已接电源" : "使用电池" }

let clockFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss"
    return f
}()

// MARK: - 视觉组件（苹果系统小组件风格）

enum Tint { case green, blue, purple, teal, orange, red, yellow
    var color: Color {
        switch self {
        case .green: return Color(nsColor: .systemGreen)
        case .blue: return Color(nsColor: .systemBlue)
        case .purple: return Color(nsColor: .systemPurple)
        case .teal: return Color(nsColor: .systemTeal)
        case .orange: return Color(nsColor: .systemOrange)
        case .red: return Color(nsColor: .systemRed)
        case .yellow: return Color(nsColor: .systemYellow)
        }
    }
}
func tone(_ v: Double, _ base: Tint) -> Color { v >= 85 ? Tint.red.color : v >= 65 ? Tint.orange.color : base.color }

struct Ring: View {
    let value: Double, text: String, label: String, color: Color
    var body: some View {
        VStack(spacing: 5) {
            ZStack {
                Circle().stroke(Color.primary.opacity(0.08), lineWidth: 7)
                Circle()
                    .trim(from: 0, to: CGFloat(max(0.002, min(1, value / 100))))
                    .stroke(color, style: StrokeStyle(lineWidth: 7, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Text(text)
                    .font(.system(size: text.count > 4 ? 12 : 15, weight: .semibold, design: .rounded))
                    .monospacedDigit()
            }
            .frame(width: 58, height: 58)
            Text(label).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
        }
    }
}

struct Series { var data: [Double]; var color: Color; var fill: Bool }

struct Spark: View {
    let series: [Series]
    var maxValue: Double? = nil

    var body: some View {
        Canvas { context, size in
            let m = maxValue ?? max(1, (series.flatMap { $0.data }.max() ?? 1) * 1.15)
            let step = size.width / CGFloat(Monitor.historyLength - 1)
            for s in series where s.data.count > 1 {
                let x0 = size.width - CGFloat(s.data.count - 1) * step
                var line = Path()
                for (i, v) in s.data.enumerated() {
                    let point = CGPoint(x: x0 + CGFloat(i) * step, y: size.height - 1 - CGFloat(min(1, v / m)) * (size.height - 2))
                    if i == 0 { line.move(to: point) } else { line.addLine(to: point) }
                }
                if s.fill {
                    var area = line
                    area.addLine(to: CGPoint(x: size.width, y: size.height))
                    area.addLine(to: CGPoint(x: x0, y: size.height))
                    area.closeSubpath()
                    context.fill(area, with: .linearGradient(Gradient(colors: [s.color.opacity(0.32), s.color.opacity(0)]),
                                                             startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
                }
                context.stroke(line, with: .color(s.color), style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
            }
        }
    }
}

struct Dot: View { let color: Color
    var body: some View { Circle().fill(color).frame(width: 8, height: 8) }
}

struct StackBar: View {
    let parts: [(fraction: Double, color: Color)]
    var body: some View {
        GeometryReader { g in
            HStack(spacing: 0) {
                ForEach(parts.indices, id: \.self) { i in
                    parts[i].color.frame(width: g.size.width * CGFloat(max(0, min(1, parts[i].fraction))))
                }
            }
            .frame(width: g.size.width, alignment: .leading)
            .background(Color.primary.opacity(0.08))
        }
        .frame(height: 6)
        .clipShape(Capsule())
    }
}

struct CoreBars: View {
    let values: [Double]
    let kinds: [String]

    var body: some View {
        let crowded = values.count > 10 // 核太多时放不下每根柱子的文字
        HStack(spacing: crowded ? 2 : 5) {
            ForEach(values.indices, id: \.self) { i in
                let kind = i < kinds.count ? kinds[i] : "C"
                VStack(spacing: 2) {
                    GeometryReader { g in
                        ZStack(alignment: .bottom) {
                            Color.primary.opacity(0.08)
                            tone(values[i], kind == "E" ? .teal : .green)
                                .frame(height: g.size.height * CGFloat(max(0.03, min(1, values[i] / 100))))
                        }
                    }
                    .frame(height: 22)
                    .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                    if !crowded {
                        Text(verbatim: "\(kind)\(kinds.prefix(i + 1).filter { $0 == kind }.count) \(Int(values[i].rounded()))")
                            .font(.system(size: 9, design: .rounded)).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

// MARK: - 超大尺寸的分区

struct PanelTitle: View {
    let name: String
    let color: Color
    var value = ""
    var detail = ""
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(name).font(.system(size: 11, weight: .bold, design: .rounded))
            Text(value).font(.system(size: 14, weight: .semibold, design: .rounded))
            Spacer(minLength: 6)
            Text(detail).foregroundStyle(.secondary)
        }
    }
}

struct Stat: View {
    let caption: String
    let value: String
    var color = Color.primary
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(caption).foregroundStyle(.secondary)
            Text(value).font(.system(size: 16, weight: .semibold, design: .rounded)).foregroundStyle(color)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct HeaderPanel: View {
    let s: Snapshot, host: String, chip: String, kinds: [String]
    var body: some View {
        let performance = kinds.filter { $0 == "P" }.count, efficiency = kinds.filter { $0 == "E" }.count
        let cores = performance > 0 ? "\(performance)P+\(efficiency)E" : "\(kinds.count) 核"
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text(host.uppercased()).font(.system(size: 13, weight: .bold)).foregroundStyle(Tint.red.color)
                Spacer(minLength: 8)
                Text(clockFormatter.string(from: s.time)).font(.system(size: 13, weight: .semibold, design: .rounded))
            }
            .padding(.trailing, Layout.buttonReserve)
            HStack {
                Text(verbatim: "\(chip) · \(cores) · \(s.memTotal >> 30) GB").layoutPriority(1)
                Spacer(minLength: 6)
                Text("开机 \(uptimeText(s.uptime)) · \(thermalText(s.thermal))").minimumScaleFactor(0.7)
            }
            .foregroundStyle(.secondary)
        }
    }
}

struct CPUPanel: View {
    let s: Snapshot, history: [Double], kinds: [String]
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            PanelTitle(name: "CPU", color: Tint.green.color, value: percent(s.cpu),
                       detail: "用户 \(percent(s.cpuUser)) · 系统 \(percent(s.cpuSys)) · \(celsius(s.cpuTemp))")
            Spark(series: [Series(data: history, color: Tint.green.color, fill: true)], maxValue: 100).frame(height: 28)
            CoreBars(values: s.cores, kinds: kinds)
            HStack {
                if s.eMHz != nil || s.pMHz != nil { Text("E 核 \(gigahertz(s.eMHz)) · P 核 \(gigahertz(s.pMHz))") }
                Spacer(minLength: 8)
                Text(verbatim: "负载 " + s.load.map { String(format: "%.2f", $0) }.joined(separator: " "))
            }
            .foregroundStyle(.secondary)
        }
    }
}

struct ChipPanel: View {
    let s: Snapshot
    var body: some View {
        let total = Double(max(s.memTotal, 1))
        let parts: [(name: String, bytes: UInt64, color: Color)] = [
            ("App", s.memApp, Tint.purple.color), ("联动", s.memWired, Tint.orange.color),
            ("压缩", s.memCompressed, Tint.yellow.color), ("缓存", s.memCached, Tint.blue.color.opacity(0.45)),
        ]
        VStack(alignment: .leading, spacing: 5) {
            PanelTitle(name: "GPU", color: Tint.blue.color, value: percent(s.gpu),
                       detail: "\(gigahertz(s.gpuMHz)) · \(watts(s.gpuWatts)) · \(gigabytes(s.gpuMem)) GB · \(celsius(s.gpuTemp))")
            StackBar(parts: [(fraction: (s.gpu ?? 0) / 100, color: tone(s.gpu ?? 0, .blue))])
            PanelTitle(name: "内存", color: Tint.purple.color, value: "\(gigabytes(s.memUsed)) GB",
                       detail: "\(percent(s.memPct)) · 压力\(pressureText(s.pressure)) · 交换 \(fmtBytes(Double(s.swap)))")
                .padding(.top, 3)
            StackBar(parts: parts.map { (fraction: Double($0.bytes) / total, color: $0.color) })
            HStack(spacing: 0) {
                ForEach(parts.indices, id: \.self) { i in
                    HStack(spacing: 3) {
                        RoundedRectangle(cornerRadius: 1.5).fill(parts[i].color).frame(width: 6, height: 6)
                        Text(verbatim: "\(parts[i].name) \(gigabytes(parts[i].bytes))")
                    }
                    if i < parts.count - 1 { Spacer(minLength: 4) }
                }
            }
            .foregroundStyle(.secondary)
        }
    }
}

struct NetworkPanel: View {
    let s: Snapshot, down: [Double], up: [Double]
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            PanelTitle(name: "网络", color: Tint.teal.color,
                       detail: [s.interface, s.ip, s.router.map { "网关 \($0)" }].compactMap { $0 }.joined(separator: " · "))
            HStack(alignment: .bottom, spacing: 8) {
                Stat(caption: "↓ 下行", value: fmtRate(s.down), color: Tint.green.color)
                Stat(caption: "↑ 上行", value: fmtRate(s.up), color: Tint.orange.color)
                Spark(series: [Series(data: down, color: Tint.green.color, fill: true),
                               Series(data: up, color: Tint.orange.color, fill: false)])
                    .frame(width: 110, height: 28)
            }
            if let w = s.wifi {
                HStack {
                    Text("\(w.generation) · \(w.standard)").fontWeight(.semibold)
                    Spacer(minLength: 8)
                    Text(verbatim: "\(w.band) · 信道 \(w.channel) · \(w.width) MHz").foregroundStyle(.secondary)
                }
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text("协商速率").foregroundStyle(.secondary)
                    Text(verbatim: "\(Int(w.rate.rounded())) Mbps").font(.system(size: 13, weight: .semibold, design: .rounded))
                    Spacer(minLength: 8)
                    Text(verbatim: [w.mcs.map { "MCS \($0)" }, w.streams.map { "\($0) 空间流" }].compactMap { $0 }.joined(separator: " · "))
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 4) {
                    Circle().fill(w.rssi >= -60 ? Tint.green.color : w.rssi >= -70 ? Tint.orange.color : Tint.red.color).frame(width: 6, height: 6)
                    Text(verbatim: "信号 \(w.rssi) dBm")
                    Spacer(minLength: 8)
                    Text(verbatim: "噪声 \(w.noise) dBm · 信噪比 \(w.rssi - w.noise) dB")
                }
                .foregroundStyle(.secondary)
            } else {
                Text("Wi-Fi 未连接").foregroundStyle(.secondary)
            }
            if let link = s.linkMbps, let name = s.interface {
                Text(verbatim: "有线 \(name) · 链路速率 \(Int(link)) Mbps").fontWeight(.semibold)
            }
        }
    }
}

struct PowerPanel: View {
    let s: Snapshot, system: [Double], battery: [Double]
    var body: some View {
        let p = s.power
        let time = p.minutesLeft.map { (p.charging ? " · 充满还需 " : " · 剩余 ") + hourMinute($0) } ?? ""
        VStack(alignment: .leading, spacing: 4) {
            PanelTitle(name: "电源", color: Tint.orange.color, value: p.percent.map { "\($0)%" } ?? "",
                       detail: p.percent == nil ? "无电池" : powerState(p) + time)
            HStack(spacing: 8) {
                if p.percent == nil { // 台式机：没有电池和适配器读数
                    Stat(caption: "整机功耗", value: watts(p.systemWatts))
                    Stat(caption: "GPU 功耗", value: watts(s.gpuWatts))
                    Stat(caption: "CPU 温度", value: celsius(s.cpuTemp))
                } else {
                    Stat(caption: "电池功率", value: signedWatts(p.batteryWatts), color: batteryColor(p.batteryWatts))
                    Stat(caption: "整机功耗", value: watts(p.systemWatts))
                    Stat(caption: p.adapterWatts.map { "适配器输入 / \($0)W" } ?? "适配器输入",
                         value: p.onAC ? watts(p.inputWatts) : "未接")
                }
            }
            Spark(series: [Series(data: system, color: Tint.orange.color, fill: true),
                           Series(data: p.percent == nil ? [] : battery, color: Tint.yellow.color, fill: false)])
                .frame(height: 24)
            if p.percent != nil {
                HStack {
                    Text(verbatim: "\(p.volts.map { String(format: "%.2f V", $0) } ?? "—") · \(p.amps.map { String(format: "%.2f A", abs($0)) } ?? "—") · \(celsius(p.temperature))")
                    Spacer(minLength: 8)
                    Text(verbatim: "健康 \(p.health.map { "\($0)%" } ?? "—") · 循环 \(p.cycles.map(String.init) ?? "—") 次")
                }
                .foregroundStyle(.secondary)
            }
        }
    }
}

struct DiskPanel: View {
    let s: Snapshot, read: [Double], write: [Double]
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            PanelTitle(name: "磁盘", color: Tint.teal.color, value: "可用 \(fmtDisk(s.diskAvail))",
                       detail: "共 \(fmtDisk(s.diskTotal)) · 已用 \(percent(s.diskPct))")
            HStack(alignment: .bottom, spacing: 8) {
                Stat(caption: "读取", value: fmtRate(s.diskRead), color: Tint.blue.color)
                Stat(caption: "写入", value: fmtRate(s.diskWrite), color: Tint.purple.color)
                Spark(series: [Series(data: read, color: Tint.blue.color, fill: true),
                               Series(data: write, color: Tint.purple.color, fill: false)])
                    .frame(width: 110, height: 28)
            }
        }
    }
}

struct ProcessPanel: View {
    let processes: [Proc]
    var body: some View {
        VStack(spacing: 2) {
            row("进程", "CPU", "内存").foregroundStyle(.secondary).fontWeight(.semibold)
            ForEach(processes) { p in
                row(p.name, String(format: p.cpu >= 1000 ? "%.0f%%" : "%.1f%%", p.cpu), fmtBytes(Double(p.memory)))
            }
        }
    }
    private func row(_ name: String, _ cpu: String, _ memory: String) -> some View {
        HStack(spacing: 6) {
            Text(name).truncationMode(.middle)
            Spacer(minLength: 6)
            Text(cpu).frame(width: 46, alignment: .trailing)
            Text(memory).frame(width: 52, alignment: .trailing)
        }
    }
}

// MARK: - 三种尺寸，各有简易版和复杂版
// 小 158×158、中 338×158：两版一样大，复杂版只是读数更密。大：简易版 338×354，复杂版 338×690。

enum WidgetSize: String, CaseIterable { case s, m, l
    func dims(full: Bool) -> CGSize {
        switch self {
        case .s: return CGSize(width: 158, height: 158)
        case .m: return CGSize(width: 338, height: 158)
        case .l: return CGSize(width: 338, height: full ? 690 : 354)
        }
    }
    var name: String { switch self { case .s: return "小"; case .m: return "中"; case .l: return "大" } }
    var next: WidgetSize { switch self { case .s: return .m; case .m: return .l; case .l: return .s } }
    /// 这一版里有没有进程信息（有才需要去调用 ps）
    func showsProcesses(full: Bool) -> Bool { full && self != .s }

    static var current: WidgetSize { WidgetSize(rawValue: UserDefaults.standard.string(forKey: "size") ?? "") ?? .l }
    static var currentFull: Bool { UserDefaults.standard.object(forKey: "full") as? Bool ?? true }
}

/// 右上角的小按钮，字是点下去会切到的版本：「详」= 复杂版，「简」= 简易版
struct ModeButton: View {
    @Binding var full: Bool
    var body: some View {
        Button { full.toggle() } label: {
            Text(full ? "简" : "详")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: 18, height: 18)
                .background(Circle().fill(Color.primary.opacity(0.09)))
                .padding(4) // 扩大可点区域
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(full ? "切换到简易版" : "切换到复杂版")
    }
}

struct HugeView: View {
    @ObservedObject var m: Monitor
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HeaderPanel(s: m.s, host: m.host, chip: m.chip, kinds: m.coreKinds)
            rule
            CPUPanel(s: m.s, history: m.h.cpu, kinds: m.coreKinds)
            rule
            ChipPanel(s: m.s)
            rule
            NetworkPanel(s: m.s, down: m.h.down, up: m.h.up)
            rule
            PowerPanel(s: m.s, system: m.h.system, battery: m.h.battery)
            rule
            DiskPanel(s: m.s, read: m.h.read, write: m.h.write)
            rule
            ProcessPanel(processes: m.s.processes)
            Spacer(minLength: 0)
        }
        .font(.system(size: 10.5, design: .rounded))
        .monospacedDigit()
        .lineLimit(1)
    }
    private var rule: some View { Divider().padding(.vertical, 7) }
}

struct RingsRow: View {
    let s: Snapshot
    var body: some View {
        HStack(spacing: 0) {
            Ring(value: s.cpu, text: percent(s.cpu), label: "CPU", color: tone(s.cpu, .green)).frame(maxWidth: .infinity)
            Ring(value: s.gpu ?? 0, text: percent(s.gpu), label: "GPU", color: tone(s.gpu ?? 0, .blue)).frame(maxWidth: .infinity)
            Ring(value: s.memPct, text: percent(s.memPct), label: "内存", color: tone(s.memPct, .purple)).frame(maxWidth: .infinity)
            Ring(value: s.diskPct, text: fmtDisk(s.diskAvail).replacingOccurrences(of: " ", with: ""), label: "磁盘可用", color: tone(s.diskPct, .teal)).frame(maxWidth: .infinity)
        }
    }
}

struct LargeView: View {
    @ObservedObject var m: Monitor
    @AppStorage("interval") private var interval = 1.0

    var batteryText: String {
        let p = m.s.power
        guard let pct = p.percent else { return "整机功耗 \(watts(p.systemWatts)) · 交换 \(fmtBytes(Double(m.s.swap)))" }
        return "电池 \(pct)% \(powerState(p)) · \(signedWatts(p.batteryWatts)) · 整机 \(watts(p.systemWatts))"
    }
    var wifiText: String {
        guard let w = m.s.wifi else { return "Wi-Fi 未连接" }
        return "\(w.generation) · \(w.band) · 协商 \(Int(w.rate.rounded())) Mbps · \(w.rssi) dBm"
    }
    var body: some View {
        let s = m.s
        let span = Int(Double(Monitor.historyLength) * interval / 60)
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text(m.host.uppercased()).font(.system(size: 13, weight: .bold)).foregroundStyle(Tint.red.color).lineLimit(1)
                Spacer(minLength: 8)
                Text("\(m.chip) · \(clockFormatter.string(from: s.time))").font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
            .padding(.trailing, Layout.buttonReserve)
            RingsRow(s: s).padding(.top, 12)
            HStack(spacing: 12) {
                HStack(spacing: 4) { Dot(color: Tint.green.color); Text("CPU").foregroundStyle(.secondary); Text(percent(s.cpu)).fontWeight(.semibold) }
                HStack(spacing: 4) { Dot(color: Tint.blue.color); Text("GPU").foregroundStyle(.secondary); Text(percent(s.gpu)).fontWeight(.semibold) }
                Spacer()
                Text("\(span) 分钟").foregroundStyle(.secondary)
            }
            .font(.system(size: 11, design: .rounded)).monospacedDigit()
            .padding(.top, 14)
            Spark(series: [Series(data: m.h.gpu, color: Tint.blue.color, fill: false),
                           Series(data: m.h.cpu, color: Tint.green.color, fill: true)], maxValue: 100)
                .frame(height: 66).padding(.top, 6)
            Divider().padding(.top, 10)
            HStack(alignment: .bottom, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("↓ 下行").font(.system(size: 11)).foregroundStyle(.secondary)
                    Text(fmtRate(s.down)).font(.system(size: 16, weight: .semibold, design: .rounded)).foregroundStyle(Tint.green.color)
                }.frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .leading, spacing: 2) {
                    Text("↑ 上行").font(.system(size: 11)).foregroundStyle(.secondary)
                    Text(fmtRate(s.up)).font(.system(size: 16, weight: .semibold, design: .rounded)).foregroundStyle(Tint.orange.color)
                }.frame(maxWidth: .infinity, alignment: .leading)
                Spark(series: [Series(data: m.h.down, color: Tint.green.color, fill: true),
                               Series(data: m.h.up, color: Tint.orange.color, fill: false)])
                    .frame(width: 104, height: 30)
            }
            .monospacedDigit().padding(.top, 10)
            Spacer(minLength: 0)
            VStack(alignment: .leading, spacing: 3) {
                Text(wifiText)
                Text(batteryText)
            }
            .font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
        }
    }
}

struct MediumView: View {
    @ObservedObject var m: Monitor
    var body: some View {
        let s = m.s
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            RingsRow(s: s)
            Spacer(minLength: 0)
            HStack {
                Text("↓ ").foregroundColor(.secondary) + Text(fmtRate(s.down)).fontWeight(.semibold)
                    + Text("  ↑ ").foregroundColor(.secondary) + Text(fmtRate(s.up)).fontWeight(.semibold)
                Spacer()
                Text(verbatim: [s.wifi.map { "\($0.generation) \(Int($0.rate.rounded()))M" },
                                s.power.systemWatts.map { String(format: "%.1f W", $0) }].compactMap { $0 }.joined(separator: " · "))
                    .foregroundStyle(.secondary)
            }
            .font(.system(size: 11, design: .rounded)).monospacedDigit().lineLimit(1)
        }
    }
}

struct SmallView: View {
    @ObservedObject var m: Monitor
    func row(_ label: String, _ v: Double, _ text: String, _ c: Tint) -> some View {
        HStack(spacing: 6) {
            Text(label).foregroundStyle(.secondary).frame(width: 28, alignment: .leading)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    Capsule().fill(tone(v, c)).frame(width: g.size.width * CGFloat(max(0.02, min(1, v / 100))))
                }
            }.frame(height: 5)
            Text(text).frame(width: 34, alignment: .trailing)
        }
        .font(.system(size: 11, design: .rounded)).monospacedDigit()
    }
    var body: some View {
        let s = m.s
        VStack(spacing: 7) {
            HStack(alignment: .firstTextBaseline) {
                Text(percent(s.cpu)).font(.system(size: 30, weight: .semibold, design: .rounded)).monospacedDigit()
                    .foregroundStyle(tone(s.cpu, .green)).lineLimit(1).minimumScaleFactor(0.7)
                Spacer(minLength: 2)
                Text("CPU").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary).fixedSize()
            }
            .padding(.trailing, Layout.buttonReserve)
            Spark(series: [Series(data: m.h.cpu, color: tone(s.cpu, .green), fill: true)], maxValue: 100).frame(height: 32)
            Spacer(minLength: 0)
            row("GPU", s.gpu ?? 0, percent(s.gpu), .blue)
            row("内存", s.memPct, percent(s.memPct), .purple)
            row("磁盘", s.diskPct, percent(s.diskPct), .teal)
        }
    }
}

// MARK: - 小、中两种尺寸的复杂版

func warn(_ v: Double) -> Color { v >= 85 ? Tint.red.color : v >= 65 ? Tint.orange.color : .primary }
func pressureColor(_ level: Int) -> Color { level >= 4 ? Tint.red.color : level >= 2 ? Tint.orange.color : .primary }
func pressureText(_ level: Int) -> String { level >= 4 ? "紧张" : level >= 2 ? "偏高" : "正常" }
func batteryColor(_ watts: Double?) -> Color { (watts ?? 0) > 0.05 ? Tint.green.color : Tint.orange.color }
func batteryTime(_ p: Power) -> String { p.minutesLeft.map { (p.charging ? "充满 " : "剩 ") + hourMinute($0) } ?? powerState(p) }
/// 当前主网络：Wi-Fi 看协商速率和信号，有线看链路速率
func linkSummary(_ s: Snapshot) -> (label: String, value: String, extra: String) {
    if let mbps = s.linkMbps { return ("有线", "\(Int(mbps)) Mbps", s.interface ?? "") }
    if let w = s.wifi { return ("Wi-Fi", "\(Int(w.rate.rounded())) Mbps", "\(w.rssi) dBm") }
    return ("Wi-Fi", "未连接", "")
}

/// 一行读数：灰色名称、主值、靠右的补充。放不下时默认压缩补充文字，主值保持完整
struct DenseRow: View {
    var label = ""
    let value: String
    var extra = ""
    var color = Color.primary
    var longValue = false // 主值是名字之类的长文本：改为截断主值
    var body: some View {
        HStack(spacing: 3) {
            if !label.isEmpty { Text(label).foregroundStyle(.secondary).frame(width: 27, alignment: .leading) }
            Text(value).fontWeight(.semibold).foregroundStyle(color).truncationMode(.middle).layoutPriority(longValue ? 0 : 1)
            Spacer(minLength: 2)
            Text(extra).foregroundStyle(.secondary).minimumScaleFactor(0.75).layoutPriority(longValue ? 1 : 0)
        }
        .frame(height: 12)
    }
}

/// 一对速率：下行/上行、读/写
struct RatePair: View {
    let a: String, b: String
    let colorA: Color, colorB: Color
    var body: some View {
        HStack(spacing: 3) {
            Text(a).foregroundStyle(colorA)
            Spacer(minLength: 2)
            Text(b).foregroundStyle(colorB)
        }
        .fontWeight(.semibold)
        .minimumScaleFactor(0.85)
        .frame(height: 12)
    }
}

/// 不带数字的逐核占用条
struct MiniCores: View {
    let values: [Double]
    let kinds: [String]
    var body: some View {
        HStack(spacing: values.count > 12 ? 1 : 2) {
            ForEach(values.indices, id: \.self) { i in
                GeometryReader { g in
                    ZStack(alignment: .bottom) {
                        Color.primary.opacity(0.08)
                        tone(values[i], i < kinds.count && kinds[i] == "E" ? .teal : .green)
                            .frame(height: g.size.height * CGFloat(max(0.08, min(1, values[i] / 100))))
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 1.5))
            }
        }
    }
}

struct SmallDenseView: View {
    @ObservedObject var m: Monitor
    var body: some View {
        let s = m.s, p = s.power, link = linkSummary(s)
        VStack(alignment: .leading, spacing: 1) {
            Text(clockFormatter.string(from: s.time)).font(.system(size: 12, weight: .bold, design: .rounded)).frame(height: 16)
            MiniCores(values: s.cores, kinds: m.coreKinds).frame(height: 9).padding(.bottom, 1)
            DenseRow(label: "CPU", value: percent(s.cpu), extra: celsius(s.cpuTemp), color: warn(s.cpu))
            DenseRow(label: "GPU", value: percent(s.gpu), extra: watts(s.gpuWatts), color: warn(s.gpu ?? 0))
            DenseRow(label: "内存", value: percent(s.memPct), extra: "\(gigabytes(s.memUsed)) GB", color: pressureColor(s.pressure))
            DenseRow(label: "磁盘", value: percent(s.diskPct), extra: "余 \(fmtDisk(s.diskAvail))", color: warn(s.diskPct))
            RatePair(a: "↓ \(fmtRate(s.down))", b: "↑ \(fmtRate(s.up))", colorA: Tint.green.color, colorB: Tint.orange.color)
            DenseRow(label: link.label, value: link.value, extra: link.extra)
            if let percentage = p.percent {
                DenseRow(label: "电池", value: signedWatts(p.batteryWatts), extra: "\(percentage)%", color: batteryColor(p.batteryWatts))
                DenseRow(label: "整机", value: watts(p.systemWatts), extra: batteryTime(p))
            } else {
                DenseRow(label: "整机", value: watts(p.systemWatts), extra: thermalText(s.thermal))
                DenseRow(label: "负载", value: String(format: "%.2f", s.load[0]), extra: "开机 \(uptimeText(s.uptime))")
            }
        }
        .font(.system(size: 10, design: .rounded))
        .monospacedDigit()
        .lineLimit(1)
    }
}

struct MediumDenseView: View {
    @ObservedObject var m: Monitor
    var body: some View {
        let s = m.s
        VStack(spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(m.host.uppercased()).font(.system(size: 11, weight: .bold)).foregroundStyle(Tint.red.color)
                Spacer(minLength: 8)
                Text(clockFormatter.string(from: s.time)).font(.system(size: 11, weight: .bold, design: .rounded))
            }
            .frame(height: 16)
            .padding(.trailing, Layout.buttonReserve)
            HStack(alignment: .top, spacing: 7) {
                chipColumn(s).frame(maxWidth: .infinity)
                Rectangle().fill(Color.primary.opacity(0.1)).frame(width: 0.5)
                linkColumn(s).frame(maxWidth: .infinity)
            }
        }
        .font(.system(size: 10, design: .rounded))
        .monospacedDigit()
        .lineLimit(1)
    }

    private func chipColumn(_ s: Snapshot) -> some View {
        VStack(spacing: 1.5) {
            DenseRow(label: "CPU", value: percent(s.cpu), extra: "\(celsius(s.cpuTemp)) · 负载 \(String(format: "%.1f", s.load[0]))", color: warn(s.cpu))
            MiniCores(values: s.cores, kinds: m.coreKinds).frame(height: 12)
            if s.eMHz == nil && s.pMHz == nil {
                DenseRow(label: "占用", value: "用户 \(percent(s.cpuUser))", extra: "系统 \(percent(s.cpuSys))")
            } else {
                DenseRow(label: "频率", value: "E \(s.eMHz.map { String(format: "%.2f", $0 / 1000) } ?? "—")", extra: "P \(gigahertz(s.pMHz))")
            }
            DenseRow(label: "GPU", value: percent(s.gpu), extra: "\(watts(s.gpuWatts)) · \(celsius(s.gpuTemp))", color: warn(s.gpu ?? 0))
            DenseRow(label: "内存", value: "\(gigabytes(s.memUsed))/\(s.memTotal >> 30) GB", extra: "压力\(pressureText(s.pressure))", color: pressureColor(s.pressure))
            DenseRow(label: "交换", value: fmtBytes(Double(s.swap)), extra: "压缩 \(gigabytes(s.memCompressed)) GB")
            DenseRow(label: "磁盘", value: percent(s.diskPct), extra: "余 \(fmtDisk(s.diskAvail))", color: warn(s.diskPct))
            RatePair(a: "读 \(fmtRate(s.diskRead))", b: "写 \(fmtRate(s.diskWrite))", colorA: Tint.blue.color, colorB: Tint.purple.color)
        }
    }

    private func linkColumn(_ s: Snapshot) -> some View {
        let p = s.power, link = linkSummary(s)
        return VStack(spacing: 1.5) {
            RatePair(a: "↓ \(fmtRate(s.down))", b: "↑ \(fmtRate(s.up))", colorA: Tint.green.color, colorB: Tint.orange.color)
            DenseRow(label: link.label, value: link.value, extra: link.extra)
            if s.linkMbps == nil, let w = s.wifi {
                DenseRow(value: "\(w.generation) · \(w.band)", extra: "信道 \(w.channel)/\(w.width)M")
            } else {
                DenseRow(label: "网关", value: s.router ?? "—")
            }
            DenseRow(label: "IP", value: s.ip ?? "—", extra: s.interface ?? "")
            if let percentage = p.percent {
                DenseRow(label: "电池", value: signedWatts(p.batteryWatts), extra: "\(percentage)% · \(batteryTime(p))", color: batteryColor(p.batteryWatts))
                DenseRow(label: "整机", value: watts(p.systemWatts), extra: p.onAC ? "输入 \(watts(p.inputWatts))" : "电池 \(celsius(p.temperature))")
                DenseRow(label: "健康", value: p.health.map { "\($0)%" } ?? "—", extra: "循环 \(p.cycles.map(String.init) ?? "—") 次")
            } else {
                DenseRow(label: "整机", value: watts(p.systemWatts), extra: thermalText(s.thermal))
                DenseRow(label: "开机", value: uptimeText(s.uptime))
                DenseRow(label: "负载", value: s.load.map { String(format: "%.2f", $0) }.joined(separator: " "))
            }
            DenseRow(label: "进程", value: s.processes.first?.name ?? "—", extra: s.processes.first.map { String(format: "%.0f%%", $0.cpu) } ?? "", longValue: true)
        }
    }
}

struct WidgetView: View {
    @ObservedObject var m: Monitor
    @AppStorage("size") private var sizeRaw = WidgetSize.l.rawValue
    @AppStorage("full") private var full = true
    @AppStorage("theme") private var theme = ""
    @AppStorage("interval") private var interval = 1.0
    @AppStorage("autostart") private var autostart = true
    @Environment(\.colorScheme) private var scheme
    @State private var dragStart: (mouse: NSPoint, origin: NSPoint)? = nil

    var size: WidgetSize { WidgetSize(rawValue: sizeRaw) ?? .l }
    var background: Color { scheme == .dark ? Color(red: 0.11, green: 0.11, blue: 0.118) : .white }

    var body: some View {
        let dims = size.dims(full: full)
        let dense = full && size != .l // 小、中的复杂版内边距收紧一点
        Group {
            switch (size, full) {
            case (.s, false): SmallView(m: m)
            case (.s, true): SmallDenseView(m: m)
            case (.m, false): MediumView(m: m)
            case (.m, true): MediumDenseView(m: m)
            case (.l, false): LargeView(m: m)
            case (.l, true): HugeView(m: m)
            }
        }
        .padding(dense ? 12 : 14)
        .frame(width: dims.width, height: dims.height)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(background))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5))
        .overlay(alignment: .topTrailing) { ModeButton(full: $full).padding(.top, dense ? 7 : 9).padding(.trailing, 6) }
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .compositingGroup() // 阴影只跟卡片轮廓走，不要套到每个文字上
        .shadow(color: .black.opacity(scheme == .dark ? 0.45 : 0.16), radius: 9, x: 0, y: 3)
        .padding(Layout.margin)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { sizeRaw = size.next.rawValue }
        .gesture(DragGesture(minimumDistance: 2).onChanged { _ in
            guard let win = AppDelegate.shared.panel else { return }
            let mouse = NSEvent.mouseLocation
            if dragStart == nil { dragStart = (mouse, win.frame.origin) }
            if let s = dragStart {
                win.setFrameOrigin(NSPoint(x: s.origin.x + mouse.x - s.mouse.x, y: s.origin.y + mouse.y - s.mouse.y))
            }
        }.onEnded { _ in dragStart = nil; AppDelegate.shared.dragEnded() })
        .contextMenu {
            Picker("尺寸", selection: $sizeRaw) { ForEach(WidgetSize.allCases, id: \.rawValue) { Text($0.name).tag($0.rawValue) } }
            Picker("版本", selection: $full) { Text("简易版").tag(false); Text("复杂版").tag(true) }
            Picker("外观", selection: $theme) { Text("跟随系统").tag(""); Text("浅色").tag("light"); Text("深色").tag("dark") }
            Picker("刷新间隔", selection: $interval) { Text("1 秒").tag(1.0); Text("2 秒").tag(2.0); Text("5 秒").tag(5.0) }
            Divider()
            Toggle("登录时自动启动", isOn: $autostart)
            Divider()
            Button("退出 SysPulse") { NSApp.terminate(nil) }
        }
        .onChange(of: sizeRaw) { _ in AppDelegate.shared.resize() }
        .onChange(of: full) { _ in AppDelegate.shared.resize() }
        .onChange(of: theme) { t in AppDelegate.applyTheme(t) }
        .onChange(of: interval) { v in m.start(interval: v) }
        .onChange(of: autostart) { v in LoginItem.set(v) }
    }
}

enum Layout {
    static let margin: CGFloat = 12        // 窗口比卡片每边多出的阴影空间
    static let buttonReserve: CGFloat = 24 // 各版式首行右侧留给切换按钮的宽度
}

// MARK: - 开机自启（写入 ~/Library/LaunchAgents）

enum LoginItem {
    static let label = "com.syspulse.widget"
    static var url: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(label).plist") }
    /// 从安装镜像或系统的临时隔离目录里运行时，这个路径以后就没了
    static var isTemporaryLocation: Bool {
        let bundle = Bundle.main.bundleURL
        if bundle.path.contains("/AppTranslocation/") { return true }
        return (try? bundle.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly == true
    }
    static func set(_ on: Bool) {
        if on {
            guard !isTemporaryLocation, let exe = Bundle.main.executablePath else { return }
            let plist: [String: Any] = ["Label": label, "ProgramArguments": [exe], "RunAtLoad": true, "ProcessType": "Interactive"]
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            (plist as NSDictionary).write(to: url, atomically: true)
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

// MARK: - 窗口：无边框、固定在桌面层（壁纸之上、所有窗口之下）

final class WidgetPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// 组件平时不是当前窗口，按钮要第一下点击就生效
final class WidgetHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    static var shared: AppDelegate!
    static let desktopLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
    var panel: WidgetPanel!
    let monitor = Monitor()
    /// 组件贴着哪个角。只在启动和拖动时更新，所以来回切换版本能回到原位
    private var anchor = (x: CGFloat(0), y: CGFloat(0), right: true, top: true)
    private var sink: DispatchWorkItem?

    /// 1.x 的尺寸有 s/m/l/xl；现在是 s/m/l 加「简易版/复杂版」
    static func migrateSettings(_ d: UserDefaults) {
        if d.string(forKey: "size") == "xl" {
            d.set("l", forKey: "size"); d.set(true, forKey: "full")
        } else if d.string(forKey: "size") == "l" && d.object(forKey: "full") == nil {
            d.set(false, forKey: "full")
        }
        if d.object(forKey: "size") == nil { d.set("l", forKey: "size") }
        if d.object(forKey: "full") == nil { // 默认复杂版；屏幕放不下时给简易版
            let needed = WidgetSize.l.dims(full: true).height + Layout.margin * 2
            d.set((NSScreen.main?.visibleFrame.height ?? 0) >= needed, forKey: "full")
        }
    }

    static func applyTheme(_ t: String) {
        NSApp.appearance = t == "light" ? NSAppearance(named: .aqua) : t == "dark" ? NSAppearance(named: .darkAqua) : nil
    }

    /// 把窗口位置限制在屏幕可用区域内；放不下时优先保证顶部可见
    static func clamp(_ o: NSPoint, _ size: NSSize, _ area: NSRect) -> NSPoint {
        NSPoint(x: min(max(area.minX, o.x), area.maxX - size.width), y: min(max(area.minY, o.y), area.maxY - size.height))
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.shared = self
        // 只保留一个实例
        let mine = NSRunningApplication.current
        if NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "").contains(where: { $0 != mine }) {
            NSApp.terminate(nil); return
        }
        NSApp.setActivationPolicy(.accessory) // 不显示 Dock 图标
        if LoginItem.isTemporaryLocation { // 直接在安装镜像里打开了
            let alert = NSAlert()
            alert.messageText = "请先把 SysPulse 拖到「应用程序」文件夹"
            alert.informativeText = "现在是从安装镜像或临时位置打开的。拖过去以后，从「应用程序」里再打开一次就好。"
            alert.addButton(withTitle: "好")
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
            NSApp.terminate(nil); return
        }
        let d = UserDefaults.standard
        AppDelegate.migrateSettings(d)
        AppDelegate.applyTheme(d.string(forKey: "theme") ?? "")
        if d.object(forKey: "autostart") == nil { d.set(true, forKey: "autostart") }
        LoginItem.set(d.bool(forKey: "autostart"))

        let p = WidgetPanel(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = AppDelegate.desktopLevel
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.contentView = WidgetHostingView(rootView: WidgetView(m: monitor))
        panel = p

        // 只恢复中心仍在某块屏幕上的位置（拔掉外接屏后旧坐标会落在屏幕外），否则放到右上角
        let size = windowSize()
        let restored = d.string(forKey: "origin").map { NSRect(origin: NSPointFromString($0), size: size) }
        if let r = restored, let screen = NSScreen.screens.first(where: { $0.visibleFrame.contains(NSPoint(x: r.midX, y: r.midY)) }) {
            p.setFrame(NSRect(origin: AppDelegate.clamp(r.origin, size, screen.visibleFrame), size: size), display: false)
        } else if let area = NSScreen.main?.visibleFrame {
            let corner = NSPoint(x: area.maxX - size.width - 16, y: area.maxY - size.height - 16)
            p.setFrame(NSRect(origin: AppDelegate.clamp(corner, size, area), size: size), display: false)
        }
        updateAnchor()
        saveOrigin()
        p.orderFrontRegardless()
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        if !d.bool(forKey: "welcomed") { // 第一次打开时浮到最前面几秒
            d.set(true, forKey: "welcomed")
            flash(6)
        }
    }

    /// 组件平时在所有窗口下面；运行中又双击应用时，让它浮上来一会儿
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        flash(4)
        return false
    }

    func flash(_ seconds: Double) {
        guard let p = panel else { return }
        sink?.cancel()
        p.level = .floating
        p.orderFrontRegardless()
        let work = DispatchWorkItem { p.level = AppDelegate.desktopLevel; p.orderFrontRegardless() }
        sink = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    @objc func screensChanged() { resize() }

    func windowSize() -> NSSize {
        let dims = WidgetSize.current.dims(full: WidgetSize.currentFull)
        return NSSize(width: dims.width + Layout.margin * 2, height: dims.height + Layout.margin * 2)
    }

    func updateAnchor() {
        guard let p = panel, let area = (p.screen ?? NSScreen.main)?.visibleFrame else { return }
        let f = p.frame
        let right = f.midX > area.midX, top = f.midY > area.midY
        anchor = (right ? f.maxX : f.minX, top ? f.maxY : f.minY, right, top)
    }

    func dragEnded() {
        updateAnchor()
        saveOrigin()
    }

    /// 靠哪个角就固定哪个角：放在右上角的组件换尺寸后仍贴着右上角
    func resize() {
        guard let p = panel else { return }
        let size = windowSize()
        var origin = NSPoint(x: anchor.right ? anchor.x - size.width : anchor.x, y: anchor.top ? anchor.y - size.height : anchor.y)
        let corner = NSPoint(x: anchor.x + (anchor.right ? -1 : 1), y: anchor.y + (anchor.top ? -1 : 1))
        if let screen = NSScreen.screens.first(where: { $0.visibleFrame.contains(corner) }) ?? NSScreen.main {
            origin = AppDelegate.clamp(origin, size, screen.visibleFrame)
        }
        p.setFrame(NSRect(origin: origin, size: size), display: true)
        saveOrigin()
    }

    func saveOrigin() {
        guard let p = panel else { return }
        UserDefaults.standard.set(NSStringFromPoint(p.frame.origin), forKey: "origin")
    }
}

@main
@MainActor
struct SysPulseMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
