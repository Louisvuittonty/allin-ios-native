import Foundation

struct RestoreJournal: Codable {
    enum Phase: String, Codable {
        case prepared, committing, committed, rollingBack, rolledBack
    }

    let transactionID: String
    let stagedSecretRefs: [String]
    let newSecretRefs: [String]
    let oldSecretRefs: [String]
    let rollbackGatewayKeyRef: String
    let previousStateFile: String?
    let committedStateSHA256: String
    // Optional only to decode pre-state-machine journals. Legacy journals fail closed.
    var phase: Phase? = nil
    var previousStateSHA256: String? = nil
    var oldGatewayKeySHA256: String? = nil
    var newGatewayKeySHA256: String? = nil
    var stagedSecretSHA256: [String: String]? = nil

    func validate() throws {
        func hash(_ value: String?) -> Bool {
            guard let value else { return false }
            return value.utf8.count == 64 && value.utf8.allSatisfy {
                (48...57).contains($0) || (97...102).contains($0)
            }
        }
        func safeRef(_ value: String) -> Bool {
            !value.isEmpty && value.utf8.count <= 128 && value.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) ||
                (97...122).contains($0) || $0 == 45 || $0 == 95
            }
        }
        let prefix = "restore-\(transactionID)-"
        let new = Set(newSecretRefs), old = Set(oldSecretRefs), staged = Set(stagedSecretRefs)
        guard phase != nil,
              UUID(uuidString: transactionID)?.uuidString.lowercased() == transactionID,
              rollbackGatewayKeyRef == "restore-rollback-\(transactionID)",
              previousStateFile == nil || previousStateFile == "restore-state-\(transactionID).bak",
              (previousStateFile == nil && previousStateSHA256 == nil) ||
                (previousStateFile != nil && hash(previousStateSHA256)),
              hash(committedStateSHA256), hash(oldGatewayKeySHA256), hash(newGatewayKeySHA256),
              new.count == newSecretRefs.count, old.count == oldSecretRefs.count,
              staged.count == stagedSecretRefs.count,
              new.count <= 512, old.count <= 512, staged.count <= 512,
              old.allSatisfy(safeRef), new.isDisjoint(with: old), staged.isSubset(of: new),
              new.allSatisfy({ ref in
                  guard ref.hasPrefix(prefix) else { return false }
                  let suffix = String(ref.dropFirst(prefix.count))
                  return UUID(uuidString: suffix)?.uuidString.lowercased() == suffix
              }),
              let hashes = stagedSecretSHA256, Set(hashes.keys) == staged,
              hashes.values.allSatisfy({ hash($0) }) else { throw RestoreTransactionError.blocked }
    }
}
