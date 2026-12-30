import Foundation

// Send path arguments through the same guest Objective-C methods as native
// callers. Host Swift overlays can perform I/O without crossing those methods.
extension StringProtocol {
    public func write<T: StringProtocol>(
        toFile path: T, atomically useAuxiliaryFile: Bool, encoding enc: String.Encoding
    ) throws {
        do {
            try (String(self) as NSString).write(
                toFile: String(path), atomically: useAuxiliaryFile, encoding: enc.rawValue
            )
        } catch CocoaError.fileWriteInapplicableStringEncoding {
            throw CocoaError(.fileWriteInapplicableStringEncoding)
        }
    }

    public func write(to url: URL, atomically useAuxiliaryFile: Bool, encoding enc: String.Encoding) throws {
        try (String(self) as NSString).write(to: url, atomically: useAuxiliaryFile, encoding: enc.rawValue)
    }
}

extension String {
    fileprivate init(contents: Data, encoding enc: String.Encoding) throws {
        var bytes = contents
        // The macOS Swift overlay rejects non-ASCII bytes, skips the UTF-8
        // signature and decodes only complete UTF-16/32 code units.
        switch enc {
        case .ascii where bytes.contains(where: { $0 > 127 }):
            throw CocoaError(.fileReadCorruptFile)
        case .utf8 where bytes.starts(with: [0xef, 0xbb, 0xbf]):
            bytes.removeFirst(3)
        case .utf16, .utf16BigEndian, .utf16LittleEndian:
            bytes.removeLast(bytes.count % 2)
        case .utf32, .utf32BigEndian, .utf32LittleEndian:
            bytes.removeLast(bytes.count % 4)
        default:
            break
        }
        guard let string = String(data: bytes, encoding: enc) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self = string
    }

    fileprivate init(
        detecting enc: inout String.Encoding, _ read: (UnsafeMutablePointer<UInt>) throws -> NSString
    ) throws {
        var value: UInt = 0
        do {
            self = try read(&value) as String
        } catch CocoaError.fileReadUnknownStringEncoding {
            throw CocoaError(.fileReadCorruptFile)
        }
        enc = String.Encoding(rawValue: value)
    }

    public init(contentsOfFile path: __shared String, encoding enc: String.Encoding) throws {
        try self.init(contents: NSData(contentsOfFile: path, options: []) as Data, encoding: enc)
    }

    public init(contentsOf url: __shared URL, encoding enc: String.Encoding) throws {
        try self.init(contents: Data(contentsOf: url, options: []), encoding: enc)
    }

    public init(contentsOfFile path: __shared String, usedEncoding enc: inout String.Encoding) throws {
        let path = path
        try self.init(detecting: &enc) { try NSString(contentsOfFile: path, usedEncoding: $0) }
    }

    public init(contentsOf url: __shared URL, usedEncoding enc: inout String.Encoding) throws {
        let url = url
        try self.init(detecting: &enc) { try NSString(contentsOf: url, usedEncoding: $0) }
    }

    public init(contentsOfFile path: __shared String) throws {
        self = try NSString(contentsOfFile: path, usedEncoding: nil) as String
    }

    public init(contentsOf url: __shared URL) throws {
        self = try NSString(contentsOf: url, usedEncoding: nil) as String
    }
}

extension Data {
    @_silgen_name("$s10Foundation4DataV10contentsOf7optionsAcA3URLVh_So20NSDataReadingOptionsVtKcfC")
    public init(contentsOf url: __shared URL, options: Data.ReadingOptions) throws {
        self = try NSData(contentsOf: url, options: options) as Data
    }

    @_silgen_name("$s10Foundation4DataV5write2to7optionsyAA3URLV_So20NSDataWritingOptionsVtKF")
    public func write(to url: URL, options: Data.WritingOptions) throws {
        try (self as NSData).write(to: url, options: options)
    }
}

extension String {
    public func data(using encoding: String.Encoding, allowLossyConversion: Bool = false) -> Data? {
        if encoding == .utf8 { return Data(utf8) }
        return (self as NSString).data(using: encoding.rawValue, allowLossyConversion: allowLossyConversion)
    }
}

extension CharacterSet {
    // CharacterSet belongs to Foundation itself. Its initializer has no
    // extension context in the exported name, unlike the stdlib extensions.
    @_silgen_name("$s10Foundation12CharacterSetV14contentsOfFileACSgSSh_tcfC")
    public init?(contentsOfFile path: __shared String) {
        guard let contents = NSCharacterSet(contentsOfFile: path) else { return nil }
        self = contents as CharacterSet
    }
}

