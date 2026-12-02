import Foundation

/// The documents a deployment publishes beside the macOS app: the
/// repository README, a guide for running the patch in a plain
/// SuperCollider installation (Windows, Linux, or macOS without the app)
/// and the launcher that guide uses. All are written from a `Guide`, kept
/// with the build, so assigning a publishing account rewrites their links
/// without rebuilding anything.
extension PerformanceDeployment {
    public struct Guide: Codable, Sendable, Equatable {
        public var title: String
        public var repository: String
        /// The macOS app's release asset (`Piece.zip`).
        public var appAsset: String
        /// The SuperCollider-only release asset (`Piece-patch.zip`); its top
        /// folder is the asset name without `.zip`.
        public var patchAsset: String
        /// The main patch and its extracted initialization block, relative
        /// to the archive's folder (`electronics/piece.scd`).
        public var patch: String
        public var initialization: String
        public var cues: [String]
        /// Extension packages the patch needs (`SC3plugins/JoshUGens`).
        public var extensions: [String]
        /// Whether resources.zip / sounds.zip hold any sound files.
        public var projectSounds: Bool
        public var sharedSounds: Bool
        public var folder: String { patchAsset.hasSuffix(".zip") ? String(patchAsset.dropLast(4)) : patchAsset }
        public var resourcesFolder: String {
            let parent = (patch as NSString).deletingLastPathComponent
            return parent.isEmpty ? "resources" : parent + "/resources"
        }
        func download(_ asset: String) -> String { "https://github.com/\(repository)/releases/latest/download/\(asset)" }
    }
    /// The guide's file in the repository; the score's second link opens it.
    public static let guideName = "SUPERCOLLIDER.md"
    public static let launcherName = "perform.scd"
    static let guideReceipt = "guide.json"
    static let supercolliderVersion = "3.14"

    public static func guideURL(repository: String) -> String { "https://github.com/\(repository)/blob/main/\(guideName)" }

