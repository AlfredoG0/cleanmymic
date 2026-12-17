import ServiceManagement
import Testing
@testable import CleanMyMic

@MainActor struct PanelStatusTests {
    private let chinese = PanelText(language: "zh-Hans-CN")
    private let english = PanelText(language: "en-CN")

    @Test func aLateStreamWarnsAboutTheTailAndActualLossTakesPriority() {
        var warning = DeliveryWarning()
        #expect(!warning.needsAttention)
        warning.observe(TransportStats(stalled: true))
        #expect(warning.needsAttention && !warning.dropped)
        #expect(warning.message(running: true, text: chinese)?.contains("稍等") == true)
        #expect(warning.message(running: false, text: chinese)?.contains("最后几个字") == true)
        warning.observe(TransportStats(outputDrops: 1))
        #expect(warning.dropped)
        #expect(warning.message(running: true, text: chinese)?.contains("漏字") == true)
        #expect(warning.message(running: false, text: english)?.contains("dropped") == true)
        #expect(!DeliveryWarning().needsAttention)
    }

    @Test func aShortSessionWithRealLossLeavesAWarningUntilTheNextStream() {
        for stats in [TransportStats(inputDrops: 1), TransportStats(outputDrops: 1)] {
            var warning = DeliveryWarning()
            warning.observe(TransportStats(startupPadding: 6144, padding: 77))
            #expect(warning.message(running: true, text: chinese) == nil)
            warning.observe(stats)
            #expect(warning.message(running: true, text: chinese)?.contains("漏字") == true)
            warning.observe(TransportStats())
            #expect(warning.message(running: false, text: english)?.contains("last session") == true)
            warning = DeliveryWarning()
            #expect(warning.message(running: false, text: chinese) == nil)
        }
    }

    @Test func staleSamplesCannotOutrankAnErrorRestartOrStandby() {
        for signal in [SignalState.idle, .waiting, .silent, .flowing] {
            for testing in [true, false] {
                func activity(disconnected: Bool = false, attention: Bool = false, starting: Bool = false,
                              running: Bool = true) -> PanelActivity {
                    PanelActivity(disconnected: disconnected, attention: attention, starting: starting,
                                  running: running, testing: testing, signal: signal)
                }
                #expect(activity(disconnected: true, attention: true) == .disconnected)
                #expect(activity(attention: true) == .attention)
                #expect(activity(starting: true) == .starting)
                #expect(activity(running: false) == .standby)
            }
        }
    }

    @Test func deliveryRequiresFramesAndHeadphoneChecksNeverClaimAnAppStream() {
        for testing in [true, false] {
            func activity(_ signal: SignalState) -> PanelActivity {
                PanelActivity(disconnected: false, attention: false, starting: false, running: true,
                              testing: testing, signal: signal)
            }
            #expect(activity(.idle) == .waiting(testing: testing))
            #expect(activity(.waiting) == .waiting(testing: testing))
            #expect(activity(.silent) == .delivering(testing: testing, silent: true))
            #expect(activity(.flowing) == .delivering(testing: testing, silent: false))
            #expect(activity(.silent).title(chinese).contains("安静"))
            #expect(activity(.silent).title(english).contains("Quiet"))
            #expect(activity(.flowing).title(chinese).contains("试听") == testing)
            #expect(activity(.flowing).title(english).contains("Streaming") != testing)
        }
    }

    @Test func onlyAConfirmedRouteMayBeChangedAndRestoreRemainsAvailableOnFailure() {
        for enabled in [true, false] {
            let unconfirmed = PanelRoute(known: false, enabled: enabled, switching: false)
            #expect(unconfirmed == .unknown)
            #expect(!unconfirmed.canChange(blocked: false))
            for known in [true, false] {
                let switching = PanelRoute(known: known, enabled: enabled, switching: true)
                #expect(switching == .switching)
                #expect(!switching.canChange(blocked: false))
            }
            let settled = PanelRoute(known: true, enabled: enabled, switching: false)
            #expect(settled == (enabled ? .selected : .unselected))
            #expect(settled.canChange(blocked: false))
            #expect(settled.canChange(blocked: true) == enabled)
        }
    }

    @Test func diagnosticsRespectLanguageAndRetainCodes() {
        let failure = "Selected microphone disconnected. Reconnect it or choose another mic."
        #expect(chinese.message(failure).contains("断开"))
        #expect(english.message(failure) == failure)
        #expect(PanelText(language: "zh-Hant-TW").message(failure) == chinese.message(failure))
        #expect(chinese.message("Microphone access required.").contains(PanelText.applicationName))
        #expect(english.message("Microphone access required.").contains("Privacy & Security"))
        #expect(chinese.message("the Core ML model is missing from the app").contains("Core ML"))
        #expect(chinese.message("can't use that device (Core Audio error -42)").contains("-42"))
        #expect(chinese.message("unknown error 123") == "unknown error 123")
    }

    @Test func launchAtLoginRequiresAnExplicitChangeAndReadsBackApproval() {
        var login = PanelLogin()
        var status = SMAppService.Status.notRegistered
        var registrations = 0
        var removals = 0
        func change(_ desired: Bool) {
            login.setEnabled(desired, read: { status }, register: {
                registrations += 1
                status = .requiresApproval
            }, unregister: {
                removals += 1
                status = .notRegistered
            })
        }

        login.refresh(status)
        change(false)
        #expect(registrations == 0 && removals == 0)
        change(true)
        #expect(login.status == .requiresApproval && login.error == nil)
        change(true)
        #expect(registrations == 1)
        status = .enabled
        login.refresh(status)
        #expect(login.status == .enabled)
        change(false)
        #expect(login.status == .notRegistered && removals == 1)
        status = .notFound
        change(true)
        #expect(login.status == .notFound && registrations == 1)
    }

    @Test func launchAtLoginDoesNotTrustAnUnconfirmedOrFailedChange() {
        struct Rejected: Error {}
        var login = PanelLogin()
        var attempts = 0
        login.setEnabled(true, read: { .notRegistered }, register: { attempts += 1 }, unregister: {})
        #expect(login.status == .notRegistered && login.error != nil && attempts == 1)
        login.setEnabled(false, read: { .enabled }, register: {}, unregister: {
            attempts += 1
            throw Rejected()
        })
        #expect(login.status == .enabled && login.error != nil && attempts == 2)
        login.refresh(.notRegistered)
        #expect(login.error == nil)
    }
}
