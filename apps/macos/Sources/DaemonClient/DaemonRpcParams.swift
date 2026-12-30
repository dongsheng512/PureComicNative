import Foundation

struct RpcRequestEnvelope<Params: Encodable>: Encodable {
    let id: UInt64
    let method: String
    let params: Params
}

struct EmptyParams: Encodable {}

struct AddPathParams: Encodable {
    let path: String
}

struct RemoveEntryParams: Encodable {
    let id: String
}

struct PreviewScanParams: Encodable {
    let root: String
}

struct ImportPathsParams: Encodable {
    let paths: [String]
}

struct TouchLibraryParams: Encodable {
    let path: String
    let page: UInt32?
}

struct SetEntryMetaParams: Encodable {
    let id: String
    let starred: Bool?
    let tags: [String]?
}

struct AddReadTimeParams: Encodable {
    let path: String
    let seconds: UInt64
}

struct CreateCollectionParams: Encodable {
    let title: String
    let entryIds: [String]
}

struct CollectionAddEntriesParams: Encodable {
    let id: String
    let entryIds: [String]
}

struct CollectionRemoveEntryParams: Encodable {
    let id: String
    let entryId: String
}

struct CollectionMoveEntryParams: Encodable {
    let id: String
    let entryId: String
    let delta: Int32
}

struct CollectionRenameParams: Encodable {
    let id: String
    let title: String
}

struct CollectionDissolveParams: Encodable {
    let id: String
}

struct CollectionSetCoverParams: Encodable {
    let id: String
    let entryId: String?
}

struct CollectionSetOrderParams: Encodable {
    let id: String
    let entryIds: [String]
}

struct ValidateExternalOpenPathParams: Encodable {
    let path: String
}

struct JobIdParams: Encodable {
    let jobId: String
}

struct PathParams: Encodable {
    let path: String
}

struct EstimateDiskUsageParams: Encodable {
    let path: String
    let scale: UInt8
    let engine: String?
    let imageFormat: String?
    let outputDir: String?
    let jpegQuality: UInt8?
    let outputMaxSide: UInt32?
}

struct PreviewPageParams: Encodable {
    let source: String
    let pageIndex: UInt32
    let options: EnhanceOptionsDto?
}

struct CacheGroupParams: Encodable {
    let id: CacheGroupId
}

struct CacheEntryParams: Encodable {
    let id: CacheGroupId
    let key: String
}

struct CacheBookPartsParams: Encodable {
    let parts: [CachePartRef]
}

struct ReaderStateParams: Encodable {
    let jobId: String?
    let source: String?
}

struct PreparePagesParams: Encodable {
    let jobId: String?
    let source: String?
    let pageIndexes: [UInt32]
    let preferOriginal: Bool
}

struct EnhancePagesParams: Encodable {
    let source: String?
    let jobId: String?
    let pageIndexes: [UInt32]
    let options: EnhanceOptionsDto?
}

struct PreheatParams: Encodable {
    let options: EnhanceOptionsDto?
}

struct RawResponseEnvelope<ResultType: Decodable>: Decodable {
    let id: UInt64
    let result: ResultType?
    let error: DaemonRpcError?
}

struct RawEventEnvelope<Payload: Decodable>: Decodable {
    let event: String
    let payload: Payload
}

enum RawStdoutFrame: Decodable {
    case response(id: UInt64)
    case ready(DaemonReadyPayload)
    case progress(JobProgressEvent)
    case unknownEvent(String)
    case empty

    private enum CodingKeys: String, CodingKey {
        case id
        case event
        case payload
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let id = try container.decodeIfPresent(UInt64.self, forKey: .id) {
            self = .response(id: id)
            return
        }
        if let event = try container.decodeIfPresent(String.self, forKey: .event) {
            switch event {
            case "daemon.ready":
                let payload = try container.decode(DaemonReadyPayload.self, forKey: .payload)
                self = .ready(payload)
            case "job.progress":
                let payload = try container.decode(JobProgressEvent.self, forKey: .payload)
                self = .progress(payload)
            default:
                self = .unknownEvent(event)
            }
            return
        }
        self = .empty
    }
}
