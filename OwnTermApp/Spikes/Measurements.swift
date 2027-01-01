import Darwin
import Foundation

/// The app's memory footprint: the figure iOS holds against the app's memory limit, and the
/// one Xcode's memory gauge shows.
enum MemoryFootprint {
    static func current() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : nil
    }

    static func format(_ bytes: UInt64) -> String {
        bytes.formatted(.byteCount(style: .memory))
    }
}

enum Device {
    /// Hardware identifier, such as `iPhone18,4`.
    static var model: String {
        var system = utsname()
        uname(&system)
        return withUnsafeBytes(of: &system.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}
