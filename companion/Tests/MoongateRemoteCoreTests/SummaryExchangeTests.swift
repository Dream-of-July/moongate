import XCTest
@testable import MoongateRemoteCore

final class SummaryExchangeTests: XCTestCase {
    func testSourceAndOfflineFallback() {
        XCTAssertEqual(SummaryRoute.resolve(stream:false,listed:true,online:true,saved:true,phoneTranscript:true), .phone)
        XCTAssertEqual(SummaryRoute.resolve(stream:true,listed:true,online:true,saved:false), .phone)
        XCTAssertEqual(SummaryRoute.resolve(stream:false,listed:true,online:true,saved:true), .mac)
        XCTAssertEqual(SummaryRoute.resolve(stream:false,listed:true,online:true,saved:false), .mac)
        XCTAssertEqual(SummaryRoute.resolve(stream:false,listed:true,online:false,saved:true), .offlineCopy)
        XCTAssertEqual(SummaryRoute.resolve(stream:false,listed:true,online:false,saved:false), .unavailable)
        XCTAssertEqual(SummaryRoute.resolve(stream:false,listed:false,online:true,saved:true), .phone)
    }

    func testRevisionIncludesCorrectionsAndTiming() throws {
        var sub = RemoteSubtitles(originalLanguage:nil,targetLanguage:"zh",cues:[
            .init(start:0,end:2,original:"Test",translation:"测验")
        ])
        let revision = try sub.summaryRevision()
        let copy = try RemoteJSON.decoder.decode(RemoteSubtitles.self, from: RemoteJSON.encoder.encode(sub))
        XCTAssertEqual(revision, try copy.summaryRevision())
        sub.cues[0].translation = "测试"
        XCTAssertNotEqual(revision, try sub.summaryRevision())
        sub.cues[0].translation = "测验"
        sub.cues[0].start += 0.001
        XCTAssertNotEqual(revision, try sub.summaryRevision())
    }

    func testOfflineSyncExcludesImagesAndRequiresPairing() async throws {
        let edition = RemoteSummary(cueCount:1,overview:"Test",relations:[],chapters:[
            .init(title:"A",lead:"First",seconds:1,jpeg:Data(repeating:1,count:300000),frameSeconds:1.2,
                  paragraphs:[.init(kind:"问题",text:"Why?",seconds:1)],relations:[])
        ])
        let actions: [SummaryAction] = [.inspect,.generate(offer:UUID()),.progress(job:UUID()),.receive(revision:"revision",text:edition.textOnly)]
        let handler = RemoteRequestHandler(source:FakeSource(),gate:PairingGate(store: MemoryDeviceStore()))
        for action in actions {
            let request = RemoteRequest.minutes(itemID:"video",action:action)
            let bytes = try RemoteJSON.encoder.encode(request)
            XCTAssertLessThan(bytes.count, RemoteProtocol.maxRequestBytes)
            XCTAssertEqual(try RemoteJSON.decoder.decode(RemoteRequest.self,from:bytes),request)
            guard case .failure(let failure) = await handler.handle(request,from:"unknown") else { return XCTFail() }
            XCTAssertEqual(failure.code,.notPaired)
        }
    }
}
