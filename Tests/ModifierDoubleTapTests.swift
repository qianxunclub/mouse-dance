// swiftc MouseDance/ModifierDoubleTap.swift Tests/ModifierDoubleTapTests.swift -o build/DoubleTapTests && build/DoubleTapTests
import AppKit

@main
struct ModifierDoubleTapTests {
    @MainActor
    static func main() {
        typealias Flags = NSEvent.ModifierFlags
        func recognize(_ samples: [Flags], interval: TimeInterval = 0.06,
                       interruptAt: Int? = nil) -> [DoubleTapKey] {
            var detector = ModifierDoubleTap()
            return samples.enumerated().compactMap { index, flags in
                detector.update(flags, at: Double(index) * interval, interrupted: interruptAt == index)
            }
        }

        for key in DoubleTapKey.allCases {
            let f = key.flag
            precondition(recognize([f, [], f, []]) == [key])
            precondition(recognize([f, f, [], [], f, f, []]) == [key])
            precondition(recognize([f, [], f, [], f, []]) == [key])
            precondition(recognize([f, [], f, [], f, [], f, []]) == [key, key])
            precondition(recognize([f, [], f]).isEmpty)
            precondition(recognize([f, [], f, []], interval: 0.28).isEmpty)
            precondition(recognize([f, [], [], [], f, []], interval: 0.12).isEmpty)
            precondition(recognize([f, [], f, []], interruptAt: 0).isEmpty)
            precondition(recognize([f, [], [], f, []], interruptAt: 2).isEmpty)
            precondition(recognize([f, [], f, []], interruptAt: 3).isEmpty)
            precondition(recognize([f, [], [f, .function], []]).isEmpty)
        }
        precondition(recognize([.command, [], .shift, []]).isEmpty)
        precondition(recognize([.command, [.command, .option], .command, [], .command, []]).isEmpty)
        precondition(recognize([[.command, .capsLock], .capsLock, [.command, .capsLock], .capsLock]) == [.command])
        print("Modifier double-tap tests passed")
    }
}
