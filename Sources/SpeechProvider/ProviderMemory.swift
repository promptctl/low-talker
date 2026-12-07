#if os(iOS) && !targetEnvironment(simulator)
import Darwin
import os
#endif

/// The allowance belongs to the running iOS extension. Simulator or host RAM
/// cannot establish whether a device can keep the resident checkpoint alive.
enum ProviderMemory {
    static func sample(_ stage: String) {
        #if os(iOS) && !targetEnvironment(simulator)
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
        let capacity = Int(count)
        let result = withUnsafeMutablePointer(to: &info) { storage in
            storage.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        let log = Logger(subsystem: "ai.promptctl.low-talker", category: "system-speech")
        guard result == KERN_SUCCESS else { log.error("provider_memory_unavailable status=\(result)"); return }
        let available = os_proc_available_memory()
        log.info("provider_memory stage=\(stage, privacy: .public) footprint_bytes=\(info.phys_footprint) peak_bytes=\(info.ledger_phys_footprint_peak) remaining_bytes=\(available)")
        #endif
    }
}
