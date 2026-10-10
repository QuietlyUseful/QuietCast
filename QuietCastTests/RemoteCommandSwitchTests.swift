import Testing
@testable import QuietCastCore

/// C9: every track change switched every remote command on or off again,
/// changed or not, and each write reaches the car, which redrew its shuffle
/// and repeat buttons for it.
@MainActor
struct RemoteCommandSwitchTests {

    private final class FakeCommand: RemoteCommandSwitch {
        var writes = 0
        var isEnabled = true { didSet { writes += 1 } }
    }

    @Test("A command already in the wanted state is not written again")
    func unchangedIsNotWritten() {
        let command = FakeCommand()
        RemoteCommandBridge.enable(command, true, name: "test")
        RemoteCommandBridge.enable(command, true, name: "test")
        #expect(command.writes == 0)
    }

    @Test("A change is written once")
    func changeIsWritten() {
        let command = FakeCommand()
        RemoteCommandBridge.enable(command, false, name: "test")
        RemoteCommandBridge.enable(command, false, name: "test")
        #expect(command.writes == 1)
        #expect(command.isEnabled == false)
    }
}
