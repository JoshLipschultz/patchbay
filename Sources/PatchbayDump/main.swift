import Foundation
import RoutingKit
import RoutingKitHAL

// patchbay-dump                 print devices, active apps and findings
// patchbay-dump --watch SECONDS also print every event for that long
// patchbay-dump --processes     list every audio client process

let arguments = CommandLine.arguments
let initial = HALReader.snapshot()
print(TextReport.render(initial))

if arguments.contains("--processes") {
    print("\nProcesses")
    for g in AppGrouping.groups(in: initial) {
        print("  \(g.name) [\(g.kind)]")
        for p in g.processes {
            var flags: [String] = []
            if p.isRunningOutput { flags.append("out") }
            if p.isRunningInput { flags.append("in") }
            print("    pid \(p.pid) \(p.bundleID ?? "-") \(flags.joined(separator: ","))  \(p.executablePath ?? "?")")
        }
    }
}

/// Holds the previous snapshot between monitor callbacks, which all arrive on one serial queue.
final class Watcher: @unchecked Sendable {
    private var last: RoutingSnapshot
    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    init(_ initial: RoutingSnapshot) { last = initial }

    func handle(_ new: RoutingSnapshot) {
        for e in EventDeriver.diff(from: last, to: new, ownChanges: []) {
            print("\(formatter.string(from: e.time))  [\(e.kind.rawValue)] \(e.summary)"
                  + " · cause: \(e.cause ?? "unknown") (\(e.confidence.rawValue))")
        }
        last = new
    }
}

if let i = arguments.firstIndex(of: "--watch"), i + 1 < arguments.count, let seconds = Double(arguments[i + 1]) {
    print("\nWatching for \(seconds) s")
    setvbuf(stdout, nil, _IOLBF, 0)
    let watcher = Watcher(initial)
    let monitor = HALMonitor { watcher.handle($0) }
    monitor.start()
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
        monitor.stop()
        exit(0)
    }
    dispatchMain()
}
