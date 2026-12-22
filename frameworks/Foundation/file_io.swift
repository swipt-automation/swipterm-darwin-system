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
    public init(contentsOfFile path: __shared String, encoding enc: String.Encoding) throws {
        var bytes = try NSData(contentsOfFile: path, options: []) as Data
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

    public init(contentsOfFile path: __shared String, usedEncoding enc: inout String.Encoding) throws {
        var value: UInt = 0
        do {
            self = try NSString(contentsOfFile: path, usedEncoding: &value) as String
        } catch CocoaError.fileReadUnknownStringEncoding {
            throw CocoaError(.fileReadCorruptFile)
        }
        enc = String.Encoding(rawValue: value)
    }

    public init(contentsOfFile path: __shared String) throws {
        self = try NSString(contentsOfFile: path, usedEncoding: nil) as String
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
    @_silgen_name("$s10Foundation3URLV23resolvingSymlinksInPathACyF")
    public func resolvingSymlinksInPath() -> URL {
        (self as NSURL).resolvingSymlinksInPath ?? self
    }

    @_silgen_name("$s10Foundation3URLV21resolveSymlinksInPathyyF")
    public mutating func resolveSymlinksInPath() {
        self = resolvingSymlinksInPath()
    }
}

extension AttributedString {
    @_silgen_name("$s10Foundation16AttributedStringV10contentsOf7options7baseURLAcA0H0V_AC22MarkdownParsingOptionsVAHSgtKcfC")
    public init(contentsOf url: URL, options: MarkdownParsingOptions, baseURL: URL?) throws {
        try self.init(markdown: Data(contentsOf: url), options: options, baseURL: baseURL)
    }

    @_silgen_name("$s10Foundation16AttributedStringV10contentsOf9including7options7baseURLAcA0I0V_s7KeyPathCyAA15AttributeScopesOxmGAC22MarkdownParsingOptionsVAISgtKcAA0L5ScopeRzlufC")
    public init<S: AttributeScope>(
        contentsOf url: URL, including scope: KeyPath<AttributeScopes, S.Type>,
        options: MarkdownParsingOptions, baseURL: URL?
    ) throws {
        try self.init(markdown: Data(contentsOf: url), including: scope, options: options, baseURL: baseURL)
    }

    @_silgen_name("$s10Foundation16AttributedStringV10contentsOf9including7options7baseURLAcA0I0V_xmAC22MarkdownParsingOptionsVAISgtKcAA14AttributeScopeRzlufC")
    public init<S: AttributeScope>(
        contentsOf url: URL, including scope: S.Type, options: MarkdownParsingOptions, baseURL: URL?
    ) throws {
        try self.init(markdown: Data(contentsOf: url), including: scope, options: options, baseURL: baseURL)
    }
}
