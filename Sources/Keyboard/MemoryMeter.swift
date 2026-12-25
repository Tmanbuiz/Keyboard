import Foundation
import Darwin

/// Measures where the keyboard's memory goes, for the diagnostic report in ⚙︎. It records megabytes and
/// screen names only, never anything typed. Each part is measured as the change in memory while that part
/// did its work, so the figures are close estimates rather than exact sizes.
enum MemoryMeter {
    enum Part { case dictionaries, emoji, spellChecker, handwriting }

    private static let lock = NSLock()
    private static var growth: [Part: Int64] = [:]
    /// Live heap given back by keyboard copies that went off screen and freed their keys and panels.
    private static var freedByHiding: Int64 = 0
    /// Memory in use when the first keyboard screen loaded in this process.
    private static var startBytes: UInt64?
    /// The screen shown since the last noteScreen call, and this process's highest memory at that call.
    private static var shownScreen: String?
    private static var lastPeak: UInt64 = 0
    /// For each screen, the most memory seen while it was shown, in megabytes: any new high the process
    /// reached on it (caught by iOS's own peak figure, even between checks) and the memory in use when it was left.
    private static var screenPeaks: [String: Int] = [:]

    /// iOS's memory accounting for this keyboard process.
    private static func taskInfo() -> task_vm_info_data_t? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { raw in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), raw, &count)
            }
        }
        return result == KERN_SUCCESS ? info : nil
    }

    /// Memory iOS counts against this keyboard's limit, in bytes.
    static var footprint: UInt64 { taskInfo()?.phys_footprint ?? 0 }

    /// The most memory this process has used since it started, in bytes. iOS keeps this figure itself,
    /// so a short spike between two checks is still caught.
    static var peakFootprint: UInt64 {
        guard let info = taskInfo() else { return 0 }
        return max(UInt64(max(info.ledger_phys_footprint_peak, 0)), info.phys_footprint)
    }

    /// Memory region tags from <mach/vm_statistics.h>, by name so the compiler checks every value.
    private static let heapTags: Set<Int32> = [
        VM_MEMORY_MALLOC, VM_MEMORY_MALLOC_SMALL, VM_MEMORY_MALLOC_LARGE, VM_MEMORY_MALLOC_HUGE, VM_MEMORY_REALLOC,
        VM_MEMORY_MALLOC_TINY, VM_MEMORY_MALLOC_LARGE_REUSABLE, VM_MEMORY_MALLOC_LARGE_REUSED, VM_MEMORY_MALLOC_NANO,
        VM_MEMORY_MALLOC_MEDIUM]
    private static let drawnTags: Set<Int32> = [
        VM_MEMORY_COREGRAPHICS, VM_MEMORY_LAYERKIT, VM_MEMORY_CGIMAGE, VM_MEMORY_COREGRAPHICS_DATA,
        VM_MEMORY_COREGRAPHICS_SHARED, VM_MEMORY_COREGRAPHICS_FRAMEBUFFERS, VM_MEMORY_COREGRAPHICS_BACKINGSTORES,
        VM_MEMORY_COREGRAPHICS_XALLOC, VM_MEMORY_COREIMAGE, VM_MEMORY_IMAGEIO, VM_MEMORY_COREUI,
        VM_MEMORY_COREUI_CACHED_IMAGE_DATA]
    private static let surfaceTags: Set<Int32> = [VM_MEMORY_IOSURFACE, VM_MEMORY_IOACCELERATOR]

    /// Splits the memory in use by kind, from iOS's own record of each memory region: heap (objects, word
    /// lists and text), graphics (keys, emoji and images drawn for the screen) and the rest (mostly system
    /// frameworks' own data, such as Apple's spell checker or text recognition). It lists the top-level
    /// regions only, about a millisecond's work, and runs only for the report and at a memory warning,
    /// never on a key press.
    static func kinds() -> (heap: UInt64, graphics: UInt64, other: UInt64) {
        guard let info = taskInfo() else { return (0, 0, 0) }
        let page = UInt64(getpagesize())
        var heap: UInt64 = 0, drawn: UInt64 = 0, surfaces: UInt64 = 0
        var address: vm_address_t = 0
        for _ in 0..<100_000 {
            var region = vm_region_submap_info_data_64_t()
            var count = mach_msg_type_number_t(MemoryLayout<vm_region_submap_info_data_64_t>.size / MemoryLayout<natural_t>.size)
            // Depth 0 lists the top level only. Heap and graphics memory is never inside a submap such as the
            // system's shared libraries, so there is no need to step into one.
            var size: vm_size_t = 0, depth: natural_t = 0
            let result = withUnsafeMutablePointer(to: &region) { pointer in
                pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { raw in
                    vm_region_recurse_64(mach_task_self_, &address, &size, &depth, raw, &count)
                }
            }
            guard result == KERN_SUCCESS else { break }
            if region.is_submap == 0 {
                let tag = Int32(bitPattern: region.user_tag)
                // Pages marked reusable (freed, waiting to be reclaimed) don't count against the limit.
                let dirtied = UInt64(region.pages_dirtied) - min(UInt64(region.pages_reusable), UInt64(region.pages_dirtied))
                let dirty = (dirtied + UInt64(region.pages_swapped_out)) * page
                if heapTags.contains(tag) { heap += dirty }
                else if drawnTags.contains(tag) { drawn += dirty }
                else if surfaceTags.contains(tag) { surfaces += UInt64(region.pages_resident) * page }
            }
            let next = address.addingReportingOverflow(size)
            guard size > 0, !next.overflow else { break }
            address = next.partialValue
        }
        // iOS also charges IOSurfaces and GPU memory to the keyboard through a ledger, and memory the keyboard
        // draws into can appear in both records. The larger figure is used rather than the sum, so graphics
        // is never counted twice; it can read slightly low instead.
        let ledger = UInt64(max(info.ledger_tag_graphics_footprint, 0)) + UInt64(max(info.ledger_tag_graphics_footprint_compressed, 0))
        let total = info.phys_footprint
        let heapPart = min(heap, total)
        let graphics = min(max(drawn + surfaces, ledger), total - heapPart)
        return (heapPart, graphics, total - heapPart - graphics)
    }

    static func markStart() {
        lock.lock(); defer { lock.unlock() }
        if startBytes == nil { startBytes = footprint }
    }

    /// Runs `work` and adds the memory it kept (or freed) to `part`.
    @discardableResult
    static func measure<T>(_ part: Part, _ work: () -> T) -> T {
        let before = footprint
        let result = work()
        let change = Int64(footprint) - Int64(before)
        lock.lock(); growth[part, default: 0] += change; lock.unlock()
        return result
    }

    private static func megabytes(_ bytes: Int64) -> Int { Int(max(bytes, 0) / 1_048_576) }

    /// Credits the screen shown since the last call with the memory it reached, then follows `screen`.
    /// Called the moment the screen changes, when the keyboard closes or the app leaves, and at a memory warning.
    static func noteScreen(_ screen: String) {
        let info = taskInfo()
        let current = info?.phys_footprint ?? 0
        let peak = max(UInt64(max(info?.ledger_phys_footprint_peak ?? 0, 0)), current)
        lock.lock(); defer { lock.unlock() }
        if let shown = shownScreen {
            // A new high for the process was reached while `shown` was on display; otherwise note memory now.
            let reached = peak > lastPeak ? peak : current
            screenPeaks[shown] = max(screenPeaks[shown] ?? 0, megabytes(Int64(reached)))
        }
        lastPeak = max(lastPeak, peak)
        shownScreen = screen
    }

    /// The highest memory this process reached on each screen, in megabytes.
    static var peaksByScreen: [String: Int] { lock.lock(); defer { lock.unlock() }; return screenPeaks }

    /// After "Reset health counter", highs from before the reset no longer count.
    static func resetScreenPeaks() {
        let peak = peakFootprint
        lock.lock(); screenPeaks = [:]; lastPeak = peak; lock.unlock()
    }

    /// For example "used 182 MB (31 MB at start, highest 190 MB) · heap 60 MB · graphics 90 MB · other 32 MB ·
    /// keyboard copies 3 (1 with keys, 1 with dictionaries) · hidden copies freed 20 MB · dictionaries 4 MB ·
    /// emoji 9 MB · spell checker 41 MB · handwriting 0 MB", then the counts that tell where the rest went.
    static func report(_ copies: CopyCensus) -> String {
        lock.lock()
        let parts = growth, start = startBytes, freed = freedByHiding
        let newCopy = newCopies, keys = keyBuilds, hidden = hides, returned = givenBack
        lock.unlock()
        let split = kinds()
        let heap = heapStatistics()
        var text = "used \(megabytes(Int64(footprint))) MB ("
        if let start { text += "\(megabytes(Int64(start))) MB at start, " }
        text += "highest \(megabytes(Int64(peakFootprint))) MB)"
        text += " · heap \(megabytes(Int64(split.heap))) MB · graphics \(megabytes(Int64(split.graphics))) MB · other \(megabytes(Int64(split.other))) MB"
        text += " · keyboard copies \(copies.alive) (\(copies.withKeys) with keys, \(copies.withDictionaries) with dictionaries)"
        text += " · hidden copies freed \(megabytes(freed)) MB"
        text += " · dictionaries \(megabytes(parts[.dictionaries] ?? 0)) MB"
        text += " · emoji \(megabytes(parts[.emoji] ?? 0)) MB"
        text += " · spell checker \(megabytes(parts[.spellChecker] ?? 0)) MB"
        text += " · handwriting \(megabytes(parts[.handwriting] ?? 0)) MB"
        // Whether iOS ever lets old copies go, and what state the ones it keeps are in.
        text += " · copies made \(copies.made), freed \(copies.freed)"
        text += " · in a window \(copies.inWindow), app in background \(copies.appAway), unlinked \(copies.unlinked), oldest \(age(minutes: copies.oldestMinutes))"
        let roots = KeyboardInputView.life.counts
        text += " · root views made \(roots.made) (\(KeyboardInputView.decoded.counts.made) decoded), freed \(roots.freed)"
        text += " · keys alive \(KeyButton.life.alive)"
        // Live heap is what objects use now; the heap figure above also counts freed pieces iOS hasn't taken back.
        text += " · live heap \(megabytes(Int64(heap.inUse))) MB (peak \(megabytes(Int64(heap.peak))) MB)"
        text += " · new copy adds \(tenths(newCopy.average)) MB (\(newCopy.count) measured), its keys \(tenths(keys.average)) MB, hiding frees \(tenths(hidden.average)) MB"
        text += " · given back to iOS \(megabytes(returned)) MB"
        return text
    }

    private static func tenths(_ bytes: Int64) -> String { String(format: "%.1f", Double(bytes) / 1_048_576) }
    private static func age(minutes: Int) -> String { minutes < 120 ? "\(minutes) min" : "\(minutes / 60) h" }

    // MARK: Heap accounting

    /// A running total of one kind of measurement, to report its average.
    struct Running {
        var total: Int64 = 0
        var count = 0
        var average: Int64 { count > 0 ? total / Int64(count) : 0 }
        mutating func add(_ bytes: Int64) { total += bytes; count += 1 }
    }
    private static var newCopies = Running()
    private static var keyBuilds = Running()
    private static var hides = Running()
    /// Free heap pages handed back to iOS, in bytes.
    private static var givenBack: Int64 = 0
    private static var givingBack = false
    private static let reliefQueue = DispatchQueue(label: "com.wiantribe.keyboard.memory", qos: .utility)

    /// Heap in use by live objects, heap taken from iOS (in use plus free pieces), and the most ever in use.
    static func heapStatistics() -> (inUse: UInt64, held: UInt64, peak: UInt64) {
        var stats = malloc_statistics_t()
        malloc_zone_statistics(nil, &stats) // nil sums every heap zone
        return (UInt64(stats.size_in_use), UInt64(stats.size_allocated), UInt64(max(stats.max_size_in_use, stats.size_in_use)))
    }

    /// Heap in use by live objects now, in bytes. About a millisecond; called when a copy is made, shown or hidden.
    static var liveHeap: UInt64 { heapStatistics().inUse }

    /// Heap given back by hidden copies so far. A new copy's own cost adds this back, so other copies freeing
    /// their keys meanwhile doesn't make it look smaller.
    static var hiddenFreedTotal: Int64 { lock.lock(); defer { lock.unlock() }; return freedByHiding }

    static func noteNewCopy(_ bytes: Int64) { lock.lock(); newCopies.add(bytes); lock.unlock() }
    static func noteKeysBuilt(_ bytes: Int64) { lock.lock(); keyBuilds.add(bytes); lock.unlock() }

    /// Records what a copy going off screen freed since `liveBefore`, then hands the free pages back to iOS.
    static func noteHidden(liveBefore: UInt64) {
        let freed = Int64(liveBefore) - Int64(liveHeap)
        lock.lock(); hides.add(freed); freedByHiding += max(freed, 0); lock.unlock()
        giveBackFreeMemory()
    }

    /// Freed heap stays counted against the keyboard's limit until it is handed back, and iOS ends the keyboard
    /// by that count. This hands back whole free pages (a public malloc call), at most every few seconds unless
    /// `now`, off the main thread so typing never waits for it.
    static func giveBackFreeMemory(now: Bool = false) {
        lock.lock()
        if givingBack && !now { lock.unlock(); return }
        givingBack = true
        lock.unlock()
        reliefQueue.asyncAfter(deadline: .now() + (now ? 0 : 2)) {
            let returned = malloc_zone_pressure_relief(nil, 0)
            MemoryMeter.lock.lock()
            MemoryMeter.givenBack += Int64(returned); MemoryMeter.givingBack = false
            MemoryMeter.lock.unlock()
        }
    }
}

/// Counts objects of one kind made and freed in this process, for the memory report.
final class LifeCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var made = 0, freed = 0
    func noteMade() { lock.lock(); made += 1; lock.unlock() }
    func noteFreed() { lock.lock(); freed += 1; lock.unlock() }
    var counts: (made: Int, freed: Int) { lock.lock(); defer { lock.unlock() }; return (made, freed) }
    var alive: Int { let counts = self.counts; return counts.made - counts.freed }
}

/// What the memory report says about the keyboard copies alive in this process.
struct CopyCensus {
    var alive = 0, made = 0, freed = 0, withKeys = 0, withDictionaries = 0
    /// Copies whose view is in a window; copies whose app is in the background; copies iOS no longer links to an app.
    var inWindow = 0, appAway = 0, unlinked = 0
    var oldestMinutes = 0
}

/// Counts keyboard screens alive in memory. iOS normally keeps one; a higher number means old
/// keyboards were never freed, and each one holds its own keys and suggestions.
final class KeyboardInstanceCounter {
    static let life = LifeCounter()
    static var count: Int { life.alive }
    init() { Self.life.noteMade() }
    deinit { Self.life.noteFreed() }
}
