import AVCore
@testable import AVModels
import Foundation
import Testing

@Suite(.timeLimit(.minutes(1))) struct CatalogueTests {
    private func manifest() throws -> ModelManifest {
        let url = try ModelCatalogue.manifestURL(try #require(ModelCatalogue.manifestNames.first))
        return try ModelManifest.decode(Data(contentsOf: url))
    }

    @Test func bundledManifestIsConsistent() throws {
        let manifest = try manifest()
        for variant in manifest.model.variants {
            let files = variant.files
            #expect(files.reduce(0) { $0 + $1.sizeBytes } == variant.totalSizeBytes)
            #expect(Set(files.map { $0.path.lowercased() }).count == files.count)
            #expect(files.allSatisfy { !$0.path.contains("..") && !$0.path.hasPrefix("/") && !$0.path.contains("\\") })
            #expect(files.allSatisfy { SafePath.isHex($0.sha256, count: 64) })
            _ = try manifest.pinnedModel(variant: variant.id)
        }
        #expect(manifest.model.revision.wholeMatch(of: /[0-9a-f]{40}/) != nil)
        #expect(manifest.model.host == "huggingface.co")
    }

    @Test func bundledCatalogueHasTheFilesTheEngineLoads() throws {
        let catalogue = try ModelCatalogue.bundled()
        let model = try #require(catalogue[ModelCatalogue.parakeetV3])
        #expect(catalogue.models.filter { $0.languages == nil }.map(\.id) == [
            ModelCatalogue.parakeetV3, ModelCatalogue.speakers, ModelCatalogue.speakersNemotron, ModelCatalogue.summaryBonsai,
            ModelCatalogue.summaryGemma,
        ])
        #expect(model.repository == "FluidInference/parakeet-tdt-0.6b-v3-coreml")
        #expect(model.revision == "7dd20fe6b1797d35f5e3307e8b1732d9a178edfe")
        #expect(Set(model.files.map { $0.path.components(separatedBy: "/")[0] }) == [
            "Preprocessor.mlmodelc", "Encoder_v2.mlmodelc", "Decoder.mlmodelc", "JointDecisionv3.mlmodelc",
            "parakeet_vocab.json",
        ])
        #expect(model.variant == "int8-v2" && model.descriptor.variant == "int8-v2")
        #expect(model.files.count == 20 && model.totalSizeBytes == 632_169_729)
        #expect(model.files.filter { $0.path.hasPrefix("Encoder_v2.mlmodelc/") }.count == 4)
        #expect(model.descriptor.downloadSize == model.files.reduce(0) { $0 + $1.sizeBytes })
        // The model's page names one in its metadata and the other in its text. Both are shown.
        #expect(model.descriptor.license == "CC-BY-4.0, Apache-2.0")
        #expect(model.attribution.contains("NVIDIA") && model.attribution.contains("FluidInference"))
        for file in model.files {
            for source in model.sources {
                let url = try #require(URL(string: "https://\(source.host)\(source.urlPath(of: file))"))
                #expect(DownloadPolicy.production.allows(url))
                #expect(url.path.contains("/\(source.repository)/resolve/\(source.revision)/"))
            }
        }
    }

    @Test func theSpeakerModelsArePinned() throws {
        let model = try #require(try ModelCatalogue.bundled()[ModelCatalogue.speakers])
        #expect(model.original == ModelSource(
            host: "huggingface.co", repository: "FluidInference/speaker-diarization-coreml", revision: "7eab74f3463c736418d0eb10296261ae581146c9"
        ))
        #expect(model.files.count == 21 && model.totalSizeBytes == 21_599_417)
        #expect(Set(model.files.map { $0.path.components(separatedBy: "/")[0] }) == [
            "Segmentation.mlmodelc", "FBank.mlmodelc", "Embedding.mlmodelc", "PldaRho.mlmodelc", "plda-parameters.json",
        ])
        // The licence asks for every author, a link to it and a word on what was changed.
        #expect(model.license == "CC-BY-4.0")
        for name in ["pyannote", "WeSpeaker", "BUT Speech@FIT", "Fluid Inference", "Modified", "creativecommons.org/licenses/by/4.0"] {
            #expect(model.attribution.contains(name), "\(name)")
        }
        #expect(DownloadPolicy.production.allows(try #require(URL(string: "https://huggingface.co\(model.original.urlPath(of: model.files[0]))"))))
    }

    @Test(arguments: [
        (ModelCatalogue.speakersNemotron, 102_096_652, 6, "s32-split-w8a8", ["NVIDIA", "Fluid Inference", "openmdw.ai/license/1-1"]),
        (ModelCatalogue.summaryBonsai, 2_556_640_128, 1, "Q2_0", ["Prism ML", "Alibaba Cloud", "Apache"]),
        (ModelCatalogue.summaryGemma, 4_590_807_392, 1, "Q4_0", ["Google", "ggml-org", "Apache"]),
    ] as [(ModelID, Int64, Int, String, [String])])
    func theLaterModelsArePinned(_ id: ModelID, _ bytes: Int64, _ files: Int, _ variant: String, _ credits: [String]) throws {
        let model = try #require(try ModelCatalogue.bundled()[id])
        #expect(model.totalSizeBytes == bytes && model.files.count == files && model.variant == variant)
        #expect(model.isCopiedAtLoad == (id == ModelCatalogue.speakersNemotron))
        for credit in credits { #expect(model.attribution.contains(credit), "\(credit)") }
        #expect(DownloadPolicy.production.allows(try #require(URL(string: "https://huggingface.co\(model.original.urlPath(of: model.files[0]))"))))
    }

    /// Our own copy comes first and the original after it. The digest is the one from before
    /// there was a copy: an installed set carries it, so with another one everybody would be
    /// asked to download the model again.
    @Test(arguments: [
        (ModelCatalogue.parakeetV3, "a2829cfd68370ad49e6cf83b3340cef96d303a36", "ea942e79078ca94ad86ebacb6e69df5ea8748cd4c6088cd7abce0f3dadd4e77b"),
        (ModelCatalogue.speakers, "f6b886d1be043a1f44b88f8744eb0186a4718947", "4a955e81252926822b21cbdfe053963dce788576be69702d0bcd838b60a1951a"),
        (ModelCatalogue.speakersNemotron, "d6f4db2c3ec2685cc17075e55be2589fdca28867", "6e8d65798e04a481cc05a3ca394b65058fe9d75b2bde46c8586d67063e3d0376"),
        (ModelCatalogue.summaryBonsai, "67dcf7d701ffabb2d7f4966172797d19af874874", "79f0bf90f6012c64423797cab7f1651996ef304aadc16a4174e3698153caed6b"),
        (ModelCatalogue.summaryGemma, "a0662826eccb2b73d9f22f61690e5f235db6f0b8", "e6fc9c960c7090545f4b080ecca0050fc58ec4ad73bdcacd2059b438af8e2592"),
    ])
    func ourCopyIsAskedFirstAndDoesNotChangeTheSet(id: ModelID, revision: String, digest: String) throws {
        let model = try #require(try ModelCatalogue.bundled()[id])
        let copy = ModelSource(host: "huggingface.co", repository: "avanevis/\(id.rawValue)", revision: revision)
        #expect(model.sources == [copy, model.original] && model.original.repository != copy.repository)
        #expect(model.attribution.contains("https://huggingface.co/\(copy.repository)"))
        #expect(model.manifestDigest == digest)
    }

    @Test(arguments: [
        ModelSource(host: "example.com", repository: "a/b", revision: Rig.revisionA),
        ModelSource(host: "huggingface.co", repository: "a/../b", revision: Rig.revisionA),
        ModelSource(host: "huggingface.co", repository: "a/b", revision: "main"),
    ])
    func aMirrorIsCheckedLikeTheOriginal(mirror: ModelSource) {
        #expect(throws: ModelCatalogueError.self) {
            try PinnedModel(
                id: Rig.id, name: "n", purpose: "p", host: "huggingface.co", repository: "a/b", revision: Rig.revisionA,
                license: "l", attribution: "a", variant: "v", files: [file("a")], mirror: mirror
            )
        }
    }

    /// Its source publishes no SHA-256 for this one, so it was computed.
    @Test func theEncoderProgramIsPinnedBySHA256() throws {
        let model = try #require(try ModelCatalogue.bundled()[ModelCatalogue.parakeetV3])
        let file = try #require(model.files.first { $0.path == "Encoder_v2.mlmodelc/model.mil" })
        #expect(file.sizeBytes == 1_002_653)
        #expect(file.sha256 == "abc621390840dd064e6833dc098101706621e47e17119ead904f8c383211dd1d")
    }

    /// A blob ID does not stand in for it.
    @Test func aFileWithoutASHA256MakesTheCatalogueInvalid() throws {
        let url = try ModelCatalogue.manifestURL(try #require(ModelCatalogue.manifestNames.first))
        let text = try String(contentsOf: url, encoding: .utf8)
        let hash = #""sha256": "abc621390840dd064e6833dc098101706621e47e17119ead904f8c383211dd1d","#
        #expect(text.contains(hash) && text.contains(#""gitBlobSHA1": "af2fb4d2179bdff0eb165993269a8a40eeae6580""#))
        for replacement in ["", #""sha256": null,"#, #""sha256": "","#] {
            #expect(throws: (any Error).self) {
                try ModelManifest.decode(Data(text.replacingOccurrences(of: hash, with: replacement).utf8)).pinnedModel()
            }
        }
    }

    /// What earlier versions of the app installed is still recognised as that.
    @Test func theEarlierVariantIsUnchanged() throws {
        let manifest = try manifest()
        let old = try manifest.pinnedModel(variant: "int8")
        #expect(old.files.count == 21 && old.totalSizeBytes == 483_105_645)
        #expect(old.manifestDigest == "b6224eb4bfbc3a121f92d08304798505f0c6ddf7c220ada9cb405684416b3585")
        // Everything but the encoder is the same in both.
        let new = try manifest.pinnedModel()
        #expect(old.files.filter { !$0.path.hasPrefix("Encoder.") } == new.files.filter { !$0.path.hasPrefix("Encoder_v2.") })
    }

    @Test func theDigestCoversTheHash() throws {
        let digests = try ["0", "1"].map { try model(files: [file("a", hash: String(repeating: $0, count: 64))]).manifestDigest }
        #expect(digests[0] != digests[1])
    }

    /// The variant stands on a line of its own in the text of the digest, before
    /// the files. With line breaks in it, two sets could have the same digest.
    @Test(arguments: ["v\na\t1\t\(String(repeating: "0", count: 64))", "v ", "../v", ""])
    func aVariantMustBeAPlainName(variant: String) throws {
        #expect(throws: ModelCatalogueError.self) { try model(variant: variant, files: [file("b")]) }
    }

    @Test func aSecondVariantFitsTheManifest() throws {
        var manifest = try manifest()
        var second = manifest.model.variants[0]
        second.id = "int4"
        second.files.removeLast()
        second.totalSizeBytes = second.files.reduce(0) { $0 + $1.sizeBytes }
        manifest.model.variants.append(second)
        let first = try manifest.pinnedModel()
        let other = try manifest.pinnedModel(variant: "int4")
        #expect(first.variant == "int8-v2" && other.variant == "int4")
        #expect(first.manifestDigest != other.manifestDigest)
        #expect(throws: ModelCatalogueError.self) { try manifest.pinnedModel(variant: "none") }
        manifest.model.variants[0].totalSizeBytes += 1
        #expect(throws: ModelCatalogueError.self) { try manifest.pinnedModel() }
    }

    @Test(arguments: [
        "../x", "a/../../x", "/etc/passwd", "a//b", "a/", "", ".", "..", ".hidden", "a/.trash", "a\\b", "a\0b",
        "%2e%2e/x", "é", "installed.json", "installed.json/weight.bin", "Installed.JSON/a/b", "a?b", "a#b",
    ])
    func hostilePathsAreRefused(path: String) {
        #expect(throws: ModelCatalogueError.self) { try model(files: [file(path)]) }
    }

    @Test func otherHostileFieldsAreRefused() throws {
        _ = try model(files: [file("a/b"), file("a/c")])
        #expect(throws: ModelCatalogueError.self) { try model(files: [file("a/b"), file("A/B")]) }
        #expect(throws: ModelCatalogueError.self) { try model(files: [file("a"), file("a/b")]) }
        #expect(throws: ModelCatalogueError.self) { try model(files: []) }
        #expect(throws: ModelCatalogueError.self) { try model(files: [file("a", size: 0)]) }
        #expect(throws: ModelCatalogueError.self) { try model(files: [file("a", size: .max), file("b")]) }
        #expect(throws: ModelCatalogueError.self) { try model(files: [file("a", hash: String(repeating: "A", count: 64))]) }
        #expect(throws: ModelCatalogueError.self) { try model(files: [file("a", hash: "ab")]) }
        #expect(throws: ModelCatalogueError.self) { try model(files: [file("a", hash: "")]) }
        #expect(throws: ModelCatalogueError.self) { try model(id: "..", files: [file("a")]) }
        #expect(throws: ModelCatalogueError.self) { try model(revision: "main", files: [file("a")]) }
        #expect(throws: ModelCatalogueError.self) { try model(host: "example.com", files: [file("a")]) }
        #expect(throws: ModelCatalogueError.self) { try model(repository: "a/../b", files: [file("a")]) }
    }

    @Test func consentFactsNameEverything() throws {
        let model = try #require(try ModelCatalogue.bundled()[ModelCatalogue.parakeetV3])
        let facts = model.consentFacts(deviceName: "iPad", locale: Locale(identifier: "en_US"))
        #expect(facts.modelName == "Parakeet v3")
        #expect(facts.downloadBytes == 632_169_729)
        #expect(facts.downloadSize == "632.2 MB (632,169,729 bytes)")
        #expect(facts.source == "huggingface.co/avanevis/parakeet-tdt-0.6b-v3-coreml, or from huggingface.co/FluidInference/parakeet-tdt-0.6b-v3-coreml if that is not available")
        #expect(model.descriptor.source == facts.source)
        #expect(facts.revision == "7dd20fe")
        #expect(facts.license == "CC-BY-4.0, Apache-2.0")
        #expect(facts.privacy == "Stays on this iPad and is used only here.")
        #expect(!facts.purpose.isEmpty)
    }

    private func file(_ path: String, size: Int64 = 1, hash: String = String(repeating: "0", count: 64)) -> PinnedFile {
        PinnedFile(path: path, sizeBytes: size, sha256: hash)
    }

    private func model(
        id: String = "m", host: String = "huggingface.co", repository: String = "a/b",
        revision: String = Rig.revisionA, variant: String = "v", files: [PinnedFile]
    ) throws -> PinnedModel {
        try PinnedModel(
            id: ModelID(rawValue: id), name: "n", purpose: "p", host: host, repository: repository,
            revision: revision, license: "l", attribution: "a", variant: variant, files: files
        )
    }
}

