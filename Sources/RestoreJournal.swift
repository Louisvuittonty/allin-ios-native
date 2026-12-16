import Foundation

struct RestoreJournal: Codable {
    let transactionID: String
    let stagedSecretRefs: [String]
    let newSecretRefs: [String]
    let oldSecretRefs: [String]
    let rollbackGatewayKeyRef: String
    let previousStateFile: String?
    let committedStateSHA256: String
}
