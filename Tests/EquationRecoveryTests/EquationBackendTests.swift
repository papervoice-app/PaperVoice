import Foundation
import PaperModel
import Testing
@testable import EquationRecovery

private actor Sink {
    var equations: [Equation] = []
    func add(_ e: Equation?) { if let e { equations.append(e) } }
}

@Suite struct EquationBackendTests {
    // MARK: Selection

    @Test func defaultsToOnDeviceWhenTheModelIsInstalled() {
        #expect(EquationBackend.resolve(preference: nil, onDeviceModelInstalled: true, geminiKeyStored: false) == .onDevice)
        #expect(EquationBackend.resolve(preference: nil, onDeviceModelInstalled: true, geminiKeyStored: true) == .onDevice)
    }

    @Test func defaultsToGeminiWhenOnlyAKeyExists() {
        #expect(EquationBackend.resolve(preference: nil, onDeviceModelInstalled: false, geminiKeyStored: true) == .gemini)
    }

    @Test func nothingRunsWithoutModelOrKey() {
        #expect(EquationBackend.resolve(preference: nil, onDeviceModelInstalled: false, geminiKeyStored: false) == nil)
    }

    @Test func anExplicitChoiceNeedsItsOwnBackend() {
        #expect(EquationBackend.resolve(preference: .gemini, onDeviceModelInstalled: true, geminiKeyStored: true) == .gemini)
        #expect(EquationBackend.resolve(preference: .gemini, onDeviceModelInstalled: true, geminiKeyStored: false) == nil)
        #expect(EquationBackend.resolve(preference: .onDevice, onDeviceModelInstalled: false, geminiKeyStored: true) == nil)
        #expect(EquationBackend.resolve(preference: .onDevice, onDeviceModelInstalled: true, geminiKeyStored: false) == .onDevice)
    }

    @Test func settingShowsTheDefaultWhenNothingWasChosen() {
        #expect(EquationBackend.effective(preference: nil, onDeviceModelInstalled: false, geminiKeyStored: true) == .gemini)
        #expect(EquationBackend.effective(preference: nil, onDeviceModelInstalled: false, geminiKeyStored: false) == .onDevice)
        #expect(EquationBackend.effective(preference: .gemini, onDeviceModelInstalled: true, geminiKeyStored: true) == .gemini)
    }

    @Test func recognizerIDsAreStable() {
        #expect(EquationBackend.onDevice.recognizerID == "mineru")
        #expect(EquationBackend.gemini.recognizerID == "gemini")
    }

    // MARK: Retry by the other backend

    private func block(_ n: Int, attempts: [String]?, latex: String? = nil) -> Block {
        Block(id: "b\(n)", kind: .equation(Equation(latex: latex, imagePath: "img/eq\(n).png", latexAttempts: attempts)))
    }

    @Test func aRejectionByOneBackendIsRetriedOnceByTheOther() async {
        let blocks = [block(1, attempts: nil), block(2, attempts: ["gemini"]), block(3, attempts: ["mineru"]),
                      block(4, attempts: ["gemini", "mineru"]), block(5, attempts: ["gemini"], latex: "a=b")]
        #expect(EquationRecoveryPipeline.candidates(in: blocks, recognizerID: "mineru").map(\.blockID) == ["b1", "b2"])
        #expect(EquationRecoveryPipeline.candidates(in: blocks, recognizerID: "gemini").map(\.blockID) == ["b1", "b3"])

        // Run the on-device backend over what Gemini rejected: LaTeX is recorded as from mineru, both attempts are kept.
        let recognizer = FakeRecognizer(id: "mineru") { _ in "a = b" }
        let pipeline = EquationRecoveryPipeline(recognizer: recognizer, concurrency: 1, canRender: { _ in true })
        let candidates = EquationRecoveryPipeline.candidates(in: [blocks[1]], recognizerID: "mineru")
        let sink = Sink()
        guard case .equation(let rejected) = blocks[1].kind else { return }
        await pipeline.run(candidates, loadImage: { _ in Data([1]) }, onResult: { _, outcome in
            await sink.add(rejected.applying(outcome, recognizerID: "mineru"))
        })
        let applied = await sink.equations
        #expect(applied.count == 1)
        #expect(applied.first?.latex == "a = b")
        #expect(applied.first?.latexSource == "mineru")
        #expect(applied.first?.latexAttempts == ["gemini", "mineru"])

        // Once recovered, the other backend has nothing left to do.
        let after = Block(id: "b2", kind: .equation(applied[0]))
        #expect(EquationRecoveryPipeline.candidates(in: [after], recognizerID: "gemini").isEmpty)
    }

