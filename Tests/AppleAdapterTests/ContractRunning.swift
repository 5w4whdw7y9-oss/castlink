import PortContracts
import XCTest

/// 跑一条契约条款。条款在这台机器上验不了（没有局域网地址、没有 IPv6 之类）时报成「跳过」，不算通过。
func runningContractClause(_ body: () async throws -> Void) async throws {
    do {
        try await body()
    } catch let error as ContractNotApplicable {
        throw XCTSkip(error.description)
    }
}
