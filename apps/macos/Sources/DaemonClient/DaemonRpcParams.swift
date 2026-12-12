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

struct RawFrameHeader: Decodable {
    let id: UInt64?
    let event: String?
    let error: DaemonRpcError?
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
