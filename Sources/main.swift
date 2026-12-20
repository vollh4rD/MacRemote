import Cocoa

// MacRemote: a menu-bar app that lets a phone pick a Mac app, see its window,
// and send text, keys, taps and scrolls to it over a small local web server.

let appDelegate = AppDelegate()
let application = NSApplication.shared
application.setActivationPolicy(.accessory)
application.delegate = appDelegate
application.run()
