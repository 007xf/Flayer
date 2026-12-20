import Foundation
import Testing
import FlayerDomainRules

@Suite("VodExportRules pure domain tests")
struct VodExportRulesTests {
    @Test func constantsAndExactBoundaryLimits() throws {
        #expect(VodExportRules.siteLimit == 256)
        #expect(VodExportRules.byteLimit == 1_048_576)

        // Site count exact boundaries.
        try VodExportRules.validateSiteCount(0)
        try VodExportRules.validateSiteCount(1)
        try VodExportRules.validateSiteCount(255)
        try VodExportRules.validateSiteCount(256)
        #expect(throws: VodExportValidationError.tooManySources) {
            try VodExportRules.validateSiteCount(257)
        }
        #expect(throws: VodExportValidationError.tooManySources) {
            try VodExportRules.validateSiteCount(Int.max)
        }
        #expect(throws: VodExportValidationError.negativeSiteCount) {
            try VodExportRules.validateSiteCount(-1)
        }
        #expect(throws: VodExportValidationError.negativeSiteCount) {
            try VodExportRules.validateSiteCount(Int.min)
        }

        // Serialized byte count exact boundaries.
        try VodExportRules.validateSerializedByteCount(0)
        try VodExportRules.validateSerializedByteCount(1)
        try VodExportRules.validateSerializedByteCount(1_048_575)
        try VodExportRules.validateSerializedByteCount(1_048_576)
        #expect(throws: VodExportValidationError.tooLarge) {
            try VodExportRules.validateSerializedByteCount(1_048_577)
        }
        #expect(throws: VodExportValidationError.tooLarge) {
            try VodExportRules.validateSerializedByteCount(Int.max)
        }
        #expect(throws: VodExportValidationError.negativeByteCount) {
            try VodExportRules.validateSerializedByteCount(-1)
        }
        #expect(throws: VodExportValidationError.negativeByteCount) {
            try VodExportRules.validateSerializedByteCount(Int.min)
        }
    }

    @Test func customAndZeroOrNegativeLimitsClampSafely() throws {
        try VodExportRules.validateSiteCount(0, limit: 0)
        #expect(throws: VodExportValidationError.tooManySources) {
            try VodExportRules.validateSiteCount(1, limit: 0)
        }
        try VodExportRules.validateSiteCount(0, limit: -10)
        #expect(throws: VodExportValidationError.tooManySources) {
            try VodExportRules.validateSiteCount(1, limit: -10)
        }

        try VodExportRules.validateSerializedByteCount(0, limit: 0)
        #expect(throws: VodExportValidationError.tooLarge) {
            try VodExportRules.validateSerializedByteCount(1, limit: 0)
        }
        try VodExportRules.validateSerializedByteCount(0, limit: -5)
        #expect(throws: VodExportValidationError.tooLarge) {
            try VodExportRules.validateSerializedByteCount(1, limit: -5)
        }
    }

    @Test func seededPropertyMonotonicityAndDifferentialPredicateEquivalence() {
        let seed = DomainFuzzSeed.resolve(default: 0x564F_4445_5850_4F52)
        var rng = SeededLCG(seed: seed)

        for iter in 0..<1_000 {
            let limit = rng.nextBool(probability: 0.5) ? VodExportRules.siteLimit : rng.nextInt(in: -16...4_096)
            let count = rng.nextInt(in: -32...4_200)
            let expectedValid = count >= 0 && count <= max(0, limit)

            let boolResult = VodExportRules.isValidSiteCount(count, limit: limit)
            var throwingValid = false
            do {
                try VodExportRules.validateSiteCount(count, limit: limit)
                throwingValid = true
            } catch let error as VodExportValidationError {
                if count < 0 {
                    #expect(
                        error == .negativeSiteCount,
                        "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) count=\(count) limit=\(limit) error=\(error)"
                    )
                } else {
                    #expect(
                        error == .tooManySources,
                        "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) count=\(count) limit=\(limit) error=\(error)"
                    )
                }
            } catch {
                Issue.record("seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) unexpected error \(error)")
            }
            #expect(
                boolResult == expectedValid && throwingValid == expectedValid,
                "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) site count=\(count) limit=\(limit) mismatch"
            )

            let byteLimit = rng.nextBool(probability: 0.5) ? VodExportRules.byteLimit : rng.nextInt(in: -16...2_097_152)
            let byteCount = rng.nextInt(in: -32...2_200_000)
            let expectedByteValid = byteCount >= 0 && byteCount <= max(0, byteLimit)

            let byteBool = VodExportRules.isValidSerializedByteCount(byteCount, limit: byteLimit)
            var byteThrowingValid = false
            do {
                try VodExportRules.validateSerializedByteCount(byteCount, limit: byteLimit)
                byteThrowingValid = true
            } catch let error as VodExportValidationError {
                if byteCount < 0 {
                    #expect(
                        error == .negativeByteCount,
                        "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) byteCount=\(byteCount) byteLimit=\(byteLimit) error=\(error)"
                    )
                } else {
                    #expect(
                        error == .tooLarge,
                        "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) byteCount=\(byteCount) byteLimit=\(byteLimit) error=\(error)"
                    )
                }
            } catch {
                Issue.record("seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) unexpected error \(error)")
            }
            #expect(
                byteBool == expectedByteValid && byteThrowingValid == expectedByteValid,
                "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) byteCount=\(byteCount) byteLimit=\(byteLimit) mismatch"
            )

            // Downward closure for valid non-negative counts.
            if expectedValid && count > 0 {
                #expect(
                    VodExportRules.isValidSiteCount(count - 1, limit: limit),
                    "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) downward closure failed at \(count)"
                )
            }
            if expectedByteValid && byteCount > 0 {
                #expect(
                    VodExportRules.isValidSerializedByteCount(byteCount - 1, limit: byteLimit),
                    "seed=\(DomainFuzzSeed.hex(seed)) iter=\(iter) byte downward closure failed at \(byteCount)"
                )
            }
        }
    }
}
