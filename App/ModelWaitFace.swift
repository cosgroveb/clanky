import SwiftUI

struct ModelWaitFace: View {
    // Use a fresh ID for each model request and nil when no request is active.
    let waitID: Int64?

    var body: some View {
        if let waitID {
            AnimatedFace()
                .id(waitID)
        }
    }

    private struct AnimatedFace: View {
        private final class Display: ObservableObject {
            @Published var frame: String?
        }

        @StateObject private var display = Display()

        var body: some View {
            ZStack {
                if let frame = display.frame {
                    Text(verbatim: frame)
                        .monospaced()
                        .accessibilityLabel("Waiting for model")
                }
            }
            .task {
                display.frame = nil
                await ModelWaitFaceState.animate(
                    sleep: { try await ContinuousClock().sleep(for: $0) },
                    display: { display.frame = $0 }
                )
            }
            .onDisappear { display.frame = nil }
        }
    }
}

struct ModelWaitFaceState {
    private static let frames = ["╵[-_-]╵", "╶[o_o]╴", "╷[O_O]╷", "╴[o_o]╶"]

    private var frameIndex: Int?

    var frame: String? {
        frameIndex.map { Self.frames[$0] }
    }

    var delayUntilNextFrame: Duration {
        frameIndex == nil ? .seconds(1) : .milliseconds(250)
    }

    mutating func advance() {
        frameIndex = ((frameIndex ?? -1) + 1) % Self.frames.count
    }

    @MainActor
    static func animate(
        sleep: @MainActor (Duration) async throws -> Void,
        display: (String) -> Void
    ) async {
        var state = Self()
        do {
            while !Task.isCancelled {
                try await sleep(state.delayUntilNextFrame)
                try Task.checkCancellation()
                state.advance()
                if let frame = state.frame {
                    display(frame)
                }
            }
        } catch {
            return
        }
    }
}
