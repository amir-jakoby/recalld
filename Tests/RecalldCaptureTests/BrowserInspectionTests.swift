import ApplicationServices
import Foundation
import RecalldCore
import Testing

@testable import RecalldCapture

struct BrowserInspectionTests {
    private typealias Focus = BrowserInspection.Focus<Int>
    private let bounds = CGRect(x: 24, y: 70, width: 760, height: 504)

    private func focus(_ window: Int = 11, title: String = "Notes", isPrivate: Bool = false) -> Focus {
        Focus(window: window, title: title, bounds: bounds, isPrivate: isPrivate)
    }

    private func screen(_ id: UInt32 = 42, pid: pid_t = 111, title: String = "Notes") -> VisualWindowDescriptor {
        VisualWindowDescriptor(
            windowID: id, ownerPID: pid, bundleID: "company.thebrowser.dia", title: title, bounds: bounds)
    }

    @Test func tenIdleMinutesDoNotDependOnGlobalAXFocusOrOptionalPageText() {
        // A half-Hz browser stream, with no system-wide focus provider. Each frame
        // needs two live checks and its own native chrome inspection.
        var checks = 0
        var scans = 0
        for n in 0..<300 {
            let result = BrowserInspection.read(
                focus: {
                    checks += 1; return focus()
                },
                chrome: { _ in
                    scans += 1; return (false, true)
                },
                enrichment: { _ in
                    n.isMultiple(of: 2) ? nil : .init(url: "https://example.org", text: "ABC אבג")
                },
                confirm: { _ in true })
            #expect(result?.privateCheckComplete == true)
            #expect(result?.isPrivateWindow == false)
            #expect(result?.title == "Notes")
            #expect(result?.text == (n.isMultiple(of: 2) ? nil : "ABC אבג"))
            #expect(result?.url == (n.isMultiple(of: 2) ? nil : "https://example.org"))
        }
        #expect(checks == 600)
        #expect(scans == 300)
    }

    @Test func denseChromeStillFindsBadgesBeyondTheOldCutoffAndFailsClosedOnPartialReads() {
        func scan(_ width: Int, badge: Int? = nil, missing: Int? = nil, failure: Int? = nil)
            -> (isPrivate: Bool, complete: Bool)
        {
            BrowserInspection.scan(
                0,
                classify: { item, _ in
                    if item == missing { return nil }
                    if item == badge { return .privateWindow }
                    return .inspect
                },
                children: { item in
                    if item == failure { return nil }
                    return item == 0 ? Array(0..<width).map { $0 + 1 } : []
                })
        }
        #expect(scan(96).complete)
        #expect(scan(96, badge: 96).isPrivate)
        #expect(!scan(96, missing: 52).complete)
        #expect(!scan(96, failure: 32).complete)
        #expect(!scan(0).complete)
        #expect(!scan(128).complete)
        let result = BrowserInspection.scan(
            0, classify: { item, _ in item == 0 ? .inspect : .skip },
            children: { item in
                #expect(item == 0)
                return [1]
            })
        #expect(result.complete)
    }

    @Test func unverifiedCountsIdentifyTheFailedStageWithoutContent() {
        var counts = FrameAdmissionCounts()
        for failure in 0...3 {
            let result = BrowserInspection.read(
                focus: { failure == 0 ? nil : focus() },
                chrome: { _ in (false, failure != 1) },
                enrichment: { _ in .init(url: "https://example.org", text: "omitted") },
                confirm: { _ in false })
            #expect(result?.privateCheckComplete == false)
            #expect(result?.text == nil && result?.url == nil && result?.title == nil)
            counts.reject(failure == 3 ? nil : result)
        }
        #expect(counts.unverified == 4 && counts.focusFailures == 1)
        #expect(counts.chromeFailures == 1 && counts.windowFailures == 1)
    }

    @Test func noReuseOfPreviousVerdictsAndNoReadingPrivateText() {
        for (initial, badge, complete) in [
            (focus(), false, true), (focus(isPrivate: true), false, true),
            (focus(), true, true), (focus(), false, false), (nil, false, true),
        ] {
            var inspectedText = false
            let result = BrowserInspection.read(
                focus: { initial }, chrome: { _ in (badge, complete) },
                enrichment: { _ in
                    inspectedText = true; return nil
                }, confirm: { _ in true })
            let shouldSave = initial?.isPrivate == false && !badge && complete
            #expect(inspectedText == shouldSave)
            #expect((result?.isPrivateWindow == false && result?.privateCheckComplete == true) == shouldSave)
        }
    }

