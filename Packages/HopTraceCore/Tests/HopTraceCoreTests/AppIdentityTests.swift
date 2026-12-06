import Foundation
import Testing
@testable import HopTraceCore

@Suite struct AppIdentityTests {
    @Test func releaseBuildUsesTheNormalFolder() {
        #expect(AppDataFolder.name(bundleID: "se.niska.hoptrace") == "HopTrace")
        #expect(AppDataFolder.name(bundleID: nil) == "HopTrace")
        #expect(AppDataFolder.name(bundleID: "") == "HopTrace")
    }

    /// A test copy has another bundle ID. It must never open the database of the real app.
    @Test func testCopyUsesItsOwnFolder() {
        let name = AppDataFolder.name(bundleID: "se.niska.hoptrace.updatetest")
        #expect(name == "HopTrace-se.niska.hoptrace.updatetest")
        #expect(name != AppDataFolder.name(bundleID: "se.niska.hoptrace"))
    }

    @Test func folderNameHasNoPathSeparator() {
        let name = AppDataFolder.name(bundleID: "a/../b")
        #expect(!name.contains("/"))
        #expect(name != "HopTrace")
    }

    @Test func versionText() {
        #expect(UpdateText.version(short: "0.1.0", build: "1001") == "Version 0.1.0 (build 1001)")
        #expect(UpdateText.version(short: nil, build: "7") == "Build 7")
        #expect(UpdateText.version(short: "1.2", build: nil) == "Version 1.2")
        #expect(UpdateText.version(short: nil, build: nil) == "Version unknown")
    }

    @Test func unavailableText() {
        #expect(UpdateText.unavailable(translocated: true)
                == "Move HopTrace to the Applications folder and open it again to get updates.")
        #expect(UpdateText.unavailable(translocated: false)
                == "The update settings of this build are not valid. Updates are off.")
    }

    @Test func startFailedText() {
        #expect(UpdateText.startFailed == "The updater did not start. Quit HopTrace and open it again to try again.")
    }
}