    /// Write README.md and the guide into a build folder, and save what
    /// they were written from.
    static func writeDocuments(_ guide: Guide, to folder: URL) throws {
        try readme(guide).write(to: folder.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try supercolliderGuide(guide).write(to: folder.appendingPathComponent(guideName), atomically: true, encoding: .utf8)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(guide).write(to: folder.appendingPathComponent(guideReceipt), options: .atomic)
    }

    static func readme(_ g: Guide) -> String {
        let guide = "[\(guideName)](\(guideName))"
        var assets = "| Asset | Contents |\n| --- | --- |\n"
        assets += "| `\(g.appAsset)` | The macOS performance app |\n"
        assets += "| `\(g.patchAsset)` | The SuperCollider patch, cue times and launcher, for any platform |\n"
        assets += "| `resources.zip` | The patch’s own sound files\(g.projectSounds ? "" : " (none for this piece)") |\n"
        assets += "| `sounds.zip` | Shared sound files from SuperCollider’s `sounds` folder\(g.sharedSounds ? "" : " (none for this piece)") |\n"
        return """
        # \(g.title)

        Performance materials for the live electronics of *\(g.title)*: a
        SuperCollider patch that follows the score cue by cue, exported by
        Pondside.

        ## Download

        | Platform | Download | Requirements |
        | --- | --- | --- |
        | **macOS 14 or later** | [\(g.appAsset)](\(g.download(g.appAsset))) | None: SuperCollider is built in |
        | **Windows, Linux** (or macOS without the app) | [\(g.patchAsset)](\(g.download(g.patchAsset))) | SuperCollider \(supercolliderVersion) or later; see \(guide) |

        ### macOS app

        1. Download **[\(g.appAsset)](\(g.download(g.appAsset)))** and unzip it.
        2. Open the app. On first launch it downloads the sounds it needs;
           later launches work offline.
        3. If macOS refuses to open it, allow it under
           **System Settings → Privacy & Security** and open it again.

        No installer, administrator access or separate SuperCollider is needed.

        ### Windows and Linux

        Install SuperCollider, download the patch and its sounds, and open the
        launcher. Step-by-step instructions are in **\(guide)**.

        ## Performing

        | Key | Action |
        | --- | --- |
        | <kbd>Space</kbd> or <kbd>→</kbd> | Next cue (the first cue starts the piece) |
        | <kbd>←</kbd> | Previous cue |

        The patch listens to the first audio input. Connect the instrument’s
        microphone before starting.

        ## Release assets

        \(assets)
        ## Repository contents

        | Path | Contents |
        | --- | --- |
        | `PlayerResources/Project` | The patch, its dependencies and cue times |
        | `PlayerResources/systems` | The score, one PDF per system |
        | `PlayerResources/Extensions` | SuperCollider extensions bundled with the macOS app |
        | `Sources`, `build.sh` | The macOS player and its build script |

        To rebuild the macOS app, set `PONDSIDE_HEADLESS_APP` to Pondside’s
        headless `SuperCollider.app` and run `./build.sh`.

        ## Licenses

        The macOS app bundles SuperCollider, which keeps its upstream license
        notices (in `PlayerResources`). The app is ad-hoc signed; wide
        distribution may need Developer ID signing and notarization.

        """
    }

    static func supercolliderGuide(_ g: Guide) -> String {
        var step = 0
        func heading(_ text: String) -> String { step += 1; return "## \(step). \(text)" }
        var sections: [String] = []
        sections.append("""
        \(heading("Install SuperCollider"))

        Install SuperCollider \(supercolliderVersion) or later from
        **[supercollider.github.io/downloads](https://supercollider.github.io/downloads)**.

        | Platform | Install |
        | --- | --- |
        | Windows | Run the 64-bit installer, then open **SuperCollider IDE** from the Start menu. |
        | macOS | Drag `SuperCollider.app` to Applications, or `brew install --cask supercollider`. |
        | Ubuntu, Debian | `sudo apt install supercollider` |
        | Fedora | `sudo dnf install supercollider` |
        | Arch | `sudo pacman -S supercollider` |

        On Linux, SuperCollider uses JACK; on PipeWire systems install
        `pipewire-jack` and it works without further setup. If your
        distribution’s version is older than \(supercolliderVersion), build
        from source or use the Flatpak.
        """)
        if !g.extensions.isEmpty {
            let list = g.extensions.map { "- `\($0)`" }.joined(separator: "\n")
            let sc3 = g.extensions.contains { $0.hasPrefix("SC3plugins/") || $0.lowercased().contains("sc3plugins") || $0.lowercased().contains("sc3-plugins") }
            sections.append("""
            \(heading("Install the extensions"))

            The patch uses these SuperCollider extension packages:

            \(list)

            \(sc3 ? """
            Packages under `SC3plugins/` come from
            **[sc3-plugins](https://github.com/supercollider/sc3-plugins/releases)**:
            download the release for your platform, or on Linux install
            `sc3-plugins` with your package manager (`sudo apt install sc3-plugins`).
            """ + "\n\n" : "")Put each package folder in your user extensions folder. To find it,
            evaluate this line in the IDE (place the cursor on it and press
            <kbd>Ctrl</kbd>+<kbd>Enter</kbd>):

            ```supercollider
            Platform.userExtensionDir.postln;
            ```

            Then choose **Language → Recompile Class Library**
            (<kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>L</kbd>).

            > [!NOTE]
            > `PlayerResources/Extensions` in this repository holds the versions
            > bundled with the macOS app. Their class files work everywhere, but
            > their compiled plugins are for macOS only; install your platform’s
            > build.
            """)
        }
        var downloads = "| File | Extract to |\n| --- | --- |\n"
        downloads += "| [\(g.patchAsset)](\(g.download(g.patchAsset))) | Anywhere, for example your Documents folder; it creates `\(g.folder)` |\n"
        if g.projectSounds { downloads += "| [resources.zip](\(g.download("resources.zip"))) | `\(g.folder)/\(g.resourcesFolder)` |\n" }
        if g.sharedSounds { downloads += "| [sounds.zip](\(g.download("sounds.zip"))) | SuperCollider’s `sounds` folder (below) |\n" }
        var download = """
        \(heading("Download the patch\(g.projectSounds || g.sharedSounds ? " and its sounds" : "")"))

        \(downloads)
        """
        if g.projectSounds {
            download += """

            Create the `resources` folder if it does not exist, and extract the
            contents of `resources.zip` directly into it.

            """
        }
        if g.sharedSounds {
            download += """

            Shared sounds go in the `sounds` folder of SuperCollider’s
            application support directory (create it if needed):

            | Platform | Folder |
            | --- | --- |
            | Windows | `%LOCALAPPDATA%\\SuperCollider\\sounds` |
            | macOS | `~/Library/Application Support/SuperCollider/sounds` |
            | Linux | `~/.local/share/SuperCollider/sounds` |

            To confirm the location, evaluate
            `(Platform.userAppSupportDir +/+ "sounds").postln;` in the IDE.

            """
        }
        sections.append(download.trimmingCharacters(in: .newlines))
        sections.append("""
        \(heading("Perform"))

        1. Connect your audio interface and the instrument’s microphone. The
           patch listens to the first audio input.
        2. Open `\(g.folder)/\(launcherName)` in the SuperCollider IDE.
        3. Click inside the parentheses and press <kbd>Ctrl</kbd>+<kbd>Enter</kbd>
           (<kbd>Cmd</kbd>+<kbd>Enter</kbd> on macOS).
        4. A cue window opens. When it shows **Ready**, the patch is prepared.

        | Key (cue window focused) | Action |
        | --- | --- |
        | <kbd>Space</kbd> or <kbd>→</kbd> | Next cue (the first cue starts the piece) |
        | <kbd>←</kbd> | Previous cue |
        | Close the window, or <kbd>Ctrl</kbd>+<kbd>.</kbd> | Stop |

        This piece has \(g.cues.count) cue\(g.cues.count == 1 ? "" : "s").
        The cue times and the score’s systems are in `PlayerResources` in this
        repository.
        """)
        sections.append("""
        ### Without the launcher

        Open `\(g.folder)/\(g.patch)`, evaluate its main block (the
        parenthesized block after `// @pondside init v2`) once, and wait for `PONDSIDE_PREPARED` in the
        post window. Then:

        ```supercollider
        ~triggerCue.();      // next cue; the first starts the piece
        ~triggerCue.("12");  // jump to cue 12
        ~stop.();            // stop the piece
        ```
        """)
        sections.append("""
        ## Troubleshooting

        | Problem | Fix |
        | --- | --- |
        | No sound, or the wrong device | Choose the device before running, e.g. `s.options.device = "ASIO : Focusrite USB ASIO";` on Windows, then run the launcher again. `ServerOptions.devices.postln;` lists devices. |
        | `Class not defined` | An extension is missing or the class library was not recompiled; see the extensions step. |
        | `Buffer` or file-not-found warnings | A sound archive is missing or extracted to the wrong folder; compare with the download step. |
        | The window never shows **Ready** | Read the post window for the first error. On Linux, check that JACK or PipeWire is running. |
        """)
        return """
        # Running *\(g.title)* in SuperCollider

        These instructions run the performance patch in a standard
        SuperCollider installation on **Windows, Linux or macOS**, without the
        macOS app. On a Mac, the app in the [README](README.md) needs no setup.

        \(sections.joined(separator: "\n\n"))

        """
    }

    /// A Qt cue window around the patch's initialization block: the same
    /// keys as the macOS app, for any platform.
    static func launcher(_ g: Guide) -> String {
        func literal(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
        let cues = g.cues.map(literal).joined(separator: ", ")
        let title = g.title.replacingOccurrences(of: "\n", with: " ")
        return """
        // \(title): performance launcher for SuperCollider on any platform.
        // Setup (SuperCollider, extensions and sounds) is in \(guideName).
        //
        // Click inside the parentheses below and press Ctrl+Enter (Cmd+Enter on
        // macOS). When the cue window shows "Ready", Space or Right Arrow plays
        // the next cue and Left Arrow returns to the previous one. Close the
        // window or press Ctrl+. (Cmd+.) to stop.
        (
        var init = thisProcess.nowExecutingPath.dirname +/+ \(literal(g.initialization));
        var cues = [\(cues)];
        var current = -1, ready = false, window, number, status, show, trigger;
        show = { |text| { if(window.isClosed.not) { status.string = text } }.defer };
        trigger = { |previous|
        \tvar next = if(previous) { max(0, current - 1) } { current + 1 };
        \tcase
        \t{ ready.not } { show.("Preparing the patch, please wait…") }
        \t{ cues.isEmpty or: { next >= cues.size } } { show.("No cue left") }
        \t{
        \t\tif(previous) { ~triggerCue.(cues[next]) } { ~triggerCue.() };
        \t\tcurrent = next;
        \t\t{ number.string = cues[next] }.defer;
        \t\tshow.("Space / → next cue     ← previous cue");
        \t}
        };
        window = Window(\(literal(title)), Rect(100, 100, 640, 480));
        window.background = Color.black;
        number = StaticText(window, Rect(0, 40, 640, 320))
        \t.string_("–").align_(\\center).stringColor_(Color.white).font_(Font.sansSerif(180, true))
        \t.resize_(5);
        status = StaticText(window, Rect(0, 380, 640, 60))
        \t.string_("Preparing the patch…").align_(\\center).stringColor_(Color.gray(0.8)).font_(Font.sansSerif(20))
        \t.resize_(8);
        window.view.keyDownAction = { |view, char, mod, unicode, keycode, key|
        \tcase
        \t{ unicode == 32 or: { key == 16r01000014 } } { trigger.(false); true }
        \t{ key == 16r01000012 } { trigger.(true); true }
        \t{ false }
        };
        window.onClose = { ~stop.value };
        window.front;
        ~pondsideMode = \\live;
        ~pondsidePerformReady = { ready = true; show.("Ready. Space / → next cue     ← previous cue") };
        // The initialization block runs as if loaded from its own file, and
        // tells the window when preparation has finished.
        thisProcess.nowExecutingPath = init;
        File.readAllString(init)
        \t.replace("\\"PONDSIDE_PREPARED\\".postln;", "\\"PONDSIDE_PREPARED\\".postln; ~pondsidePerformReady.value;")
        \t.interpret;
        )

        """
    }
}
