import XCTest
import Foundation
import CryptoKit
@testable import AllInIOS

final class RestoreTransactionTests: XCTestCase {
    private enum Fault: Error { case injected }

    /// Every operation can fail either before or after taking effect (atomic rename uncertainty).
    private final class MemoryIO: RestoreTransactionIO {
        var files: [String: Data] = [:]
        var secrets: [String: String] = [:]
        var events: [String] = []
        var faults: [String: Int] = [:]

        private func checkpoint(_ operation: String, _ timing: String) throws {
            let marker = operation + ":" + timing
            events.append(marker)
            if let count = faults[marker] {
                if count == 1 { faults.removeValue(forKey: marker); throw Fault.injected }
                faults[marker] = count - 1
            }
        }
        func readFile(_ name: String) throws -> Data? {
            let op = "readFile:\(name)"
            try checkpoint(op, "before")
            let result = files[name]
            try checkpoint(op, "after")
            return result
        }
        func writeFile(_ data: Data, to name: String) throws {
            let op = "writeFile:\(name)"
            try checkpoint(op, "before"); files[name] = data; try checkpoint(op, "after")
        }
        func removeFile(_ name: String) throws {
            let op = "removeFile:\(name)"
            try checkpoint(op, "before"); files.removeValue(forKey: name); try checkpoint(op, "after")
        }
        func readSecret(_ key: String) throws -> String? {
            let op = "readSecret:\(key)"
            try checkpoint(op, "before")
            let result = secrets[key]
            try checkpoint(op, "after")
            return result
        }
        func writeSecret(_ value: String, for key: String) throws {
            let op = "writeSecret:\(key)"
            try checkpoint(op, "before"); secrets[key] = value; try checkpoint(op, "after")
        }
        func removeSecret(_ key: String) throws {
            let op = "removeSecret:\(key)"
            try checkpoint(op, "before"); secrets.removeValue(forKey: key); try checkpoint(op, "after")
        }
    }

    private struct Fixture {
        let io = MemoryIO()
        let oldRef = "old-account"
        let secondOldRef = "old-account-2"
        let newRef = "restore-11111111-1111-1111-1111-111111111111-22222222-2222-2222-2222-222222222222"
        let oldKey = "test-old-gateway-0123456789-abcdef"
        let newKey = "test-new-gateway-0123456789-abcdef"
        let newSecret = "test-new-provider-secret"
        let rollbackState: Data
        let newState: Data
        let journal: RestoreJournal
        let transaction: RestoreTransaction

        init() throws {
            rollbackState = try JSONSerialization.data(withJSONObject: ["enabled": false, "refs": [oldRef, secondOldRef]], options: .sortedKeys)
            newState = try JSONSerialization.data(withJSONObject: ["enabled": false, "refs": [newRef]], options: .sortedKeys)
            var prepared = RestoreJournal(transactionID: "11111111-1111-1111-1111-111111111111",
                stagedSecretRefs: [newRef], newSecretRefs: [newRef], oldSecretRefs: [oldRef, secondOldRef],
                rollbackGatewayKeyRef: "restore-rollback-11111111-1111-1111-1111-111111111111",
                previousStateFile: "restore-state-11111111-1111-1111-1111-111111111111.bak",
                committedStateSHA256: RestoreTransactionTests.hash(newState))
            prepared.phase = .prepared
            prepared.previousStateSHA256 = RestoreTransactionTests.hash(rollbackState)
            prepared.oldGatewayKeySHA256 = RestoreTransactionTests.hash(Data(oldKey.utf8))
            prepared.newGatewayKeySHA256 = RestoreTransactionTests.hash(Data(newKey.utf8))
            prepared.stagedSecretSHA256 = [newRef: RestoreTransactionTests.hash(Data(newSecret.utf8))]
            journal = prepared
            transaction = RestoreTransaction(io: io, digest: RestoreTransactionTests.hash) { data, record in
                guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let enabled = object["enabled"] as? Bool, !enabled,
                      let refs = object["refs"] as? [String] else { return false }
                return refs.count == Set(refs).count && Set(refs) == Set(record.newSecretRefs)
            }
            io.files[RestoreTransaction.stateFile] = try JSONSerialization.data(withJSONObject: ["enabled": true, "refs": [oldRef, secondOldRef]], options: .sortedKeys)
            io.secrets["gateway-key"] = oldKey
            io.secrets["provider-secret-\(oldRef)"] = "test-old-provider-secret"
            io.secrets["provider-secret-\(secondOldRef)"] = "test-second-old-provider-secret"
        }
        func execute() throws {
            try transaction.execute(journal, newState: newState, rollbackState: rollbackState,
                oldGatewayKey: oldKey, newGatewayKey: newKey, secrets: [newRef: newSecret])
        }
        func durableJournal() throws -> RestoreJournal {
            try JSONDecoder().decode(RestoreJournal.self, from: XCTUnwrap(io.files[RestoreTransaction.journalFile]))
        }
        func interruptFinalWrite() {
            // First state write stops the old snapshot; second would install the new state.
            io.faults["writeFile:state.json:before"] = 2
        }
    }

    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    private func assertNoSecretMutation(_ io: MemoryIO, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(io.events.contains { $0.hasPrefix("removeSecret:") || $0.hasPrefix("writeSecret:") }, file: file, line: line)
    }

