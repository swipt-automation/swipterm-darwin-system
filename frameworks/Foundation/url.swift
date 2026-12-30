import Darwin
import Foundation
import System

@_silgen_name("swift_file_url")
private func fileURL(_ path: __shared String, isDirectory: Bool, relativeTo base: __shared URL?) -> URL

@_silgen_name("swift_file_url_from_representation")
private func fileURL(_ path: UnsafePointer<CChar>, isDirectory: Bool, relativeTo base: __shared URL?) -> URL

extension URL {
    private static var workingDirectory: URL {
        fileURL(FileManager.default.currentDirectoryPath, isDirectory: true, relativeTo: nil)
    }

    // Swift URL checks the last link itself, whereas NSURL checks its target.
    var directoryOnDisk: Bool? {
        guard isFileURL else { return nil }
        return withUnsafeFileSystemRepresentation { path in
            var info = stat()
            guard let path, lstat(path, &info) == 0 else { return nil }
            return info.st_mode & S_IFMT == S_IFDIR
        }
    }

    private init(guestPath path: String, isDirectory: Bool?, relativeTo base: URL?) {
        let path = path.hasPrefix("~/") ? (path as NSString).expandingTildeInPath : path
        let base: URL? = path.hasPrefix("/") ? nil : base ?? Self.workingDirectory
        let url = fileURL(path, isDirectory: isDirectory ?? false, relativeTo: base)
        if isDirectory == nil && (url.directoryOnDisk ?? path.hasSuffix("/")) {
            self = fileURL(path, isDirectory: true, relativeTo: base)
        } else {
            self = url
        }
    }

    @_silgen_name("$s10Foundation3URLV15fileURLWithPathACSSh_tcfC")
    public init(fileURLWithPath path: __shared String) {
        self.init(fileURLWithPath: path, relativeTo: nil)
    }

    @_silgen_name("$s10Foundation3URLV15fileURLWithPath11isDirectoryACSSh_SbtcfC")
    public init(fileURLWithPath path: __shared String, isDirectory: Bool) {
        self.init(fileURLWithPath: path, isDirectory: isDirectory, relativeTo: nil)
    }

    @_silgen_name("$s10Foundation3URLV15fileURLWithPath10relativeToACSSh_ACSghtcfC")
    public init(fileURLWithPath path: __shared String, relativeTo base: __shared URL?) {
        self.init(guestPath: path.isEmpty ? "." : path, isDirectory: path.hasSuffix("/") ? true : nil, relativeTo: base)
    }

    @_silgen_name("$s10Foundation3URLV15fileURLWithPath11isDirectory10relativeToACSSh_SbACSghtcfC")
    public init(fileURLWithPath path: __shared String, isDirectory: Bool, relativeTo base: __shared URL?) {
        self.init(guestPath: path.isEmpty ? "." : path, isDirectory: isDirectory, relativeTo: base)
    }

    @_silgen_name("$s10Foundation3URLV35fileURLWithFileSystemRepresentation11isDirectory10relativeToACSPys4Int8VG_SbACSghtcfC")
    public init(fileURLWithFileSystemRepresentation path: UnsafePointer<CChar>, isDirectory: Bool,
                relativeTo base: __shared URL?) {
        let absolute = UInt8(bitPattern: path.pointee) == UInt8(ascii: "/")
        let base: URL? = absolute ? nil : base ?? Self.workingDirectory
        self = fileURL(path, isDirectory: isDirectory, relativeTo: base)
    }

    @_silgen_name("$s10Foundation3URLV08_System_A0EyACSg0C08FilePathVcfC")
    public init?(_ path: FilePath) {
        guard let path = String(validating: path) else { return nil }
        self.init(fileURLWithPath: path)
    }

    @_silgen_name("$s10Foundation3URLV08_System_A0E_11isDirectoryACSg0C08FilePathV_SbtcfC")
    public init?(_ path: FilePath, isDirectory: Bool) {
        guard let path = String(validating: path) else { return nil }
        self.init(fileURLWithPath: path, isDirectory: isDirectory)
    }

