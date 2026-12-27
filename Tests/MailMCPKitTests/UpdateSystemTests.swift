import Foundation
import Testing

@testable import MailMCPKit

@Suite struct UpdateSystemTests {
    private func missing(_ needed: String?, on major: Int, _ minor: Int = 0, _ patch: Int = 0) -> AppVersion? {
        let info: NSDictionary = needed.map { ["LSMinimumSystemVersion": $0] } ?? [:]
        return AppVersion.missingSystem(for: info, running: OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: patch))
    }

    @Test func refusesAnAppForANewerSystem() {
        #expect(missing("15.0", on: 14, 7, 2) == AppVersion("15.0"))
        #expect(missing("15.4", on: 15, 3) == AppVersion("15.4"))
    }

    @Test func acceptsAnAppThatRunsHere() {
        #expect(missing("14.0", on: 14) == nil)
        #expect(missing("15.0", on: 15) == nil)
        #expect(missing("15.0", on: 27, 3) == nil)
        #expect(missing(nil, on: 14) == nil)
        #expect(AppVersion.missingSystem(for: nil, running: ProcessInfo.processInfo.operatingSystemVersion) == nil)
    }
}
