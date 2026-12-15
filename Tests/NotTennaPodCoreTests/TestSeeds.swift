import Foundation

/// Changes sample seeds. A release uses the same sample plus every oracle witness
/// and the large-library checks in the selected suites. FULL runs every case.
enum TestSeeds {
    private static let mode = ProcessInfo.processInfo.environment["NTP_SEEDS"]
    static let short = mode == "short" || mode == "release"

    static func pick<T>(_ all: [T], short subset: [T]) -> [T] { short ? subset : all }

    /// Negative controls, mutation witnesses and the 50,000-episode library.
    static let full = mode != "short"
    static let mutated = full ? [false, true] : [false]
    static func faults<T>(_ faults: [T]) -> [T?] { full ? [nil] + faults.map { Optional($0) } : [nil] }
}
