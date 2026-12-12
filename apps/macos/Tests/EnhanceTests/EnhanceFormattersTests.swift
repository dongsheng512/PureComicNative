import DaemonClient
import Enhance
import Foundation
import Testing

@Suite("EnhanceFormatters Tests")
struct EnhanceFormattersTests {
    @Test("Format ETA and job state labels")
    func etaAndStateLabels() {
        #expect(EnhanceFormatters.formatEta(nil) == "估算中")
        #expect(EnhanceFormatters.formatEta(45) == "45 秒")
        #expect(EnhanceFormatters.formatEta(135) == "2 分 15 秒")
        #expect(EnhanceFormatters.formatEta(3900) == "1 小时 05 分")

        #expect(EnhanceFormatters.jobStateLabel("running") == "增强中")
        #expect(EnhanceFormatters.jobStateLabel("done") == "已完成")
        #expect(EnhanceFormatters.isJobActive("running") == true)
        #expect(EnhanceFormatters.isJobActive("done") == false)
        #expect(EnhanceFormatters.isJobActive("failed") == false)
        #expect(EnhanceFormatters.isJobActive("cancelled") == false)
    }

    @Test("Queue position badges number pending jobs sequentially")
    func queuePositionBadges() throws {
        let json = """
        [
          {"jobId":"j1","state":"running","source":"/a.cbz","pagesDone":2,"pagesTotal":10,"stage":"enhance"},
          {"jobId":"j2","state":"pending","source":"/b.cbz","pagesDone":0,"pagesTotal":10},
          {"jobId":"j3","state":"queued","source":"/c.cbz","pagesDone":0,"pagesTotal":10}
        ]
        """
        let jobs = try JSONDecoder().decode([JobStatus].self, from: Data(json.utf8))
        #expect(EnhanceFormatters.queuePosition(for: "j1", in: jobs) == nil)
        #expect(EnhanceFormatters.queuePosition(for: "j2", in: jobs) == 1)
        #expect(EnhanceFormatters.queuePosition(for: "j3", in: jobs) == 2)
        #expect(EnhanceFormatters.jobBadgeText(for: jobs[0], in: jobs) == "enhance")
        #expect(EnhanceFormatters.jobBadgeText(for: jobs[1], in: jobs) == "排队 #1")
        #expect(EnhanceFormatters.jobBadgeText(for: jobs[2], in: jobs) == "排队 #2")
    }

    @Test("Cache group labels and data URL image decoding")
    func cacheLabelsAndDataUrl() {
        #expect(EnhanceFormatters.cacheGroupLabel(.readerEnhance) == "阅读器 AI 增强缓存")
        #expect(EnhanceFormatters.cacheGroupLabel(.jobs) == "整本增强任务目录")

        let tinyPngDataUrl = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="
        let img = EnhanceFormatters.decodeDataURLImage(tinyPngDataUrl)
        #expect(img != nil)
        #expect(EnhanceFormatters.decodeDataURLImage("invalid") == nil)
    }

    @Test("EngineCatalog filters Golden 3, migrates waifu2x, and clamps scale/noise")
    func engineCatalogCapabilities() throws {
        let json = """
        [
          {"id":"waifu2x-coreml","label":"Waifu2x","available":true,"detail":"","scales":[2],"models":[]},
          {"id":"realesrgan-coreml","label":"Real-ESRGAN","available":true,"detail":"","scales":[4],"models":[]},
          {"id":"realcugan-coreml","label":"Real-CUGAN","available":true,"detail":"","scales":[2],"models":[
            {"id":"n0","label":"保守"},
            {"id":"n1","label":"轻度"},
            {"id":"n2","label":"标准"},
            {"id":"n3","label":"强力"}
          ]},
          {"id":"animevideo-coreml","label":"AnimeVideo","available":true,"detail":"","scales":[4],"models":[]}
        ]
        """
        let raw = try JSONDecoder().decode([EngineInfo].self, from: Data(json.utf8))

        let profiles = EngineCatalog.profiles(from: raw)
        #expect(profiles.map(\.id) == ["realcugan-coreml", "animevideo-coreml", "realesrgan-coreml"])

        #expect(EngineCatalog.normalizeEngineId("waifu2x-coreml") == "realcugan-coreml")
        #expect(EngineCatalog.normalizeEngineId("realcugan") == "realcugan-coreml")
        #expect(EngineCatalog.normalizeEngineId("auto") == "realcugan-coreml")
        #expect(EngineCatalog.normalizeEngineId("animevideo-coreml") == "animevideo-coreml")

        let cugan = EngineCatalog.profile(id: "realcugan-coreml", in: raw)
        #expect(cugan.clampedScale(4) == 2)
        #expect(cugan.supportsNoise)
        #expect(cugan.clampedNoise(2) == 2)

        let esrgan = EngineCatalog.profile(id: "realesrgan-coreml", in: raw)
        #expect(esrgan.clampedScale(2) == 4)
        #expect(!esrgan.supportsNoise)
        #expect(esrgan.clampedNoise(1) == nil)
    }
}
