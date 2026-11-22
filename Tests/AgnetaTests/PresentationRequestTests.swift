import Foundation
import Testing

@testable import Agneta

@Suite struct PresentationRequestTests {
    @Test func presentsPanelAndAppSettings() throws {
        for scheme in ["agneta", "agneta-dev"] {
            #expect(PresentationRequest(url: try #require(URL(string: "\(scheme)://open"))) == .panel)
            #expect(PresentationRequest(url: try #require(URL(string: "\(scheme)://open?view=apps"))) == .apps)
        }
    }
    @Test func rejectsActionsAndAmbiguousOrForeignURLs() throws {
        for value in [
            "https://open?view=apps", "agneta://other", "agneta://open/run", "agneta://open?grant=all",
            "agneta://open?view=apps&removeAccess=true", "agneta://open?view=apps&view=panel",
            "agneta://user@open?view=apps", "agneta://open:47321?view=apps", "agneta://open#grant",
            "agneta://open?view=uninstall", "agneta://open?view=apps&token=secret"
        ] {
            #expect(PresentationRequest(url: try #require(URL(string: value))) == nil)
        }
    }
    @Test func preservesNavigationThatArrivesBeforeLaunchAndIgnoresUnknownActions() throws {
        var inbox = PresentationInbox()
        #expect(inbox.receive([try #require(URL(string: "agneta://open?view=apps"))]) == nil)
        #expect(inbox.receive([try #require(URL(string: "agneta://open?grant=all"))]) == nil)
        #expect(inbox.start() == .apps)
        #expect(inbox.start() == nil)
        #expect(inbox.receive([try #require(URL(string: "agneta://open"))]) == .panel)
    }

}