    @available(macOS 13, *)
    @_silgen_name("$s10Foundation3URLV8filePath13directoryHint10relativeToACSS_AC09DirectoryF0OACSgtcfC")
    public init(filePath path: String, directoryHint: DirectoryHint, relativeTo base: URL?) {
        let directory: Bool?
        switch directoryHint {
        case .isDirectory: directory = true
        case .notDirectory: directory = false
        case .checkFileSystem: directory = nil
        case .inferFromPath: directory = path.hasSuffix("/")
        @unknown default: directory = path.hasSuffix("/")
        }
        self.init(guestPath: path.isEmpty ? "." : path, isDirectory: path.isEmpty ? true : directory, relativeTo: base)
    }
}

@available(macOS 13, *)
extension URL {
    @_silgen_name("$s10Foundation3URLV16currentDirectoryACyFZ")
    public static func currentDirectory() -> URL {
        workingDirectory
    }

    public static var homeDirectory: URL {
        @_silgen_name("$s10Foundation3URLV13homeDirectoryACvgZ")
        get { URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true) }
    }

    @_silgen_name("$s10Foundation3URLV13homeDirectory7forUserACSgSS_tFZ")
    public static func homeDirectory(forUser user: String) -> URL? {
        NSHomeDirectoryForUser(user).map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    public static var temporaryDirectory: URL {
        @_silgen_name("$s10Foundation3URLV18temporaryDirectoryACvgZ")
        get { FileManager.default.temporaryDirectory }
    }

    public static var cachesDirectory: URL {
        @_silgen_name("$s10Foundation3URLV15cachesDirectoryACvgZ")
        get { FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0] }
    }

    public static var applicationDirectory: URL {
        @_silgen_name("$s10Foundation3URLV20applicationDirectoryACvgZ")
        get { FileManager.default.urls(for: .applicationDirectory, in: .localDomainMask)[0] }
    }

    public static var libraryDirectory: URL {
        @_silgen_name("$s10Foundation3URLV16libraryDirectoryACvgZ")
        get { FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0] }
    }

    public static var userDirectory: URL {
        @_silgen_name("$s10Foundation3URLV13userDirectoryACvgZ")
        get { FileManager.default.urls(for: .userDirectory, in: .localDomainMask)[0] }
    }

    public static var documentsDirectory: URL {
        @_silgen_name("$s10Foundation3URLV18documentsDirectoryACvgZ")
        get { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }
    }

    public static var desktopDirectory: URL {
        @_silgen_name("$s10Foundation3URLV16desktopDirectoryACvgZ")
        get { FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0] }
    }

    public static var applicationSupportDirectory: URL {
        @_silgen_name("$s10Foundation3URLV27applicationSupportDirectoryACvgZ")
        get { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0] }
    }

    public static var downloadsDirectory: URL {
        @_silgen_name("$s10Foundation3URLV18downloadsDirectoryACvgZ")
        get { FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0] }
    }

    public static var moviesDirectory: URL {
        @_silgen_name("$s10Foundation3URLV15moviesDirectoryACvgZ")
        get { FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0] }
    }

    public static var musicDirectory: URL {
        @_silgen_name("$s10Foundation3URLV14musicDirectoryACvgZ")
        get { FileManager.default.urls(for: .musicDirectory, in: .userDomainMask)[0] }
    }

    public static var picturesDirectory: URL {
        @_silgen_name("$s10Foundation3URLV17picturesDirectoryACvgZ")
        get { FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0] }
    }

    public static var sharedPublicDirectory: URL {
        @_silgen_name("$s10Foundation3URLV21sharedPublicDirectoryACvgZ")
        get { FileManager.default.urls(for: .sharedPublicDirectory, in: .userDomainMask)[0] }
    }

    public static var trashDirectory: URL {
        @_silgen_name("$s10Foundation3URLV14trashDirectoryACvgZ")
        get { FileManager.default.urls(for: .trashDirectory, in: .userDomainMask)[0] }
    }

    @_silgen_name("$s10Foundation3URLV3for2in14appropriateFor6createACSo21NSSearchPathDirectoryV_So0hI10DomainMaskVACSgSbtKcfC")
    public init(for directory: FileManager.SearchPathDirectory, in domain: FileManager.SearchPathDomainMask,
                appropriateFor url: URL?, create shouldCreate: Bool) throws {
        self = try FileManager.default.url(for: directory, in: domain, appropriateFor: url, create: shouldCreate)
    }
}