    func testCleanupCrashThenStateReadErrorPreservesLastValidCredentialSet() throws {
        let f = try Fixture()
        // Old keys and rollback dependencies are already gone; journal removal then fails.
        f.io.faults["removeFile:restore-transaction.json:before"] = 1
        XCTAssertThrowsError(try f.execute())
        XCTAssertEqual(try f.durableJournal().phase, .committed)
        XCTAssertNil(f.io.secrets["provider-secret-\(f.oldRef)"])
        XCTAssertNil(f.io.secrets[f.journal.rollbackGatewayKeyRef])
        f.io.events.removeAll()
        f.io.faults["readFile:state.json:before"] = 1
        XCTAssertThrowsError(try f.transaction.recover())
        assertNoSecretMutation(f.io)
        XCTAssertEqual(f.io.files[RestoreTransaction.stateFile], f.newState)
        XCTAssertEqual(f.io.secrets["provider-secret-\(f.newRef)"], f.newSecret)
        XCTAssertEqual(try f.durableJournal().phase, .committed)
    }

    func testFailedCredentialRollbackRejectsSecondRestoreWithoutReplacingJournal() throws {
        let f = try Fixture()
        f.interruptFinalWrite()
        XCTAssertThrowsError(try f.execute())
        f.io.faults["writeSecret:gateway-key:before"] = 1
        XCTAssertThrowsError(try f.transaction.recover())
        XCTAssertEqual(try f.durableJournal().phase, .rollingBack)
        let journalBeforeRetry = f.io.files[RestoreTransaction.journalFile]
        let secretsBeforeRetry = f.io.secrets
        f.io.events.removeAll()
        XCTAssertThrowsError(try f.execute())
        assertNoSecretMutation(f.io)
        XCTAssertEqual(f.io.files[RestoreTransaction.journalFile], journalBeforeRetry)
        XCTAssertEqual(f.io.secrets, secretsBeforeRetry)
        try f.transaction.recover()
        XCTAssertEqual(f.io.secrets["gateway-key"], f.oldKey)
        XCTAssertNotNil(f.io.secrets["provider-secret-\(f.oldRef)"])
        XCTAssertNil(f.io.secrets["provider-secret-\(f.newRef)"])
        XCTAssertEqual(f.io.files[RestoreTransaction.stateFile], f.rollbackState)
    }

    func testUncertainCommitReadErrorDeletesNoSecrets() throws {
        let f = try Fixture()
        // Atomic state rename succeeds but reports an error to the transaction.
        f.io.faults["writeFile:state.json:after"] = 2
        XCTAssertThrowsError(try f.execute())
        XCTAssertEqual(try f.durableJournal().phase, .committing)
        XCTAssertEqual(f.io.files[RestoreTransaction.stateFile], f.newState)
        f.io.events.removeAll()
        f.io.faults["readFile:state.json:before"] = 1
        XCTAssertThrowsError(try f.transaction.recover())
        assertNoSecretMutation(f.io)
        XCTAssertNotNil(f.io.secrets["provider-secret-\(f.oldRef)"])
        XCTAssertEqual(f.io.secrets["provider-secret-\(f.newRef)"], f.newSecret)
        try f.transaction.recover()
        XCTAssertEqual(f.io.files[RestoreTransaction.stateFile], f.newState)
        XCTAssertEqual(f.io.secrets["gateway-key"], f.newKey)
    }

