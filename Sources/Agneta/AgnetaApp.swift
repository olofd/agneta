// Agneta: a menu bar app. No Dock icon (LSUIElement); the glass panel lives
// under the linked-rings symbol beside the clock (StatusItemController).
import AppKit
import SwiftUI
import os

@main
struct AgnetaApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        // All windows are AppKit (StatusItemController, WindowPresenter); SwiftUI needs one scene.
        Settings { EmptyView() }
            // Its main menu's keys still work while an Agneta window is in front: ⌘, opens Agneta's Settings (not this
            // empty scene), and ⌘Q asks about running tasks first, as Quit in the panel does.
            .commands {
                CommandGroup(replacing: .appSettings) {
                    Button("Settings…") { WindowPresenter.shared.showSettings(delegate.model) }
                        .keyboardShortcut(",")
                }
                CommandGroup(replacing: .appTermination) {
                    Button("Quit Agneta") { WindowPresenter.shared.quit(delegate.model) }
                        .keyboardShortcut("q")
                }
            }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    private var statusItem: StatusItemController?
    private var presentation = PresentationInbox()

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
            } else if model.accounts.isEmpty, model.canAddProviders {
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
