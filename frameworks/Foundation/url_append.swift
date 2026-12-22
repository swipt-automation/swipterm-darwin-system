import Foundation

// Append through NSURL so the guest mount is selected before the result
// is handed to Foundation for I/O.
extension URL {
    @_silgen_name("$s10Foundation3URLV22appendingPathComponentyACSSF")
    public func appendingPathComponent(_ pathComponent: String) -> URL {
        (self as NSURL).appendingPathComponent(pathComponent) ?? self
    }

    @_silgen_name("$s10Foundation3URLV22appendingPathComponent_11isDirectoryACSS_SbtF")
    public func appendingPathComponent(_ pathComponent: String, isDirectory: Bool) -> URL {
        (self as NSURL).appendingPathComponent(pathComponent, isDirectory: isDirectory) ?? self
    }

    @_silgen_name("$s10Foundation3URLV19appendPathComponentyySSF")
    public mutating func appendPathComponent(_ pathComponent: String) {
        self = appendingPathComponent(pathComponent)
    }

    @_silgen_name("$s10Foundation3URLV19appendPathComponent_11isDirectoryySS_SbtF")
    public mutating func appendPathComponent(_ pathComponent: String, isDirectory: Bool) {
        self = appendingPathComponent(pathComponent, isDirectory: isDirectory)
    }
}

@available(macOS 13, *)
extension URL {
    private func isDirectory<S: StringProtocol>(_ path: S, _ hint: DirectoryHint) -> Bool {
        hint == .isDirectory || (hint != .notDirectory && path.hasSuffix("/"))
    }

    @_silgen_name("$s10Foundation3URLV9appending4path13directoryHintACx_AC09DirectoryF0OtSyRzlF")
    public func appending<S: StringProtocol>(path: S, directoryHint: DirectoryHint) -> URL {
        if directoryHint == .checkFileSystem && isFileURL {
            return appendingPathComponent(String(path))
        }
        return appendingPathComponent(String(path), isDirectory: isDirectory(path, directoryHint))
    }

    @_silgen_name("$s10Foundation3URLV6append4path13directoryHintyx_AC09DirectoryF0OtSyRzlF")
    public mutating func append<S: StringProtocol>(path: S, directoryHint: DirectoryHint) {
        self = appending(path: path, directoryHint: directoryHint)
    }

    @_silgen_name("$s10Foundation3URLV9appending9component13directoryHintACx_AC09DirectoryF0OtSyRzlF")
    public func appending<S: StringProtocol>(component: S, directoryHint: DirectoryHint) -> URL {
        if isFileURL || !component.contains("/") {
            return appending(path: component, directoryHint: directoryHint)
        }
        // A slash inside a single non-file component is data.
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/;"))
        guard var parts = URLComponents(url: self, resolvingAgainstBaseURL: false),
              let escaped = String(component).addingPercentEncoding(withAllowedCharacters: allowed) else { return self }
        if !parts.percentEncodedPath.hasSuffix("/") { parts.percentEncodedPath += "/" }
        parts.percentEncodedPath += escaped
        if isDirectory(component, directoryHint) {
            parts.percentEncodedPath += "/"
        }
        return parts.url(relativeTo: baseURL) ?? self
    }

    @_silgen_name("$s10Foundation3URLV6append9component13directoryHintyx_AC09DirectoryF0OtSyRzlF")
    public mutating func append<S: StringProtocol>(component: S, directoryHint: DirectoryHint) {
        self = appending(component: component, directoryHint: directoryHint)
    }

    private func appending<S: StringProtocol>(_ components: [S], _ hint: DirectoryHint) -> URL {
        guard let last = components.last else { return self }
        var result = self
        for component in components.dropLast() {
            let directory = isFileURL || component.isEmpty
            result.append(component: component, directoryHint: directory ? .isDirectory : .notDirectory)
        }
        return result.appending(component: last, directoryHint: hint)
    }

    @_silgen_name("$s10Foundation3URLV9appending10components13directoryHintACxd_AC09DirectoryF0OtSyRzlF")
    public func appending<S: StringProtocol>(components: S..., directoryHint: DirectoryHint) -> URL {
        appending(components, directoryHint)
    }

    @_silgen_name("$s10Foundation3URLV6append10components13directoryHintyxd_AC09DirectoryF0OtSyRzlF")
    public mutating func append<S: StringProtocol>(components: S..., directoryHint: DirectoryHint) {
        self = appending(components, directoryHint)
    }
}
