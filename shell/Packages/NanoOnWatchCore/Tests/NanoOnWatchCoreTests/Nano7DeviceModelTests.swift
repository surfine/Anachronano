import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite("nano 7 device model names")
struct Nano7DeviceModelTests {
    @Test("Known identifiers map to iPhone names, including the ticket's neighbours")
    func knownNames() {
        #expect(Nano7DeviceModel.name(for: "iPhone18,3") == "iPhone 17")
        #expect(Nano7DeviceModel.name(for: "iPhone18,1") == "iPhone 17 Pro")
        #expect(Nano7DeviceModel.name(for: "iPhone18,5") == "iPhone 17e")
        #expect(Nano7DeviceModel.name(for: "iPhone11,8") == "iPhone XR")
        #expect(Nano7DeviceModel.name(for: "iPhone12,8") == "iPhone SE (2nd generation)")
        #expect(Nano7DeviceModel.name(for: "  iPhone16,1 \n") == "iPhone 15 Pro")
    }

    @Test("An unknown identifier is shown as itself")
    func unknownPassesThrough() {
        #expect(Nano7DeviceModel.name(for: "iPhone99,9") == "iPhone99,9")
        #expect(Nano7DeviceModel.name(for: "arm64") == "arm64")
        #expect(Nano7DeviceModel.name(for: "") == "")
    }

    @Test("Simulator shows the modelled device, not arm64; a device uses uname")
    func identifierSources() {
        #expect(Nano7DeviceModel.identifier(environment: ["SIMULATOR_MODEL_IDENTIFIER": "iPhone18,3"], machine: "arm64") == "iPhone18,3")
        #expect(Nano7DeviceModel.identifier(environment: ["SIMULATOR_MODEL_IDENTIFIER": ""], machine: "arm64") == "arm64")
        #expect(Nano7DeviceModel.identifier(environment: [:], machine: "iPhone16,2") == "iPhone16,2")
        #expect(Nano7DeviceModel.name(for: Nano7DeviceModel.identifier(environment: ["SIMULATOR_MODEL_IDENTIFIER": "iPhone18,1"], machine: "arm64")) == "iPhone 17 Pro")
    }

    @Test("Every table entry has a name, and the table covers current iPhone families")
    func tableIntegrity() {
        #expect(Nano7DeviceModel.names.count >= 45)
        #expect(Nano7DeviceModel.names.values.allSatisfy { $0.contains("iPhone") })
        #expect(Set(Nano7DeviceModel.names.values).count == Nano7DeviceModel.names.count)
    }
}
