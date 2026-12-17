import Foundation

/// nil means ENOENT/item-not-found ONLY; access and decoding failures must throw.
protocol RestoreTransactionIO {
    func readFile(_ name: String) throws -> Data?
    func writeFile(_ data: Data, to name: String) throws
    func removeFile(_ name: String) throws
    func readSecret(_ key: String) throws -> String?
    func writeSecret(_ value: String, for key: String) throws
    func removeSecret(_ key: String) throws
}

enum RestoreTransactionError: Error { case blocked }

/// No Keychain, server, or global paths: the same state machine runs with memory IO in tests.
final class RestoreTransaction {
    static let journalFile = "restore-transaction.json"
    static let stateFile = "state.json"
    private let io: RestoreTransactionIO
    private let digest: (Data) -> String
    private let validCommittedState: (Data, RestoreJournal) -> Bool

    init(io: RestoreTransactionIO, digest: @escaping (Data) -> String,
         validCommittedState: @escaping (Data, RestoreJournal) -> Bool) {
        self.io = io
        self.digest = digest
        self.validCommittedState = validCommittedState
    }

    func requireNoJournal() throws {
        // Do NOT replace with fileExists: an inaccessible journal is not an absent journal.
        guard try io.readFile(Self.journalFile) == nil else { throw RestoreTransactionError.blocked }
    }

    private func save(_ journal: RestoreJournal) throws {
        try journal.validate()
        let bytes = try JSONEncoder().encode(journal)
        try io.writeFile(bytes, to: Self.journalFile)
        guard try io.readFile(Self.journalFile) == bytes else { throw RestoreTransactionError.blocked }
    }

    /// Any throw leaves the caller locked. Never discard backup dependencies on write errors:
    /// an atomic replacement may have succeeded before the error reached the caller.
    func execute(_ journal: RestoreJournal, newState: Data, rollbackState: Data?,
                 oldGatewayKey: String, newGatewayKey: String, secrets: [String: String]) throws {
        try requireNoJournal()
        try journal.validate()
        guard journal.phase == .prepared,
              digest(newState) == journal.committedStateSHA256,
              validCommittedState(newState, journal),
              rollbackState.map(digest) == journal.previousStateSHA256,
              digest(Data(oldGatewayKey.utf8)) == journal.oldGatewayKeySHA256,
              digest(Data(newGatewayKey.utf8)) == journal.newGatewayKeySHA256,
              Set(secrets.keys) == Set(journal.stagedSecretRefs),
              try io.readSecret("gateway-key") == oldGatewayKey,
              try io.readSecret(journal.rollbackGatewayKeyRef) == nil else {
            throw RestoreTransactionError.blocked
        }
        for ref in journal.newSecretRefs {
            guard try io.readSecret("provider-secret-\(ref)") == nil else { throw RestoreTransactionError.blocked }
        }
        for (ref, secret) in secrets {
            guard !secret.isEmpty, digest(Data(secret.utf8)) == journal.stagedSecretSHA256?[ref] else {
                throw RestoreTransactionError.blocked
            }
        }
        if let name = journal.previousStateFile, let rollbackState {
            try io.writeFile(rollbackState, to: name)
            guard try io.readFile(name) == rollbackState else { throw RestoreTransactionError.blocked }
        }
        try io.writeSecret(oldGatewayKey, for: journal.rollbackGatewayKeyRef)
        guard try io.readSecret(journal.rollbackGatewayKeyRef) == oldGatewayKey else { throw RestoreTransactionError.blocked }
        try save(journal)
        // A durable stopped rollback snapshot precedes any change to the active gateway key.
        if let rollbackState { try io.writeFile(rollbackState, to: Self.stateFile) }
        for ref in journal.stagedSecretRefs {
            guard let secret = secrets[ref] else { throw RestoreTransactionError.blocked }
            try io.writeSecret(secret, for: "provider-secret-\(ref)")
        }
        var committing = journal
        committing.phase = .committing
        try save(committing)
        try io.writeSecret(newGatewayKey, for: "gateway-key")
        try io.writeFile(newState, to: Self.stateFile)
        // Includes read-back of the complete state AND every credential before old-key deletion.
        try finishCommit(committing)
    }

