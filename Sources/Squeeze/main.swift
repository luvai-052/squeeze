import AppKit

Prefs.register()

let argv = CommandLine.arguments
if argv.count > 1, CLI.commands.contains(argv[1].lowercased()) {
    exit(CLI.main(Array(argv.dropFirst())))
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // menu bar only, no Dock icon
app.run()
