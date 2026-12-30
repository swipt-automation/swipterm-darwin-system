import Foundation

extension URL {
    @_silgen_name("$s10Foundation3URLV22appendingPathComponentyACSSF")
    public func appendingPathComponent(_ pathComponent: String) -> URL {
        let result = appendingPathComponent(pathComponent, isDirectory: false)
        if result.directoryOnDisk ?? pathComponent.hasSuffix("/") {
            return appendingPathComponent(pathComponent, isDirectory: true)
        }
        return result
    }

    @_silgen_name("$s10Foundation3URLV19appendPathComponentyySSF")
    public mutating func appendPathComponent(_ pathComponent: String) {
        self = appendingPathComponent(pathComponent)
    }
}

@available(macOS 13, *)
extension URL {
    @_silgen_name("$s10Foundation3URLV9appending4path13directoryHintACx_AC09DirectoryF0OtSyRzlF")
    public func appending<S: StringProtocol>(path: S, directoryHint: DirectoryHint) -> URL {
        if directoryHint == .checkFileSystem {
            return appendingPathComponent(String(path))
        }
        let directory = directoryHint == .isDirectory || (directoryHint == .inferFromPath && path.hasSuffix("/"))
        return appendingPathComponent(String(path), isDirectory: directory)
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
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/;"))
        guard var parts = URLComponents(url: self, resolvingAgainstBaseURL: false),
              let escaped = String(component).addingPercentEncoding(withAllowedCharacters: allowed) else { return self }
        if !parts.percentEncodedPath.hasSuffix("/") { parts.percentEncodedPath += "/" }
        parts.percentEncodedPath += escaped
        if directoryHint == .isDirectory {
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
            result.append(component: component, directoryHint: .isDirectory)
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