    @Test func lateOrUnstableWindowNeverPublishesEvenWithNoEnrichment() {
        for final in [nil, focus(12), focus(title: "Other"), focus(isPrivate: true), focus()] {
            for timeout in [true, false] {
                var calls = 0
                let result = BrowserInspection.read(
                    focus: {
                        calls += 1; return calls == 1 ? focus() : final
                    },
                    chrome: { _ in (false, true) },
                    enrichment: { _ in timeout ? nil : .init(url: "https://example.org", text: "wrong page") },
                    // For the stable case simulate loss of the final frame binding.
                    confirm: { _ in final != focus() })
                #expect(result?.text == nil && result?.url == nil)
                #expect(result?.privateCheckComplete != true || result?.isPrivateWindow == true)
            }
        }
    }

    @Test func capturedWindowMustStillBeTheUnambiguousForegroundWindow() {
        func valid(_ windows: [VisualWindowDescriptor]) -> Bool {
            BrowserInspection.matches(windows, pid: 111, windowID: 42, title: "Notes", focus: focus())
        }
        #expect(valid([screen()]))
        #expect(valid([screen(pid: 222), screen()]))
        #expect(!valid([]))
        #expect(!valid([screen(pid: 222)]))
        #expect(!valid([screen(43)]))
        #expect(!valid([screen(title: "New Incognito Tab")]))
        #expect(!valid([screen(43, title: "Other"), screen()]))
        #expect(!valid([screen(), screen(43)]))
        #expect(valid([screen(), screen(43, title: "Other")]))
        #expect(!valid([screen(), screen(43, title: "")]))
        let menu = VisualWindowDescriptor(
            windowID: 44, ownerPID: 111, bundleID: "company.thebrowser.dia",
            title: "", layer: 101, bounds: bounds)
        #expect(valid([menu, screen()]))
        #expect(
            !BrowserInspection.matches(
                [screen(), screen(43, title: "Other")], pid: 111, windowID: 42, title: "Notes",
                focus: focus(title: "Notes – different profile")))
        #expect(
            !BrowserInspection.matches(
                [screen(title: ""), screen(43, title: "Other")], pid: 111, windowID: 42, title: "",
                focus: focus(title: "")))
        #expect(
            !BrowserInspection.matches(
                [screen()], pid: 111, windowID: 42, title: "Notes",
                focus: Focus(window: 11, title: "Notes", bounds: bounds.offsetBy(dx: 80, dy: 0), isPrivate: false)))
    }

    @Test func menuFocusCanUseMainWindowOnlyForMissingAttributes() throws {
        // Create opaque references without asking any process for real AX data.
        let main = AXUIElementCreateApplication(getpid())
        let focused = AXUIElementCreateSystemWide()
        #expect(BrowserInspection.selectedWindow(focused: focused, main: main) == focused)
        #expect(BrowserInspection.selectedWindow(focused: NSNull(), main: main) == main)
        #expect(BrowserInspection.selectedWindow(focused: "unexpected" as NSString, main: main) == nil)
        for failure: AXError in [.noValue, .attributeUnsupported, .cannotComplete, .invalidUIElement, .apiDisabled] {
            var code = failure
            let error = try #require(AXValueCreate(.axError, &code))
            let absent = failure == .noValue || failure == .attributeUnsupported
            #expect(BrowserInspection.optionalLabel(error) == (absent ? "" : nil))
            #expect(BrowserInspection.selectedWindow(focused: error, main: main) == (absent ? main : nil))
        }
    }

    @Test func menuFocusStillRequiresPrivacyChecksAndCannotSupplyPageText() {
        var main = focus(title: "")
        main.usingMain = true
        var scans = 0
        for isPrivate in [false, true] {
            let result = BrowserInspection.read(
                focus: { main },
                chrome: { _ in
                    scans += 1; return (isPrivate, true)
                },
                enrichment: { _ in
                    Issue.record("No page access while a menu owns focus"); return nil
                },
                confirm: { _ in true })
            #expect(result?.isPrivateWindow == isPrivate)
            #expect(result?.privateCheckComplete == true)
            #expect(result?.url == nil && result?.text == nil)
        }
        #expect(scans == 2)
    }
}