    func testCommittedCleanupReplayIsIdempotentAndNeverRollsBack() throws {
        for fault in ["removeSecret:provider-secret-old-account-2:before",
                      "removeSecret:restore-rollback-11111111-1111-1111-1111-111111111111:after",
                      "removeFile:restore-state-11111111-1111-1111-1111-111111111111.bak:after",
                      "removeFile:restore-transaction.json:before"] {
            let f = try Fixture()
            f.io.faults[fault] = 1
            XCTAssertThrowsError(try f.execute(), fault)
            XCTAssertEqual(try f.durableJournal().phase, .committed)
            try f.transaction.recover()
            try f.transaction.recover()
            XCTAssertEqual(f.io.files[RestoreTransaction.stateFile], f.newState)
            XCTAssertEqual(f.io.secrets["gateway-key"], f.newKey)
            XCTAssertEqual(f.io.secrets["provider-secret-\(f.newRef)"], f.newSecret)
            XCTAssertNil(f.io.files[RestoreTransaction.journalFile])
            XCTAssertNil(f.io.secrets["provider-secret-\(f.oldRef)"])
            XCTAssertNil(f.io.secrets["provider-secret-\(f.secondOldRef)"])
        }
    }

    func testMissingAndInaccessibleRollbackKeyBothPreserveCredentials() throws {
        for missing in [true, false] {
            let f = try Fixture()
            f.interruptFinalWrite()
            XCTAssertThrowsError(try f.execute())
            if missing { f.io.secrets.removeValue(forKey: f.journal.rollbackGatewayKeyRef) }
            else { f.io.faults["readSecret:\(f.journal.rollbackGatewayKeyRef):before"] = 1 }
            let before = f.io.secrets
            f.io.events.removeAll()
            XCTAssertThrowsError(try f.transaction.recover())
            assertNoSecretMutation(f.io)
            XCTAssertEqual(f.io.secrets, before)
            XCTAssertNotNil(f.io.files[RestoreTransaction.journalFile])
        }
    }

    func testLegacyJournalDoesNotGuessPhaseOrDeleteCredentials() throws {
        let f = try Fixture()
        var legacy = f.journal
        legacy.phase = nil
        f.io.files[RestoreTransaction.journalFile] = try JSONEncoder().encode(legacy)
        f.io.events.removeAll()
        XCTAssertThrowsError(try f.transaction.recover())
        assertNoSecretMutation(f.io)
        XCTAssertNotNil(f.io.files[RestoreTransaction.journalFile])
    }

    func testJournalWriteAfterReplacementErrorPreservesBackupAndBlocksNewRestore() throws {
        let f = try Fixture()
        f.io.faults["writeFile:restore-transaction.json:after"] = 1
        XCTAssertThrowsError(try f.execute())
        let pending = f.io.files[RestoreTransaction.journalFile]
        XCTAssertNotNil(pending)
        XCTAssertNotNil(f.io.files[try XCTUnwrap(f.journal.previousStateFile)])
        XCTAssertNotNil(f.io.secrets[f.journal.rollbackGatewayKeyRef])
        XCTAssertThrowsError(try f.execute())
        XCTAssertEqual(f.io.files[RestoreTransaction.journalFile], pending)
        try f.transaction.recover()
        XCTAssertEqual(f.io.files[RestoreTransaction.stateFile], f.rollbackState)
        XCTAssertEqual(f.io.secrets["gateway-key"], f.oldKey)
    }

    func testJournalReadErrorBeforeBeginPerformsNoMutation() throws {
        let f = try Fixture()
        f.io.faults["readFile:restore-transaction.json:before"] = 1
        let files = f.io.files, secrets = f.io.secrets
        XCTAssertThrowsError(try f.execute())
        assertNoSecretMutation(f.io)
        XCTAssertEqual(f.io.files, files)
        XCTAssertEqual(f.io.secrets, secrets)
    }

