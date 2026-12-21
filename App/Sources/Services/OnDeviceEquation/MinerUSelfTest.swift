#if DEBUG || MINERU_SELFTEST
import EquationRecovery
import Foundation

/// Debug-only check (Debug builds, or Release with `OTHER_SWIFT_FLAGS=-DMINERU_SELFTEST`) of the on-device equation reader on real hardware, started with launch arguments:
///
///     PaperVoice -mineruSelfTest <folder in the app's tmp dir> [-mineruSelfTestCount 3] [-mineruSelfTestDPI 200]
///
/// Reads the first N `*.png` in the folder, prints and writes each result with timing and memory to
/// `<folder>/result.txt`, then exits. If `<folder>/model.zip` and `<folder>/model.sha256` exist, it also
/// installs that archive into a scratch folder and reports time and peak memory of the unzip.
enum MinerUSelfTest {
    @MainActor
    static func runIfRequested() async {
        let defaults = UserDefaults.standard
        guard let name = defaults.string(forKey: "mineruSelfTest") else { return }
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(name, isDirectory: true)
        var lines: [String] = []
        func log(_ text: String) {
            lines.append(text)
            print("[mineru-selftest] \(text)")
        }

        let store = ModelStore.shared
        store.importFromDropFolderIfPresent()
        store.refresh()
        log("model installed: \(store.isInstalled) (\(store.installedModel?.displayName ?? "none")), \(store.installedBytes / 1_000_000) MB, error: \(store.errorMessage ?? "none")")

        if store.isInstalled {
            let count = max(1, defaults.integer(forKey: "mineruSelfTestCount") == 0 ? 3 : defaults.integer(forKey: "mineruSelfTestCount"))
            let pngs = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "png" }.sorted { $0.lastPathComponent < $1.lastPathComponent }.prefix(count)
            #if !targetEnvironment(simulator)
            if let dpi = defaults.object(forKey: "mineruSelfTestDPI") as? Double { await MinerUEquationRecognizer.shared.setSourceDPI(dpi) }
            #endif
            for png in pngs {
                guard let data = try? Data(contentsOf: png) else { continue }
                let start = Date()
                do {
                    let latex = try await MinerUEquationRecognizer.shared.latex(forEquationImage: data, pdfText: nil)
                    log("\(png.lastPathComponent) \(String(format: "%.2f", Date().timeIntervalSince(start))) s, footprint \(footprintMB()) MB\n    \(latex ?? "<nil>")")
                } catch {
                    log("\(png.lastPathComponent) failed: \(error.localizedDescription)")
                }
            }
            // A second pass shows the warm time (model loaded, kernels compiled).
            if let first = pngs.first, let data = try? Data(contentsOf: first) {
                let start = Date()
                _ = try? await MinerUEquationRecognizer.shared.latex(forEquationImage: data, pdfText: nil)
                log("warm repeat of \(first.lastPathComponent): \(String(format: "%.2f", Date().timeIntervalSince(start))) s")
            }
        }

        let zip = folder.appendingPathComponent("model.zip"), sha = folder.appendingPathComponent("model.sha256")
        if FileManager.default.fileExists(atPath: zip.path), let hash = try? String(contentsOf: sha, encoding: .utf8) {
            let scratch = folder.appendingPathComponent("zip-install", isDirectory: true)
            try? FileManager.default.removeItem(at: scratch)
            let copy = folder.appendingPathComponent("model-copy.zip")
            try? FileManager.default.removeItem(at: copy)
            try? FileManager.default.copyItem(at: zip, to: copy)
            let before = footprintMB()
            let start = Date()
            let destination = scratch.appendingPathComponent(MinerUModelLayout.folderName)
            await store.installArchive(at: copy, expectedSHA256: hash.trimmingCharacters(in: .whitespacesAndNewlines), destination: destination)
            log("zip install: \(String(format: "%.1f", Date().timeIntervalSince(start))) s, valid: \(MinerUModelLayout.isValid(destination)), footprint \(before) -> \(footprintMB()) MB, error: \(store.errorMessage ?? "none")")
            // A wrong checksum must be refused.
            try? FileManager.default.copyItem(at: zip, to: copy)
            await store.installArchive(at: copy, expectedSHA256: String(repeating: "0", count: 64), destination: scratch.appendingPathComponent("bad"))
            log("bad checksum refused: \(store.errorMessage ?? "NOT REFUSED")")
        }

        try? lines.joined(separator: "\n").write(to: folder.appendingPathComponent("result.txt"), atomically: true, encoding: .utf8)
        exit(0)
    }

    private static func footprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint / 1_000_000) : -1
    }
}
#endif
