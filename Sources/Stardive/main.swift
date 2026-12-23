import AppKit
import StardiveCore

let arguments = Array(CommandLine.arguments.dropFirst())

switch arguments.first {
case "mcp":
    await MCPCommand.run(Array(arguments.dropFirst()))
case "run":
    await RunCommand.run(Array(arguments.dropFirst()))
case "claude-code":
    await ClaudeCodeCommand.run(Array(arguments.dropFirst()))
case "approval-eval":
    await ApprovalEvalCommand.run(Array(arguments.dropFirst()))
case "act":
    await ActCommand.run(Array(arguments.dropFirst()))
case "sandbox-settings":
    print(String(decoding: ClaudeCommand.scriptSettings.lineData, as: UTF8.self), terminator: "")
case "settle-bench":
    await SettleBenchCommand.run(Array(arguments.dropFirst()))
case "cursor-tour":
    CursorTourCommand.run(Array(arguments.dropFirst()))
case "overlay-test":
    OverlayTestCommand.run(Array(arguments.dropFirst()))
case let command? where !command.hasPrefix("-"):
    print("unknown command \(command)")
    exit(2)
default:
    for line in DiveMigration.run() { StardiveLog.shared.write("migrate", line) }
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
