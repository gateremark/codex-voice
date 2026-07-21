import XCTest
@testable import CodexVoiceCore

final class PCM16LEAssemblerTests: XCTestCase {
    func testOneByteNetworkChunksReassembleLosslessly() throws {
        let source = Data((0..<18).map(UInt8.init))
        var assembler = PCM16LEAssembler()
        var output = Data()

        for byte in source {
            for chunk in assembler.append(Data([byte]), targetFrames: 3) {
                output.append(chunk)
            }
        }
        if let final = try assembler.finish() {
            output.append(final)
        }

        XCTAssertEqual(output, source)
    }

    func testArbitraryOddChunksEmitOnlyCompleteSamples() throws {
        let source = Data((0..<22).map(UInt8.init))
        var assembler = PCM16LEAssembler()
        var output: [Data] = []

        output += assembler.append(source.prefix(5), targetFrames: 4)
        output += assembler.append(source.dropFirst(5).prefix(9), targetFrames: 4)
        output += assembler.append(source.dropFirst(14), targetFrames: 4)
        if let final = try assembler.finish() {
            output.append(final)
        }

        XCTAssertTrue(output.allSatisfy { $0.count.isMultiple(of: 2) })
        XCTAssertEqual(output.reduce(into: Data(), { $0.append($1) }), source)
    }

    func testTrailingHalfSampleFailsAtEndOfStream() {
        var assembler = PCM16LEAssembler()
        XCTAssertTrue(assembler.append(Data([0x01]), targetFrames: 4).isEmpty)

        XCTAssertThrowsError(try assembler.finish()) { error in
            XCTAssertEqual(
                error as? PCM16LEAssembler.AssemblyError,
                .incompleteSample
            )
        }
    }
}
