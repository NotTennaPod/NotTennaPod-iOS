import Foundation

/// The argument lists of the seeded and real-time suites: every seed and case by default (FULL), or with
/// `NTP_SEEDS=short` the short set each suite names, for a change's own run, SHORT and MEDIUM (docs/TESTING.md "Test tiers").
/// A short set samples other libraries and combinations; it is a different experiment, not the full one made smaller.
enum TestSeeds {
    static let short = ProcessInfo.processInfo.environment["NTP_SEEDS"] == "short"

    /// `all`, or `subset` under `NTP_SEEDS=short`.
    static func pick<T>(_ all: [T], short subset: [T]) -> [T] { short ? subset : all }

    /// The oracle witnesses (mutation checks and the oracles' own negative controls) and the large-library scale suite
    /// (`LargeLibraryScaleTests`) run in the full set only (FULL); the short set runs the product checks beside them.
    static let full = !short

    /// A product check and its mutation (`mutated: true`): the mutated case is a witness, run in the full set only.
    static let mutated = pick([false, true], short: [false])

    /// A product check (nil) and its faults: the faulted cases are witnesses, run in the full set only.
    static func faults<T>(_ faults: [T]) -> [T?] { pick([nil] + faults.map { Optional($0) }, short: [nil]) }
}
