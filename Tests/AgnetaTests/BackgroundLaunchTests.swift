import SwiftUI
import Testing

@testable import Agneta

@MainActor @Suite struct BackgroundLaunchTests {
    @Test func maintenanceReservesTheHostBeforeScheduling() async {
        let model = AppModel()
        model.performMaintenance { await Task.yield() }
        model.performMaintenance { await Task.yield() }
        #expect(model.maintenanceCount == 2)
        for _ in 0..<100 where model.maintenanceCount != 0 { await Task.yield() }
        #expect(model.maintenanceCount == 0)
    }

    @Test func panelFitsItsContentBeforeTheFirstWindowFrame() {
        _ = NSApplication.shared
        let model = AppModel()
        model.loadSample()
        func firstSize(_ height: CGFloat) -> CGSize {
            let host = NSHostingView(rootView: PanelView(model: model, maxPanelHeight: height))
            host.sizingOptions = [.intrinsicContentSize]
            return host.fittingSize
        }
        let full = firstSize(1000)
        let short = firstSize(320)
        #expect(full.width == 360)
        #expect(full.height > 320)
        #expect(short.height > 200 && short.height < 320)
    }
}