    func recover() throws {
        guard let bytes = try io.readFile(Self.journalFile) else { return }
        guard bytes.count <= 512 * 1024 else { throw RestoreTransactionError.blocked }
        var journal = try JSONDecoder().decode(RestoreJournal.self, from: bytes)
        try journal.validate() // No phase on a legacy journal => preserve everything, remain locked.
        switch journal.phase {
        case .committed:
            // This decision is irreversible, even when the current state cannot be read.
            try finishCommit(journal)
        case .committing:
            // A read error is NOT evidence of an uncommitted state. It must propagate untouched.
            let state = try io.readFile(Self.stateFile)
            if let state, digest(state) == journal.committedStateSHA256 {
                try finishCommit(journal)
            } else {
                journal.phase = .rollingBack
                try save(journal)
                try rollback(journal)
            }
        case .prepared:
            // Prepared is persisted before changing the active key or final state.
            // Read first anyway: no destructive IO is allowed while state access is uncertain.
            _ = try io.readFile(Self.stateFile)
            journal.phase = .rollingBack
            try save(journal)
            try rollback(journal)
        case .rollingBack:
            try rollback(journal)
        case .rolledBack:
            try finishRollback(journal)
        case nil:
            throw RestoreTransactionError.blocked
        }
    }

    private func verifyNewCredentials(_ journal: RestoreJournal) throws {
        guard let gateway = try io.readSecret("gateway-key"), !gateway.isEmpty,
              digest(Data(gateway.utf8)) == journal.newGatewayKeySHA256 else { throw RestoreTransactionError.blocked }
        for ref in journal.stagedSecretRefs {
            guard let value = try io.readSecret("provider-secret-\(ref)"), !value.isEmpty,
                  digest(Data(value.utf8)) == journal.stagedSecretSHA256?[ref] else { throw RestoreTransactionError.blocked }
        }
    }

    private func finishCommit(_ journal: RestoreJournal) throws {
        guard let state = try io.readFile(Self.stateFile),
              digest(state) == journal.committedStateSHA256,
              validCommittedState(state, journal) else { throw RestoreTransactionError.blocked }
        try verifyNewCredentials(journal)
        var committed = journal
        if committed.phase != .committed {
            committed.phase = .committed
            try save(committed) // MUST be durable before deleting the first old credential.
        }
        for ref in committed.oldSecretRefs {
            try io.removeSecret("provider-secret-\(ref)")
        }
        try cleanup(committed)
    }

    private func rollback(_ journal: RestoreJournal) throws {
        // Resolve all dependencies before mutating state or credentials. Missing != inaccessible,
        // but neither is permission to guess that the active key is the old key.
        _ = try io.readFile(Self.stateFile)
        guard let oldKey = try io.readSecret(journal.rollbackGatewayKeyRef), !oldKey.isEmpty,
              digest(Data(oldKey.utf8)) == journal.oldGatewayKeySHA256 else { throw RestoreTransactionError.blocked }
        if let name = journal.previousStateFile {
            guard let previous = try io.readFile(name), digest(previous) == journal.previousStateSHA256 else {
                throw RestoreTransactionError.blocked
            }
            try io.writeFile(previous, to: Self.stateFile)
            guard try io.readFile(Self.stateFile) == previous else { throw RestoreTransactionError.blocked }
        } else {
            try io.removeFile(Self.stateFile)
            guard try io.readFile(Self.stateFile) == nil else { throw RestoreTransactionError.blocked }
        }
        try io.writeSecret(oldKey, for: "gateway-key")
        guard try io.readSecret("gateway-key") == oldKey else { throw RestoreTransactionError.blocked }
        var rolledBack = journal
        rolledBack.phase = .rolledBack
        try save(rolledBack) // Cleanup is retryable without the rollback key/backup only after this.
        try finishRollback(rolledBack)
    }

    private func finishRollback(_ journal: RestoreJournal) throws {
        let current = try io.readFile(Self.stateFile)
        guard current.map(digest) == journal.previousStateSHA256,
              let key = try io.readSecret("gateway-key"),
              digest(Data(key.utf8)) == journal.oldGatewayKeySHA256 else { throw RestoreTransactionError.blocked }
        for ref in journal.stagedSecretRefs { try io.removeSecret("provider-secret-\(ref)") }
        try cleanup(journal)
    }

    private func cleanup(_ journal: RestoreJournal) throws {
        // Both terminal phases can replay after either dependency has already been removed.
        try io.removeSecret(journal.rollbackGatewayKeyRef)
        if let name = journal.previousStateFile { try io.removeFile(name) }
        try io.removeFile(Self.journalFile) // Journal LAST; idempotent dependency removal is required.
    }
}