    @Test func aSecondRejectionByTheOtherBackendEndsTheRetries() async {
        let recognizer = FakeRecognizer(id: "mineru") { _ in nil }
        let pipeline = EquationRecoveryPipeline(recognizer: recognizer, concurrency: 1, canRender: { _ in true })
        let start = block(1, attempts: ["gemini"])
        guard case .equation(let eq) = start.kind else { return }
        let sink = Sink()
        await pipeline.run(EquationRecoveryPipeline.candidates(in: [start], recognizerID: "mineru"),
                           loadImage: { _ in Data([1]) }, onResult: { _, outcome in
            await sink.add(eq.applying(outcome, recognizerID: "mineru"))
        })
        let result = await sink.equations.first
        #expect(result?.latex == nil)
        #expect(result?.latexAttempts == ["gemini", "mineru"])
        let done = Block(id: "b1", kind: .equation(result!))
        #expect(EquationRecoveryPipeline.candidates(in: [done], recognizerID: "mineru").isEmpty)
        #expect(EquationRecoveryPipeline.candidates(in: [done], recognizerID: "gemini").isEmpty)
    }

    // MARK: Model folder

    @Test func modelFolderNeedsConfigTokenizerAndWeights() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("mineru-layout-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        #expect(!MinerUModelLayout.isValid(dir))
        try Data("{}".utf8).write(to: dir.appendingPathComponent("config.json"))
        try Data("{}".utf8).write(to: dir.appendingPathComponent("tokenizer.json"))
        #expect(!MinerUModelLayout.isValid(dir))
        try Data([0]).write(to: dir.appendingPathComponent("model.safetensors"))
        #expect(MinerUModelLayout.isValid(dir))
        #expect(!MinerUModelLayout.isValid(dir.appendingPathComponent("missing")))
    }

    // MARK: Multi-model on-device detection

    @Test func detectsSupportedModelsFromConfigModelType() throws {
        let fm = FileManager.default
        let cases: [(modelType: String, expected: OnDeviceEquationModel)] = [
            ("glm_ocr", .glmOCR),
            ("qwen3_5", .uzhiLuma),
            ("qwen2_vl", .mineru),
        ]
        for (modelType, expected) in cases {
            let dir = fm.temporaryDirectory.appendingPathComponent("eq-model-\(modelType)-\(UUID().uuidString)")
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: dir) }
            try Data(#"{"model_type":"\#(modelType)"}"#.utf8).write(to: dir.appendingPathComponent("config.json"))
            #expect(OnDeviceEquationModel.detect(in: dir) == expected)
            #expect(!OnDeviceEquationModel.isValidModelDirectory(dir))
            try Data("{}".utf8).write(to: dir.appendingPathComponent("tokenizer.json"))
            try Data([0]).write(to: dir.appendingPathComponent("model.safetensors"))
            #expect(OnDeviceEquationModel.isValidModelDirectory(dir))
        }

        let unknown = fm.temporaryDirectory.appendingPathComponent("eq-model-unknown-\(UUID().uuidString)")
        try fm.createDirectory(at: unknown, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: unknown) }
        try Data(#"{"model_type":"unsupported_arch"}"#.utf8).write(to: unknown.appendingPathComponent("config.json"))
        try Data("{}".utf8).write(to: unknown.appendingPathComponent("tokenizer.json"))
        try Data([0]).write(to: unknown.appendingPathComponent("model.safetensors"))
        #expect(OnDeviceEquationModel.detect(in: unknown) == nil)
        #expect(!OnDeviceEquationModel.isValidModelDirectory(unknown))
    }

    @Test func modelPromptsAndUpgradedRecognizerIDsMatchSpecs() {
        #expect(OnDeviceEquationModel.glmOCR.recognizerID == "glm-ocr")
        #expect(OnDeviceEquationModel.glmOCR.formulaPrompt == "Formula Recognition:")
        #expect(OnDeviceEquationModel.glmOCR.systemPrompt == nil)

        #expect(OnDeviceEquationModel.uzhiLuma.recognizerID == "uzhi-luma-3.1")
        #expect(OnDeviceEquationModel.uzhiLuma.formulaPrompt.contains("Recognize and transcribe every mathematical expression"))
        #expect(OnDeviceEquationModel.uzhiLuma.systemPrompt == nil)
        #expect(!OnDeviceEquationModel.glmOCR.downloadFiles.isEmpty)
        #expect(!OnDeviceEquationModel.uzhiLuma.downloadFiles.isEmpty)
        #expect(OnDeviceEquationModel.mineru.downloadFiles.isEmpty)

        #expect(OnDeviceEquationModel.mineru.recognizerID == "mineru")
        #expect(OnDeviceEquationModel.mineru.formulaPrompt == "\nFormula Recognition:")
        #expect(OnDeviceEquationModel.mineru.systemPrompt == "You are a helpful assistant.")

        // Equations that MinerU previously failed on are retried when upgrading to GLM-OCR or Uzhi-OCR Luma 3.1.
        let blocks = [block(1, attempts: ["mineru"]), block(2, attempts: ["glm-ocr"]), block(3, attempts: ["mineru"], latex: "x=1")]
        #expect(EquationRecoveryPipeline.candidates(in: blocks, recognizerID: OnDeviceEquationModel.glmOCR.recognizerID).map(\.blockID) == ["b1"])
        #expect(EquationRecoveryPipeline.candidates(in: blocks, recognizerID: OnDeviceEquationModel.uzhiLuma.recognizerID).map(\.blockID) == ["b1", "b2"])
    }
}
