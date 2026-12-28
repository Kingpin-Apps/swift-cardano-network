import NIOCore
import NIOPosix

extension ClientBootstrap {
    /// Set the connect timeout from a configuration value.
    ///
    /// - Throws: `TransportError.invalidConnectTimeout` for a value that is not
    ///   a positive number of seconds, or is longer than a day.
    func connectTimeout(seconds: Double) throws -> ClientBootstrap {
        guard seconds.isFinite, seconds > 0, seconds <= 86_400 else {
            throw TransportError.invalidConnectTimeout(seconds)
        }
        return connectTimeout(.fromSeconds(seconds))
    }
}

extension EventLoopFuture<Channel> {
    /// Wait for a connect, but stop waiting when the task is cancelled. A
    /// channel that is connected after that is closed.
    func connectedChannel() async throws -> Channel {
        let result = OneShot<Channel>()
        whenComplete { outcome in
            if !result.settle(outcome), case .success(let channel) = outcome {
                channel.close(promise: nil)
            }
        }
        return try await result.value()
    }
}
