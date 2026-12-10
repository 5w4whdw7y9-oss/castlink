import CastLinkPorts
import Foundation
import PortContracts
import Simulation
import XCTest

/// 把传输契约（`TransportContract`，为真套接字适配器写的）逐条对内存 fabric 跑一遍，打印每条的结果。
/// 只量、不判：内存 fabric 是仿真，本来就不必条条都过；本表用于明确仿真与真实套接字之间的契约差异。
///
/// 平时不跑（每条不过的条款都要等满时限，一遍十几秒）。要重新出表：
/// `CASTLINK_GAP_TABLE=1 swift test --filter InMemoryFabricTransportGapTable`，看以 GAP 开头的行。
final class InMemoryFabricTransportGapTable: XCTestCase {
    // 早先这里垫过一层，把端口 0 换成一个没用过的端口号：那时内存 fabric 不分配端口（监听端口 0，报出来的还是
    // 0），大多数条款第一步就停了。现在端口写 0 由内存 fabric 自己挑，原样跑就看得到后面的行为，那一层去掉了。
    func testPrintTableAsIs() async {
        await table("原样") { InMemoryFabric() }
    }

    private func table(_ label: String, _ make: @escaping @Sendable () -> any TransportFabric) async {
        // 没点名就什么都不做（不标成「跳过」：全量测试的跳过数是 0，别让一张表把它变成 2）。
        guard ProcessInfo.processInfo.environment["CASTLINK_GAP_TABLE"] != nil else { return }
        for (index, clause) in TransportContract.clauses.enumerated() {
            let fabric = make()
            let setup = TransportContract.Setup(
                fabric: fabric, quickConnectFabric: fabric, quickConnectLimit: 2, sendStallLimit: 2,
                reclaimLimit: 2, churnConnections: 50, lanAddress: nil, patience: 2)
            let started = Date()
            let outcome: String
            do {
                try await clause.run(setup)
                outcome = "过"
            } catch let error as ContractNotApplicable {
                outcome = "不适用：\(error)"
            } catch {
                outcome = "不过：\(error)"
            }
            print(
                String(
                    format: "GAP %@ %2d｜%@｜%.1fs｜%@", label, index + 1, clause.name,
                    Date().timeIntervalSince(started), outcome))
        }
    }
}