    func testNewCredentialFailurePreservesAllOldCredentials() throws {
        let f = try Fixture()
        f.io.faults["readSecret:provider-secret-\(f.newRef):before"] = 2 // preflight then commit verification
        XCTAssertThrowsError(try f.execute())
        XCTAssertEqual(try f.durableJournal().phase, .committing)
        XCTAssertNotNil(f.io.secrets["provider-secret-\(f.oldRef)"])
        XCTAssertNotNil(f.io.secrets["provider-secret-\(f.secondOldRef)"])
        XCTAssertNotNil(f.io.secrets[f.journal.rollbackGatewayKeyRef])
    }

    func testRolledBackCleanupRetryDoesNotNeedDeletedRollbackKey() throws {
        let f = try Fixture()
        f.interruptFinalWrite()
        XCTAssertThrowsError(try f.execute())
        f.io.faults["removeFile:restore-transaction.json:before"] = 1
        XCTAssertThrowsError(try f.transaction.recover())
        XCTAssertEqual(try f.durableJournal().phase, .rolledBack)
        XCTAssertNil(f.io.secrets[f.journal.rollbackGatewayKeyRef])
        try f.transaction.recover()
        XCTAssertEqual(f.io.files[RestoreTransaction.stateFile], f.rollbackState)
        XCTAssertEqual(f.io.secrets["gateway-key"], f.oldKey)
        XCTAssertNotNil(f.io.secrets["provider-secret-\(f.oldRef)"])
        XCTAssertNil(f.io.secrets["provider-secret-\(f.newRef)"])
    }

    func testInterruptedFirstInstallRestoreRollsBackToDurableStoppedDefault() throws {
        let f = try Fixture()
        f.io.files.removeValue(forKey: RestoreTransaction.stateFile)
        var safeDefault = PersistentState()
        safeDefault.gateway.enabled = false
        let rollback = try JSONEncoder.allIn.encode(safeDefault)
        var journal = RestoreJournal(transactionID: f.journal.transactionID,
            stagedSecretRefs: f.journal.stagedSecretRefs, newSecretRefs: f.journal.newSecretRefs,
            oldSecretRefs: f.journal.oldSecretRefs, rollbackGatewayKeyRef: f.journal.rollbackGatewayKeyRef,
            previousStateFile: f.journal.previousStateFile, committedStateSHA256: f.journal.committedStateSHA256)
        journal.phase = .prepared
        journal.previousStateSHA256 = Self.hash(rollback)
        journal.oldGatewayKeySHA256 = f.journal.oldGatewayKeySHA256
        journal.newGatewayKeySHA256 = f.journal.newGatewayKeySHA256
        journal.stagedSecretSHA256 = f.journal.stagedSecretSHA256
        // Persist the safe default first, then inject failure before the restored-state write.
        f.io.faults["writeFile:state.json:before"] = 2
        XCTAssertThrowsError(try f.transaction.execute(journal, newState: f.newState, rollbackState: rollback,
            oldGatewayKey: f.oldKey, newGatewayKey: f.newKey, secrets: [f.newRef: f.newSecret]))
        try f.transaction.recover()
        let stateData = try XCTUnwrap(f.io.files[RestoreTransaction.stateFile])
        let restored = try JSONDecoder.allIn.decode(PersistentState.self, from: stateData)
        XCTAssertFalse(restored.gateway.enabled)
        XCTAssertEqual(restored.gateway.port, 3425)
        XCTAssertEqual(f.io.secrets["gateway-key"], f.oldKey)
        XCTAssertNil(f.io.secrets["provider-secret-\(f.newRef)"])
        XCTAssertNil(f.io.files[RestoreTransaction.journalFile])
    }

    func testMalformedNamespaceOrCountFailsBeforeMutation() throws {
        let f = try Fixture()
        let encoded = try JSONEncoder().encode(f.journal)
        let changes: [[String: Any]] = [
            ["previousStateFile": "../state.json"],
            ["newSecretRefs": [f.oldRef]],
            ["stagedSecretRefs": [f.newRef, f.newRef]],
            ["oldSecretRefs": Array(repeating: "old", count: 513)]
        ]
        for changes in changes {
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            for (key, value) in changes { object[key] = value }
            f.io.files[RestoreTransaction.journalFile] = try JSONSerialization.data(withJSONObject: object)
            f.io.events.removeAll()
            XCTAssertThrowsError(try f.transaction.recover())
            assertNoSecretMutation(f.io)
        }
    }
}
