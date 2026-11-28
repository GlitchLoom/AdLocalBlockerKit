import Foundation
import Darwin

/// Reads the memory footprint of the current process.
///
/// Network extensions are killed by jetsam when they exceed a memory limit that Apple does not
/// document (historically in the tens of megabytes for Packet Tunnel providers). The tunnel
/// reports this value in `TunnelStatus` so the limit can be observed on real devices.
public enum MemoryFootprint {
    /// The process's `phys_footprint`: the metric iOS uses for the extensions' (jetsam) memory
    /// limit, and the same value Xcode's memory gauge shows. Memory-mapped list files that are
    /// clean and file-backed do not count towards it.
    ///
    /// - Returns: The footprint in bytes, or 0 if `task_info` fails.
    public static func current() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }
}
