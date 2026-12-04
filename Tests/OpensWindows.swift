import Foundation
import Testing

extension Trait where Self == ConditionTrait {
    static var opensWindows: Self {
        .enabled(
            if: ProcessInfo.processInfo.environment["MEMOS_WINDOW_TESTS"] == "1",
            "set MEMOS_WINDOW_TESTS=1 to run a suite that opens a window"
        )
    }
}
