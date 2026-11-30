import Foundation
import Testing
@testable import MacMaxCore

@Suite("Battery health from BatteryData")
struct BatteryDataAcceptanceTests {
    private let instant = Date(timeIntervalSince1970: 1_700_000_000)
    private var complete: [String: Any] {
        ["CycleCount": 12, "DesignCapacity": 8_000, "NominalChargeCapacity": 6_000,
         "AppleRawMaxCapacity": 4_000, "MaxCapacity": 2_000, "DesignCycleCount9C": 1_000,
         "Temperature": 3_000, "PermanentFailureStatus": 2]
    }

    @Test("The macOS 27 registry shape reports 79 percent with or without nested cycles")
    func macOS27Shape() throws {
        for includeCycles in [false, true] {
            var nested: [String: Any] = ["DesignCapacity": 8_694, "NominalChargeCapacity": 6_884,
                                        "AppleRawMaxCapacity": 6_640, "MaxCapacity": 100]
            if includeCycles { nested["CycleCount"] = 1 }
            let health = try batteryDataValue(["CycleCount": 912, "DesignCycleCount9C": 1_000,
                                              "MaxCapacity": 100, "BatteryInstalled": true, "BatteryData": nested])
            #expect(health == BatteryHealth(cycleCount: 912, designCycleCount: 1_000,
                                           maximumCapacityPercent: 79, temperatureCelsius: nil, condition: .normal))
        }
    }

    @Test("Top-level and fully nested counters preserve the same values and metadata")
    func legacyAndNested() throws {
        #expect(try batteryDataValue(complete) == expectedHealth())
        #expect(try batteryDataValue(["BatteryData": complete]) == expectedHealth())
    }

    @Test("Each key independently falls back only when its top-level key is absent")
    func perKeyPrecedence() throws {
        let cases: [(String, Any, BatteryHealth)] = [
            ("CycleCount", 99, expectedHealth(cycles: 99)),
            ("DesignCapacity", 12_000, expectedHealth(percent: 50)),
            ("NominalChargeCapacity", 2_000, expectedHealth(percent: 25)),
            ("AppleRawMaxCapacity", 2_000, expectedHealth(percent: 25)),
            ("MaxCapacity", 2_000, expectedHealth(percent: 25)),
            ("DesignCycleCount9C", 2_000, expectedHealth(rated: 2_000)),
            ("Temperature", 5_000.5, expectedHealth(temperature: 50.005)),
            ("PermanentFailureStatus", 0, expectedHealth(condition: .normal)),
        ]
        for (key, nestedValue, fallbackHealth) in cases {
            var properties = complete
            if key == "AppleRawMaxCapacity" || key == "MaxCapacity" {
                properties.removeValue(forKey: "NominalChargeCapacity")
                if key == "MaxCapacity" { properties.removeValue(forKey: "AppleRawMaxCapacity") }
                properties[key] = 6_000
            }
            properties["BatteryData"] = [key: nestedValue]
            #expect(try batteryDataValue(properties) == expectedHealth(), "Top-level precedence for \(key)")
            properties.removeValue(forKey: key)
            #expect(try batteryDataValue(properties) == fallbackHealth, "Nested fallback for \(key)")
        }
    }

    @Test("Nested capacity sources retain precedence, eligibility, rounding and clamping")
    func nestedCapacityPrecedence() throws {
        let cases: [([String: Any], Int)] = [
            (["NominalChargeCapacity": 6_000, "AppleRawMaxCapacity": 4_000, "MaxCapacity": 2_000], 75),
            (["NominalChargeCapacity": 0, "AppleRawMaxCapacity": 4_000, "MaxCapacity": 2_000], 50),
            (["AppleRawMaxCapacity": 4_000, "MaxCapacity": 2_000], 50),
            (["AppleRawMaxCapacity": -1, "MaxCapacity": 2_000], 25),
            (["MaxCapacity": 2_000], 25),
            (["DesignCapacity": 8, "NominalChargeCapacity": 1], 13),
            (["NominalChargeCapacity": 9_000], 100),
            (["NominalChargeCapacity": 1], 1),
        ]
        for (capacities, percent) in cases {
            var nested: [String: Any] = ["DesignCapacity": 8_000]
            nested.merge(capacities) { _, new in new }
            let health = try batteryDataValue(["CycleCount": 0, "BatteryData": nested])
            #expect(health.maximumCapacityPercent == percent)
        }
        for maximum in [0, 100] {
            batteryDataFailure(["CycleCount": 0, "BatteryData": ["DesignCapacity": 8_000, "MaxCapacity": maximum]])
        }
    }

    @Test("Invalid required counters and sole capacity sources fail in either location")
    func invalidCounters() {
        for key in ["CycleCount", "DesignCapacity", "NominalChargeCapacity", "AppleRawMaxCapacity", "MaxCapacity"] {
            var valid: [String: Any] = ["CycleCount": 12, "DesignCapacity": 8_000]
            let capacityKey = ["CycleCount", "DesignCapacity"].contains(key) ? "NominalChargeCapacity" : key
            valid[capacityKey] = 6_000
            var invalidValues: [Any] = [-1, 1.5, "invalid", true, false]
            // Zero cycles is valid; zero design capacity and zero sole capacity are not.
            if key != "CycleCount" { invalidValues.append(0) }
            for invalid in invalidValues {
                var broken = valid
                broken[key] = invalid
                batteryDataFailure(broken)
                batteryDataFailure(["BatteryData": broken])
                broken["BatteryData"] = valid
                batteryDataFailure(broken)
            }
        }
    }

    @Test("Invalid optional top-level fields are not repaired by nested values")
    func invalidOptionalPrecedence() throws {
        // Optional fields retain their legacy nil/normal semantics instead of failing the whole reading.
        for key in ["DesignCycleCount9C", "Temperature", "PermanentFailureStatus"] {
            var properties = complete
            properties[key] = "invalid"
            let expected = expectedHealth(rated: key == "DesignCycleCount9C" ? nil : 1_000,
                                          temperature: key == "Temperature" ? nil : 30,
                                          condition: key == "PermanentFailureStatus" ? .normal : .serviceRecommended)
            #expect(try batteryDataValue(["BatteryData": properties]) == expected)
            properties["BatteryData"] = complete
            #expect(try batteryDataValue(properties) == expected)
        }
    }

    @Test("An ineligible top-level capacity blocks its nested twin but allows the next source")
    func ineligibleTopLevelCapacity() throws {
        let health = try batteryDataValue(["CycleCount": 12, "NominalChargeCapacity": 0,
                                          "BatteryData": complete])
        #expect(health.maximumCapacityPercent == 50)
        batteryDataFailure(["CycleCount": 12, "DesignCapacity": 8_000, "MaxCapacity": 100,
                            "BatteryData": ["MaxCapacity": 6_000]])
    }

    @Test("Malformed BatteryData is absent and missing design capacity fails")
    func malformedOrMissingData() throws {
        for malformed: Any in ["invalid", [1, 2], 42] {
            var properties = complete
            properties["BatteryData"] = malformed
            #expect(try batteryDataValue(properties) == expectedHealth())
            properties.removeValue(forKey: "DesignCapacity")
            batteryDataFailure(properties)
        }
        var missingDesign = complete
        missingDesign.removeValue(forKey: "DesignCapacity")
        batteryDataFailure(["CycleCount": 12, "BatteryData": missingDesign])
    }

    @Test("An explicitly absent battery stays unavailable even with complete nested data")
    func absentBatteryWithData() {
        for installed: Any in [0, false] {
            let reading = BatteryHealthParser.parse(["BatteryInstalled": installed, "BatteryData": complete], at: instant)
            if case let .unavailable(reason) = reading { #expect(!reason.isEmpty) }
            else { Issue.record("An absent battery must be unavailable") }
        }
    }

    private func expectedHealth(cycles: Int = 12, rated: Int? = 1_000, percent: Int = 75,
                                temperature: Double? = 30, condition: BatteryCondition = .serviceRecommended) -> BatteryHealth {
        BatteryHealth(cycleCount: cycles, designCycleCount: rated, maximumCapacityPercent: percent,
                      temperatureCelsius: temperature, condition: condition)
    }

    private func batteryDataValue(_ properties: [String: Any]) throws -> BatteryHealth {
        let reading = BatteryHealthParser.parse(properties, at: instant)
        if case let .ok(_, source, at) = reading {
            #expect(source == "AppleSmartBattery")
            #expect(at == instant)
        }
        return try #require(reading.value)
    }

    private func batteryDataFailure(_ properties: [String: Any]) {
        let reading = BatteryHealthParser.parse(properties, at: instant)
        if case let .failed(reason) = reading { #expect(!reason.isEmpty) }
        else { Issue.record("Invalid battery counters must fail") }
    }
}
