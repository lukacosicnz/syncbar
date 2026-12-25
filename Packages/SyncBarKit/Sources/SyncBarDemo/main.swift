import Foundation
import SyncBarUI

let arguments = Array(CommandLine.arguments.dropFirst())
// As an askpass program the first argument is ssh's question, hence the variable.
if arguments.first == "drive" || ProcessInfo.processInfo.environment["SYNCBAR_DRIVE"] != nil { Driver.main(arguments) }
if arguments.first == "cost" { Meter.main(arguments) }
Stage.main(arguments)