@Suite(.timeLimit(.minutes(1))) struct DownloadRulesTests {
    @Test func productionHostsAreFixed() {
        #expect(DownloadPolicy.production.scheme == "https")
        #expect(DownloadPolicy.production.hosts == ["huggingface.co", "us.aws.cdn.hf.co"])
        #expect(PinnedModelStore.Environment.live.origin(ModelSource(host: "huggingface.co", repository: "a/b", revision: "c"))
            == URL(string: "https://huggingface.co"))
        #expect(PinnedModelStore.Environment.live.policy.hosts == DownloadPolicy.production.hosts)
    }

    @Test(arguments: [
        ("https://huggingface.co/a", true),
        ("https://us.aws.cdn.hf.co/a?signature=x", true),
        ("https://HuggingFace.co:443/a", true),
        ("http://huggingface.co/a", false),
        ("https://huggingface.co:8443/a", false),
        ("https://huggingface.co.example.com/a", false),
        ("https://evil.hf.co/a", false),
        ("https://user:pw@huggingface.co/a", false),
        ("https://huggingface.co@example.com/a", false),
        ("file:///etc/passwd", false),
        ("https://hugging%66ace.co/a", false),
        ("https://huggingface.co:/a", false),
        ("https://huggingface.co:", false),
    ])
    func productionPolicy(address: String, allowed: Bool) throws {
        #expect(DownloadPolicy.production.allows(try #require(URL(string: address))) == allowed)
    }

    @Test func waitReasons() {
        let metered = NetworkFacts(hasConnection: true, isMetered: true)
        let wifi = NetworkFacts(hasConnection: true, isMetered: false)
        let none = NetworkFacts(hasConnection: false, isMetered: false)
        #expect(DownloadRules.waitReason(network: metered, allowsCellular: false) == .waitingForWiFi)
        #expect(DownloadRules.waitReason(network: metered, allowsCellular: true) == .waitingForConnection)
        #expect(DownloadRules.waitReason(network: wifi, allowsCellular: false) == .waitingForConnection)
        #expect(DownloadRules.waitReason(network: none, allowsCellular: false) == .waitingForConnection)
        #expect(DownloadRules.waitReason(network: nil, allowsCellular: false) == .waitingForConnection)
        #expect(!DownloadRules.isUsable(metered, allowsCellular: false) && DownloadRules.isUsable(metered, allowsCellular: true))
        #expect(DownloadRules.isUsable(wifi, allowsCellular: false))
        #expect(!DownloadRules.isUsable(none, allowsCellular: true) && !DownloadRules.isUsable(nil, allowsCellular: true))
    }

    @Test func sessionKeepsNothing() {
        for allowed in [false, true] {
            let configuration = DownloadRules.configuration(allowsCellular: allowed)
            #expect(configuration.httpCookieStorage == nil && configuration.urlCache == nil)
            #expect(configuration.urlCredentialStorage == nil && configuration.identifier == nil)
            #expect(configuration.waitsForConnectivity)
            #expect(configuration.allowsCellularAccess == allowed)
            #expect(configuration.allowsExpensiveNetworkAccess == allowed)
            #expect(configuration.allowsConstrainedNetworkAccess == allowed)
        }
    }

    @Test func transientErrors() {
        #expect(DownloadRules.isTransient(.networkConnectionLost) && DownloadRules.isTransient(.timedOut))
        for status in [401, 403, 404, 410, 500, 503] { #expect(DownloadRules.meansUnavailable(httpStatus: status)) }
        for status in [200, 206, 400, 408, 416, 429] { #expect(!DownloadRules.meansUnavailable(httpStatus: status)) }
        #expect(!DownloadRules.isTransient(.serverCertificateUntrusted) && !DownloadRules.isTransient(.cancelled))
        #expect(DownloadRules.isTransient(httpStatus: 503) && !DownloadRules.isTransient(httpStatus: 404))
    }

    @Test func responsePlans() {
        func plan(_ status: Int, _ range: String? = nil, _ length: Int64? = nil, from offset: Int64) -> DownloadRules.ResponsePlan {
            DownloadRules.plan(status: status, contentRange: range, contentLength: length, offset: offset, expectedSize: 100)
        }
        #expect(plan(200, nil, 100, from: 0) == .write(at: 0))
        #expect(plan(200, nil, 100, from: 40) == .write(at: 0))
        #expect(plan(200, nil, 99, from: 0) == .wrongSize)
        #expect(plan(206, "bytes 40-99/100", 60, from: 40) == .write(at: 40))
        #expect(plan(206, "bytes 40-99/*", 60, from: 40) == .write(at: 40))
        #expect(plan(206, "bytes 41-99/100", 59, from: 40) == .startOver)
        #expect(plan(206, "bytes 40-98/100", 59, from: 40) == .startOver)
        #expect(plan(206, "bytes 40-199/200", 160, from: 40) == .wrongSize)
        #expect(plan(206, nil, 60, from: 40) == .startOver)
        #expect(plan(206, "bytes 0-99/100", 100, from: 0) == .startOver)
        // Too large to be a number is not the same as unknown.
        #expect(plan(206, "bytes 40-99/99999999999999999999", 60, from: 40) == .startOver)
        #expect(plan(416, "bytes */100", 0, from: 40) == .startOver)
        #expect(plan(404, nil, 0, from: 0) == .serverError(404))
    }
}
