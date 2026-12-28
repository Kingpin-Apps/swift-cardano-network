/// States of the TxSubmission2 mini-protocol state machine (NtN only).
///
/// The client speaks first, with `initialize`. After that the **server has agency**:
/// the remote node drives the exchange by requesting transaction IDs and bodies.
///
/// ```
/// [Init] ──initialize──► [Idle]                                      (client)
///
/// [Idle] ──requestTxIds(blocking: true)──►  [TxIdsBlocking]          (server)
/// [Idle] ──requestTxIds(blocking: false)──► [TxIdsNonBlocking]
/// [Idle] ──requestTxs──► [Txs]
///
/// [TxIdsBlocking]    ──replyTxIds──► [Idle]                          (client)
/// [TxIdsBlocking]    ──done──►       [Done]
/// [TxIdsNonBlocking] ──replyTxIds──► [Idle]
/// [Txs]              ──replyTxs──►   [Idle]
/// ```
///
/// Only the client ends the protocol. A server that sends `done` while it has
/// agency breaks the rules without doing harm, so that is taken as the end too.
public enum TxSubmission2State: ProtocolState, Sendable, Equatable {
    /// Nothing was sent yet; the client must send `initialize`. Client has agency.
    case initial
    /// Waiting for the node to request IDs or bodies. Server has agency.
    case idle
    /// Blocking `requestTxIds` received; client must reply (may wait for new txs) or end the protocol. Client has agency.
    case txIdsBlocking
    /// Non-blocking `requestTxIds` received; client must reply immediately. Client has agency.
    case txIdsNonBlocking
    /// `requestTxs` received; client must supply bodies. Client has agency.
    case txs
    /// Terminal state.
    case done

    public var agency: Agency {
        switch self {
        case .idle:                                       return .server
        case .initial, .txIdsBlocking, .txIdsNonBlocking, .txs: return .client
        case .done:                                       return .nobody
        }
    }
}

// MARK: - Transitions

extension TxSubmission2State {
    /// Transitions driven by messages **received from** the server.
    func afterReceive(_ message: TxSubmission2Message) throws -> TxSubmission2State {
        switch (self, message) {
        case (.idle, .requestTxIds(let blocking, _, _)):
            return blocking ? .txIdsBlocking : .txIdsNonBlocking
        case (.idle, .requestTxs):
            return .txs
        case (.idle, .done):
            return .done
        default:
            throw ProtocolError.invalidTransition(
                protocol: "txSubmission2",
                state: String(describing: self),
                message: String(describing: message)
            )
        }
    }

    /// Transitions driven by messages **sent to** the server.
    func afterSend(_ message: TxSubmission2Message) throws -> TxSubmission2State {
        switch (self, message) {
        case (.txIdsBlocking, .replyTxIds),
             (.txIdsNonBlocking, .replyTxIds):
            return .idle
        case (.txs, .replyTxs):
            return .idle
        case (.initial, .initialize):
            return .idle
        case (.txIdsBlocking, .done):
            return .done
        default:
            throw ProtocolError.invalidTransition(
                protocol: "txSubmission2",
                state: String(describing: self),
                message: String(describing: message)
            )
        }
    }
}
