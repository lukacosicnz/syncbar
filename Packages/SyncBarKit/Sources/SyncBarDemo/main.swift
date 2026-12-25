import Foundation
import SyncBarUI

let arguments = Array(CommandLine.arguments.dropFirst())
let environment = ProcessInfo.processInfo.environment
// As an askpass program the first argument is ssh's question, hence the variables.
if arguments.first == "drive" || environment["SYNCBAR_DRIVE"] != nil { Driver.main(arguments) }
if environment["SYNCBAR_ASKPASS"] != nil { SyncBarMain.run() }
if arguments.first == "cost" { Meter.main(arguments) }
Stage.main(arguments)
