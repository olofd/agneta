// Agneta: a menu bar app. No Dock icon (LSUIElement); the glass panel lives
// under the linked-rings symbol beside the clock (StatusItemController).
import AppKit
import os

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static func main() {
        // AppKit already owns every window. A SwiftUI Settings scene would register a second Settings window
        // that macOS can open even though Agneta's own Settings commands go through WindowPresenter.
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        delegate.installMainMenu(for: application)
        withExtendedLifetime(delegate) { application.run() }
    }

    let model = AppModel()
    private var statusItem: StatusItemController?
    private var presentation = PresentationInbox()

    private func installMainMenu(for application: NSApplication) {
        let main = NSMenu()
        func submenu(_ title: String) -> NSMenu {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: title)
            item.submenu = menu
            main.addItem(item)
            return menu
        }

        let app = submenu("Agneta")
        app.addItem(withTitle: "About Agneta", action: #selector(showAbout), keyEquivalent: "").target = self
        app.addItem(.separator())
        app.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: ",").target = self
        app.addItem(.separator())
        app.addItem(withTitle: "Hide Agneta", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(
            withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h"
        ).keyEquivalentModifierMask = [.command, .option]
        app.addItem(
            withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Quit Agneta", action: #selector(quit), keyEquivalent: "q").target = self

        // These actions go to the first responder, including SwiftUI text fields hosted in the windows.
        let edit = submenu("Edit")
        edit.addItem(withTitle: "Undo", action: NSSelectorFromString("undo:"), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: NSSelectorFromString("redo:"), keyEquivalent: "z")
            .keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let window = submenu("Window")
        window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        window.addItem(.separator())
        window.addItem(
            withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: ""
        )
        application.mainMenu = main
        application.windowsMenu = window
    }

    @objc private func showAbout() { WindowPresenter.shared.showSettings(model, section: .about) }
    @objc private func showSettings() { WindowPresenter.shared.showSettings(model) }
    @objc private func quit() { WindowPresenter.shared.quit(model) }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // A menu bar app has no windows most of the time, which macOS reads as idle: Automatic Termination ended
        // Agneta about 5 s after a launch with no window open, taking apps' tasks with it.
        ProcessInfo.processInfo.disableAutomaticTermination("Agneta serves apps from the menu bar")
        if Snapshots.runIfRequested(model) { return }
        // Before anything starts: run from its disk image, Agneta offers to move to Applications and quits to open there.
        if MoveToApplications.offerIfNeeded(model) { return }
        statusItem = StatusItemController(model: model)
        Task {
            await model.start()
            model.updates.start(model)
            if let destination = presentation.start() {
                present(destination)
            } else if !model.backgroundLaunch, model.accounts.isEmpty, model.canAddProviders {
                // Not while its data can't be opened: the panel says so, and nothing set up now could be saved.
                WindowPresenter.shared.showWelcome(model)
            }
        }
    }

    /// Presentation only: any page or program can send a URL; none can change a grant or setting through it.
    func application(_ application: NSApplication, open urls: [URL]) {
        model.log.log("opened-by-url", ["scheme": .string(urls.first?.scheme ?? "")])
        if let destination = presentation.receive(urls) { present(destination) }
    }

    /// Someone with no provider yet gets Welcome, however Agneta was opened: the website's Open Agneta and an app's
    /// install flow both open `agneta://open`. Otherwise what the URL names comes in front quietly (bringForward).
    private func present(_ destination: PresentationRequest) {
        if model.accounts.isEmpty {
            WindowPresenter.shared.showWelcome(model)
            return
        }
        switch destination {
        case .panel: statusItem?.open(quiet: true)
        case .apps: WindowPresenter.shared.showSettings(model, section: .apps, quiet: true)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Every quit comes here (the menu, Sparkle, a logout, AppleScript). The engines stop off the main actor, and
        // the answer goes back as a run-loop block: AppKit waits for it in a nested loop that may sit inside a
        // main-queue job, where neither main-actor work nor the main queue can run. Waiting on the main actor here hung
        // the menu's Quit forever. Should stopping hang, Agneta quits after 10 s anyway.
        let rest = model.beginStopping()
        let answered = OSAllocatedUnfairLock(initialState: false)
        @Sendable func answer() {
            guard
                answered.withLock({ done in
                    defer { done = true }; return !done
                })
            else { return }
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                MainActor.assumeIsolated { NSApplication.shared.reply(toApplicationShouldTerminate: true) }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
        Task.detached {
            await rest(); answer()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) { answer() }
        return .terminateLater
    }
}
