import Foundation
@testable import ShojiCore

let usage = """
usage: dev <command>
  selftest [<subject> ...]  test shoji's logic on a simulated window system
  bench                     measure single Accessibility calls for each open app;
                            unless shoji is running, also moves, hides and
                            activates the open apps
subjects: \(selfTestSubjects.map(\.name).joined(separator: " "))
"""

readEnvironmentFlags()
let arguments = CommandLine.arguments.dropFirst()
switch arguments.first {
case "selftest":
    if profileEnabled { Profiler.start() }
    exit(runSelfTest(Array(arguments.dropFirst())))
case "bench" where arguments.count == 1:
    exit(runAXBench())
case "-h", "--help":
    print(usage)
default:
    log(usage)
    exit(2)
}
