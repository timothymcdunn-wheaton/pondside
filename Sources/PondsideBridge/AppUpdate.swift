import Foundation

/// Pondside's own updates: the latest GitHub release, whether it is newer
/// than the running app, which installer package fits this Mac, and the
/// script that installs it. Networking and the UI live in `PondsideUI`
/// (`Updater`); everything here is plain data so it can be tested anywhere.
public enum AppUpdate {
    /// The repository whose releases carry `Pondside-<version>-<arch>.pkg`.
    public static let repository = "twmcdunn/pondside"
    public static var latestReleaseURL: URL {
        URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!
    }

    /// A release with a package for this Mac.
    public struct Release: Sendable, Equatable {
        public var version: String
        public var title: String
        public var notes: String
        public var packageName: String
        public var packageURL: URL
        public var packageSize: Int
        /// The package's SHA-256 (lowercase hex), from GitHub's asset digest.
        public var sha256: String?
        public var pageURL: URL?
    }

    /// The newer release for `arch` ("arm64" or "x86_64") in GitHub's
    /// `releases/latest` JSON, or nil when it is not newer than `current`,
    /// is a draft or prerelease, or carries no package for `arch`.
    public static func newerRelease(in json: Data, than current: String, arch: String) -> Release? {
        guard let release = try? JSONDecoder().decode(GitHubRelease.self, from: json),
              release.draft != true, release.prerelease != true else { return nil }
        let version = release.tag_name.hasPrefix("v") ? String(release.tag_name.dropFirst()) : release.tag_name
        guard isVersion(version, newerThan: current) else { return nil }
        let wanted = "Pondside-\(version)-\(arch).pkg"
        guard let asset = release.assets.first(where: { $0.name == wanted })
                ?? release.assets.first(where: { $0.name.hasPrefix("Pondside-") && $0.name.hasSuffix("-\(arch).pkg") }),
              let url = URL(string: asset.browser_download_url) else { return nil }
        var sha: String?
        if let digest = asset.digest, digest.hasPrefix("sha256:") {
            let hex = digest.dropFirst("sha256:".count).lowercased()
            if hex.count == 64, hex.allSatisfy(\.isHexDigit) { sha = hex }
        }
        return Release(version: version, title: release.name ?? "Pondside \(version)", notes: release.body ?? "",
                       packageName: asset.name, packageURL: url, packageSize: asset.size ?? 0,
                       sha256: sha, pageURL: release.html_url.flatMap(URL.init(string:)))
    }

    /// Dotted numeric comparison: "0.10" > "0.9", "1.0" == "1", and any
    /// suffix after the numbers ("1.2-beta") is ignored.
    public static func isVersion(_ a: String, newerThan b: String) -> Bool {
        let x = components(a), y = components(b)
        guard !x.isEmpty else { return false }
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }

    private static func components(_ v: String) -> [Int] {
        var out: [Int] = []
        for part in v.split(separator: ".", omittingEmptySubsequences: false) {
            let digits = part.prefix(while: \.isNumber)
            guard let n = Int(digits) else { break }
            out.append(n)
            if digits.count != part.count { break }
        }
        return out
    }

    /// The installer's choices an update must not re-run: the components it
    /// downloads at install time (the person already chose them once, and
    /// the update is about Pondside). The app, LilyPond and the headless
    /// SuperCollider are always installed; the CLI link and FluidSynth only
    /// when they are already there (`install.sh` decides).
    public static let skippedChoices = ["supercollider", "musescore", "claude", "opencode"]

    /// Runs as root (`do shell script … with administrator privileges`):
    ///   sh -c SCRIPT pondside-update PKG SHA256
    /// The package is copied somewhere only root can write before it is
    /// checked, so nothing can swap it between the check and the install.
    /// Optional components keep the choice made at the first install.
    public static let installScript: String = {
        let skipped = skippedChoices.map { "choice \($0) 0" }.joined(separator: "\n")
        return #"""
        set -eu
        pkg="$1"; sha="$2"
        tmp="$(mktemp -d /tmp/pondside-update.XXXXXX)"
        trap 'rm -rf "$tmp"' EXIT
        cp "$pkg" "$tmp/update.pkg"
        if [ -n "$sha" ]; then
          echo "$sha  $tmp/update.pkg" | /usr/bin/shasum -a 256 -c - >/dev/null \
            || { echo "the downloaded package does not match its release checksum" >&2; exit 3; }
        fi
        choices="$tmp/choices.plist"
        choice() { printf '<dict><key>choiceIdentifier</key><string>%s</string><key>choiceAttribute</key><string>selected</string><key>attributeSetting</key><integer>%s</integer></dict>\n' "$1" "$2"; }
        has() { [ -e "$1" ] && echo 1 || echo 0; }
        {
          echo '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><array>'
        """# + "\n" + skipped + "\n" + #"""
          choice cli "$(has /usr/local/bin/pondside)"
          choice fluidsynth "$(has '/Library/Application Support/Pondside/Toolchain/fluidsynth')"
          echo '</array></plist>'
        } > "$choices"
        /usr/sbin/installer -pkg "$tmp/update.pkg" -target / -applyChoiceChangesXML "$choices"
        """#
    }()

    private struct GitHubRelease: Decodable {
        var tag_name: String
        var name: String?
        var body: String?
        var draft: Bool?
        var prerelease: Bool?
        var html_url: String?
        var assets: [Asset]
        struct Asset: Decodable {
            var name: String
            var browser_download_url: String
            var size: Int?
            var digest: String?
        }
    }
}
