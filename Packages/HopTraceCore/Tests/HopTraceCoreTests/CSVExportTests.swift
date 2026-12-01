import Foundation
import Testing
@testable import HopTraceCore
@testable import HopTraceEngine

@Suite struct CSVExportTests {
    @Test func escaping() {
        #expect(CSVExport.field("plain") == "plain")
        #expect(CSVExport.field("a,b") == "\"a,b\"")
        #expect(CSVExport.field("say \"hi\"") == "\"say \"\"hi\"\"\"")
        #expect(CSVExport.field("l1\nl2") == "\"l1\nl2\"")
        #expect(CSVExport.field("") == "")
    }

    @Test func isoTime() {
        #expect(CSVExport.iso8601(Date(timeIntervalSince1970: 0)) == "1970-01-01T00:00:00.000Z")
        #expect(CSVExport.iso8601(Date(timeIntervalSince1970: 1_780_315_200.25)) == "2026-06-01T12:00:00.250Z")
        #expect(CSVExport.iso8601(Date(timeIntervalSince1970: -0.5)) == "1969-12-31T23:59:59.500Z")
        #expect(CSVExport.iso8601(Date(timeIntervalSince1970: 951_782_400)) == "2000-02-29T00:00:00.000Z")
    }

    @Test func hopTable() {
        let rounds = (0..<4).map { i in
            makeRound(i, hops: [("10.0.0.1", 1.0 + Double(i)), (nil, nil), ("9.9.9.9", 10.0)])
        }
        let csv = CSVExport.hopTable(Stats.compute(rounds)) { $0.description == "10.0.0.1" ? "gw, \"home\"" : nil }
        let lines = csv.components(separatedBy: "\r\n")
        #expect(lines[0] == CSVExport.hopTableHeader.joined(separator: ","))
        #expect(lines[1].contains("1,1,false,10.0.0.1,\"gw, \"\"home\"\"\",,4,4,0,0.00"))
        #expect(lines[2].hasPrefix("1,2,false,,,,4,0,4,100.00"))
        #expect(lines[3].hasPrefix("1,3,true,9.9.9.9,"))
        #expect(lines[4] == "")
        // Every row has the same field count as the header.
        #expect(lines[2].split(separator: ",", omittingEmptySubsequences: false).count == CSVExport.hopTableHeader.count)
    }

    @Test func samplesWithLostHop() {
        let r = makeRound(0, hops: [("10.0.0.1", 1.5), (nil, nil), ("9.9.9.9", 12.25)])
        let lines = CSVExport.samples([r]).components(separatedBy: "\r\n")
        let t = CSVExport.iso8601(r.time)
        #expect(lines[0] == "time,round,route_id,ttl,destination,address,rtt_ms,status")
        #expect(lines[1] == "\(t),0,1,1,false,10.0.0.1,1.500,answered")
        #expect(lines[2] == "\(t),0,1,2,false,,,lost")
        #expect(lines[3] == "\(t),0,1,3,true,9.9.9.9,12.250,answered")
        #expect(lines.count == 5)
    }

    @Test func samplesLostDestination() {
        let r = makeRound(1, hops: [("10.0.0.1", 1.0), ("-", nil)], destinationAnswered: false)
        let lines = CSVExport.samples([r]).components(separatedBy: "\r\n")
        #expect(lines[2].hasSuffix(",1,1,2,false,,,not_probed"))
        #expect(lines[3].hasSuffix(",1,1,,true,,,lost"))
    }

    @Test func streamsInChunks() throws {
        let rounds = (0..<2000).map { makeRound($0, hops: [("10.0.0.1", 1), ("9.9.9.9", 2)]) }
        var chunks: [String] = []
        CSVExport.writeSamples(rounds, chunkSize: 4096) { chunks.append($0) }
        #expect(chunks.count > 5)
        let all = chunks.joined()
        #expect(all.components(separatedBy: "\r\n").count == 2000 * 2 + 2)
        #expect(all == CSVExport.samples(rounds))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hoptrace-\(UUID().uuidString).csv")
        defer { try? FileManager.default.removeItem(at: url) }
        try CSVExport.writeSamples(rounds, to: url)
        #expect(try String(contentsOf: url, encoding: .utf8) == all)
    }
}