extension URL {
    public var standardizedFileURL: URL {
        @_silgen_name("$s10Foundation3URLV016standardizedFileB0ACvg")
        get {
            guard isFileURL else { return self }
            let path = self.path as NSString
            guard path.length != 0 else { return self }
            let parts = path.pathComponents
            let normalized = parts.contains("..")
                ? path.standardizingPath
                : NSString.path(withComponents: parts.filter { $0 != "." })
            let last = (relativePath as NSString).lastPathComponent
            return URL(fileURLWithPath: normalized, isDirectory: hasDirectoryPath || last == "." || last == "..")
        }
    }

    @_silgen_name("$s10Foundation3URLV23resolvingSymlinksInPathACyF")
    public func resolvingSymlinksInPath() -> URL {
        guard isFileURL, let resolved = (self as NSURL).resolvingSymlinksInPath else { return self }
        return URL(fileURLWithPath: resolved.path)
    }

    @_silgen_name("$s10Foundation3URLV21resolveSymlinksInPathyyF")
    public mutating func resolveSymlinksInPath() {
        self = resolvingSymlinksInPath()
    }
}

extension AttributedString {
    @_silgen_name("$s10Foundation16AttributedStringV10contentsOf7options7baseURLAcA0H0V_AC22MarkdownParsingOptionsVAHSgtKcfC")
    public init(contentsOf url: URL, options: MarkdownParsingOptions, baseURL: URL?) throws {
        try self.init(markdown: Data(contentsOf: url, options: []), options: options, baseURL: baseURL)
    }

    @_silgen_name("$s10Foundation16AttributedStringV10contentsOf9including7options7baseURLAcA0I0V_s7KeyPathCyAA15AttributeScopesOxmGAC22MarkdownParsingOptionsVAISgtKcAA0L5ScopeRzlufC")
    public init<S: AttributeScope>(
        contentsOf url: URL, including scope: KeyPath<AttributeScopes, S.Type>,
        options: MarkdownParsingOptions, baseURL: URL?
    ) throws {
        try self.init(markdown: Data(contentsOf: url, options: []), including: scope, options: options, baseURL: baseURL)
    }

    @_silgen_name("$s10Foundation16AttributedStringV10contentsOf9including7options7baseURLAcA0I0V_xmAC22MarkdownParsingOptionsVAISgtKcAA14AttributeScopeRzlufC")
    public init<S: AttributeScope>(
        contentsOf url: URL, including scope: S.Type, options: MarkdownParsingOptions, baseURL: URL?
    ) throws {
        try self.init(markdown: Data(contentsOf: url, options: []), including: scope, options: options, baseURL: baseURL)
    }
}

extension FileManager {
    @nonobjc public func enumerator(
        at url: URL, includingPropertiesForKeys keys: [URLResourceKey]?, options mask: DirectoryEnumerationOptions,
        errorHandler handler: ((URL, Error) -> Bool)?
    ) -> DirectoryEnumerator? {
        __enumerator(at: url, includingPropertiesForKeys: keys, options: mask,
                     errorHandler: handler.map { handle in { url, error in handle(url, error) } })
    }

    public func replaceItemAt(
        _ originalItemURL: URL, withItemAt newItemURL: URL, backupItemName: String?, options: ItemReplacementOptions
    ) throws -> URL? {
        try replaceItemReturningNSURL(originalItemURL, withItemAt: newItemURL,
                                      backupItemName: backupItemName, options: options) as URL?
    }

    public func replaceItemAtURL(
        originalItemURL: NSURL, withItemAtURL newItemURL: NSURL, backupItemName: String?, options: ItemReplacementOptions
    ) throws -> NSURL? {
        try replaceItemReturningNSURL(originalItemURL as URL, withItemAt: newItemURL as URL,
                                      backupItemName: backupItemName, options: options)
    }

    // Before Swift 4 the URL overload returned NSURL?.
    @_silgen_name("$sSo13NSFileManagerC10FoundationE13replaceItemAt_04witheF006backupE4Name7optionsSo5NSURLCSgAC3URLV_ALSSSgSo0abE18ReplacementOptionsVtKF")
    public func replaceItemReturningNSURL(
        _ originalItemURL: URL, withItemAt newItemURL: URL, backupItemName: String?, options: ItemReplacementOptions
    ) throws -> NSURL? {
        var result: NSURL?
        try replaceItem(at: originalItemURL, withItemAt: newItemURL, backupItemName: backupItemName,
                        options: options, resultingItemURL: &result)
        return result
    }
}
