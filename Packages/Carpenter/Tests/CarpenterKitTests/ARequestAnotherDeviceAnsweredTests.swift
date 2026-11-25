import CarpenterKitTesting
import Foundation
import Testing

@testable import CarpenterApp
@testable import CarpenterKit

@MainActor
@Suite("A request another device answered", .tags(.membership))
struct ARequestAnotherDeviceAnsweredTests {
    @Test("A device stops showing a request once another of the member's devices has let the new one in")
    func theRequestGoes() async throws {
        let people = try await Gathering.of("alice")
        try await people.secondDevice("tablet", of: "alice")
        let new = try await people.deviceWaitingForApproval("laptop", of: "alice")
        let pending = try #require(new.pendingDevice?.id)
        let phone = people["alice"], tablet = people["tablet"]
        for _ in 0..<12 where !phone.deviceRequests.contains(where: { $0.device == pending }) {
            await phone.refreshDeviceSync()
            try await people.quiesce()
        }
        try #require(phone.deviceRequests.contains { $0.device == pending }, "precondition: the phone shows the request")

        try await tablet.approveNewDevice(new)
        for _ in 0..<12 where phone.deviceRequests.contains(where: { $0.device == pending }) {
            await phone.refreshDeviceSync()
            try await people.quiesce()
        }
        #expect(phone.deviceRequests.isEmpty, "letting it in again would issue a second certificate")
    }
}
