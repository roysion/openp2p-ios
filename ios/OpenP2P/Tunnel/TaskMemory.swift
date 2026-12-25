import Darwin
import Foundation

/// How much memory this process is actually holding.
///
/// A Network Extension runs under a memory cap that is much lower than the
/// containing app's, and going over it is a jetsam kill: no crash report, no
/// `stopTunnel` callback, nothing but a tunnel that goes grey. That failure is
/// indistinguishable from a hang unless the numbers are on the record, so every
/// step of the tunnel start writes them into the diagnostics trace.
enum TaskMemory {

    struct Usage {
        var residentBytes: UInt64
        var peakBytes: UInt64
    }

    static func current() -> Usage? {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(
            MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer -> kern_return_t in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return Usage(residentBytes: UInt64(info.resident_size),
                     peakBytes: UInt64(info.resident_size_max))
    }

    /// `18.4MB/23.1MB` - current resident over peak, or `?` when the kernel will
    /// not tell us.
    static func summary() -> String {
        guard let usage = current() else { return "?" }
        return String(format: "%.1f/%.1fMB",
                      Double(usage.residentBytes) / 1_048_576.0,
                      Double(usage.peakBytes) / 1_048_576.0)
    }
}
