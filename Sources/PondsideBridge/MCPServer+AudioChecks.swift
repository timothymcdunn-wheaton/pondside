import Foundation
import PondsideCore
import PondsideEngrave
import PondsideTiming
import PondsideLexicon

// MARK: Audio checks: the earlier patch-agent workflow, kept for reverting
//
// Until 2026-11-12 the patch agent verified each edit by rendering audio:
// `patch_check` ran the whole offline mix (sclang, then scsynth) to the end
// of the cue's window and reported RMS/peak levels of the mix and of the
// electronics alone; the `mix` tool rendered the whole piece. That cost
// 45–95 s per check on a five-minute piece, and agents repeated checks to
// chase levels. `patch_check` now runs the patch's code in sclang only
// (`PatchRender.runCode`): errors, what the patch posted, and the server
// activity per SynthDef in the window. The app renders the mix itself when
// a request ends. docs/SUPERCOLLIDER.md, "How the patch agent checks its
// work", explains both.
//
// To bring the audio checks back, set PONDSIDE_AGENT_AUDIO_CHECKS=1 in the
// environment the app (or `pondside mcp`) starts with: `patch_check` then
// renders and reports levels as before, and agents see the `mix` tool
// again. The prompts and skills describe the sclang check either way; to
// restore their earlier wording too, revert the commit that added this
// file.
extension MCPServer {
    /// Whether the patch agent checks with audio renders (the earlier
    /// workflow) instead of sclang alone.
    static var audioChecks: Bool {
        ProcessInfo.processInfo.environment["PONDSIDE_AGENT_AUDIO_CHECKS"] == "1"
    }

    static let audioPatchCheckDescription = "Verify the patch: render it offline against the mockup (as the app does), report setup and cue errors, and the levels in a cue's window (the mix, and the electronics alone: mix minus mockup) before and after. Also rebuilds the patch doc and lists notes the change made stale."

    static let mixDescription = "Render the score's Pondside patch offline in mockup mode (as the app does after each engraving) into <score>.mix.wav. Returns whether it rendered, and the errors its setup or cues printed. A patch is done only when this renders cleanly."

    /// `patch_check` with audio: renders the mix (to the end of the cue's
    /// window) and reports its levels.
    func audioPatchCheck(_ args: JSONValue) async throws -> String {
        let source = try path(args)
        let patch = try patchFile(for: source)
        try PatchContract.validateProject(patch: patch)
        let config = try? ProjectConfig.find(from: source)
        let wav = HandlerSync.Layout.mockup(score: source)
        guard FileManager.default.fileExists(atPath: wav.path) else { return "No mockup yet (\(wav.lastPathComponent)): the app writes it after an engraving." }
        guard let sclang = SuperColliderToolchain.findSclang(configured: config?.sclang?.path) else { return "SuperCollider isn't installed." }
        let out = PatchRender.output(for: source)
        var window: (name: String, from: Double, to: Double)?
        if let cue = args["cue"]?.string, let sheet = await cueSheet(source) {
            guard let i = sheet.cues.firstIndex(where: { $0.name == cue || $0.id == cue }) else {
                throw ToolFailure("no cue \(cue); the score's cues: \(sheet.cues.map(\.name).joined(separator: " "))")
            }
            let end = i + 1 < sheet.cues.count ? sheet.cues[i + 1].seconds : sheet.cues[i].seconds + 30
            window = (sheet.cues[i].name, sheet.cues[i].seconds, end)
        }
        func levels() -> (mix: AudioLevels.Level, electronics: AudioLevels.Level?)? {
            guard let w = window, let mix = AudioLevels.level(out, from: w.from, to: w.to) else { return nil }
            return (mix, AudioLevels.difference(out, wav, from: w.from, to: w.to))
        }
        let before = levels()
        // A cue's check renders only to the end of its window, into a file of
        // its own: the levels need no more, and a late stop makes a long
        // piece's check minutes shorter. The app renders the whole mix
        // (score.mix.wav) when the request ends.
        let checkOut = window == nil ? out : FileManager.default.temporaryDirectory
            .appendingPathComponent("pondside-check-\(UUID().uuidString).wav")
        defer { if checkOut != out { try? FileManager.default.removeItem(at: checkOut) } }
        let problems: [String]
        do {
            problems = try await PatchRender.render(sclang: sclang, patch: patch, wav: wav, out: checkOut,
                                                    until: window.map { $0.to + 1 }, tail: window == nil ? 5 : 0.5)
        } catch {
            return "Didn't render (the last good mix is kept). \(error)"
        }
        var report = (window.map { String(format: "Rendered to the end of cue %@'s window (%.1f s).", $0.name, $0.to) } ?? "Rendered \(out.lastPathComponent).")
            + (problems.isEmpty ? " No errors." : " Errors in cues (each stopped that cue):\n" + problems.joined(separator: "\n"))
        if let w = window, let mix = AudioLevels.level(checkOut, from: w.from, to: w.to) {
            let after = (mix: mix, electronics: AudioLevels.difference(checkOut, wav, from: w.from, to: w.to))
            func line(_ l: (mix: AudioLevels.Level, electronics: AudioLevels.Level?)) -> String {
                "mix \(l.mix.description)" + (l.electronics.map { "; electronics alone \($0.description)" } ?? "")
            }
            report += String(format: "\nCue %@ window %.2f–%.2f s: ", w.name, w.from, w.to) + line(after)
            if let b = before { report += "\n  the last full mix: " + line(b) }
            if let e = after.electronics, e.rmsDB < -70 { report += "\n  The electronics are silent in this window." }
        }
        if let doc = try? PatchDoc.update(patch: patch), !doc.stale.isEmpty {
            report += "\nStale notes, rewrite them with patch_note: " + doc.stale.joined(separator: ", ")
        }
        return report
    }
}
