import Common
import Foundation

let configDotfileName = ".aeroshift.toml"
let legacyAerospaceConfigDotfileName = ".aerospace.toml"

func findCustomConfigUrl() -> ConfigFile {
    let xdgConfigHome = defaultXdgConfigHome()
    let home = FileManager.default.homeDirectoryForCurrentUser
    return resolveCustomConfigUrl(
        explicitConfigLocation: serverArgs.configLocation,
        home: home,
        xdgConfigHome: xdgConfigHome,
    ) { candidate in
        FileManager.default.fileExists(atPath: candidate.path)
    }
}

func defaultXdgConfigHome() -> URL {
    ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"]?.takeIf { !$0.isEmpty }.map { URL(filePath: $0) }
        ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: ".config/")
}

func resolveCustomConfigUrl(
    explicitConfigLocation: String?,
    home: URL,
    xdgConfigHome: URL,
    fileExists: (URL) -> Bool,
) -> ConfigFile {
    if let explicitConfigLocation {
        return .file(URL(filePath: explicitConfigLocation))
    }

    let initialConfigUrl = initialAeroshiftConfigUrl(xdgConfigHome: xdgConfigHome)
    let legacyDotfileConfig = home.appending(path: ".config").appending(path: configDotfileName)
    let aeroshiftCandidates = [
        initialConfigUrl,
        legacyDotfileConfig,
        home.appending(path: configDotfileName),
    ].filter(fileExists)

    if !aeroshiftCandidates.isEmpty {
        return aeroshiftCandidates.singleOrNil().map(ConfigFile.file) ?? .ambiguousConfigError(aeroshiftCandidates)
    }

    let aerospaceCandidates = [
        home.appending(path: legacyAerospaceConfigDotfileName),
        xdgConfigHome.appending(path: "aerospace").appending(path: "aerospace.toml"),
    ].filter(fileExists)

    if !aerospaceCandidates.isEmpty {
        return aerospaceCandidates.singleOrNil().map(ConfigFile.file) ?? .ambiguousConfigError(aerospaceCandidates)
    }

    return .noCustomConfigExists(initialConfigUrl)
}

func isFirstRun() -> Bool {
    if case .noCustomConfigExists = findCustomConfigUrl() { true } else { false }
}

func initialAeroshiftConfigUrl(xdgConfigHome: URL) -> URL {
    xdgConfigHome.appending(path: "aeroshift").appending(path: "aeroshift.toml")
}

func createInitialConfigFile(at target: URL, from source: URL = defaultConfigUrl) -> Result<Void, String> {
    let fm = FileManager.default
    if fm.fileExists(atPath: target.path) {
        return .success(())
    }

    do {
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Don't use copyItem because it also copies permissions and extended attributes (e.g. com.apple.quarantine)
        try Data(contentsOf: source).write(to: target, options: .withoutOverwriting)
        return .success(())
    } catch {
        if fm.fileExists(atPath: target.path) {
            return .success(())
        }
        return .failure("Failed to create initial config at \(target.path.singleQuoted): \(error.localizedDescription)")
    }
}

enum ConfigFile {
    case file(URL), ambiguousConfigError(_ candidates: [URL]), noCustomConfigExists(_ initialConfigUrl: URL)

    var urlOrNil: URL? {
        return switch self {
            case .file(let url): url
            case .ambiguousConfigError, .noCustomConfigExists: nil
        }
    }
}
