import Foundation

extension URLResourceValues {
    // Foundation's private initializer stores the returned dictionary followed by all requested keys,
    // including the keys with no value. Both the Swift overlay and Foundation.framework use this layout.
    fileprivate init(keys: Set<URLResourceKey>, values: [URLResourceKey: Any]) {
        self = unsafeBitCast((values, keys), to: Self.self)
    }
}

extension URL {
    @_silgen_name("$s10Foundation3URLV32fileReferenceLiteralResourceNameACSS_tcfC")
    public init(fileReferenceLiteralResourceName name: String) {
        self = Bundle.main.url(forResource: name, withExtension: nil)!
    }

    @available(macOS 13, *)
    @_silgen_name("$s10Foundation3URLV8resourceACSgAA11URLResourceV_tcfC")
    public init?(resource: URLResource) {
        let name = resource.name
        let dot = name.lastIndex(of: ".")
        let stem = dot.map { String(name[..<$0]) } ?? name
        let ext = dot.map { String(name[name.index(after: $0)...]) }
        let localization = Bundle.preferredLocalizations(from: resource.bundle.localizations,
                                                          forPreferences: [resource.locale.identifier(.bcp47)]).first
        guard let url = resource.bundle.url(forResource: stem, withExtension: ext, subdirectory: resource.subdirectory,
                                            localization: localization) else { return nil }
        self = url
    }

    @_silgen_name("$s10Foundation3URLV24checkResourceIsReachableSbyKF")
    public func checkResourceIsReachable() throws -> Bool {
        var error: NSError?
        let reachable = (self as NSURL).checkResourceIsReachableAndReturnError(&error)
        if let error { throw error }
        return reachable
    }

    @_silgen_name("$s10Foundation3URLV28checkPromisedItemIsReachableSbyKF")
    public func checkPromisedItemIsReachable() throws -> Bool {
        var error: NSError?
        let reachable = (self as NSURL).checkPromisedItemIsReachableAndReturnError(&error)
        if let error { throw error }
        return reachable
    }

    @_silgen_name("$s10Foundation3URLV14resourceValues7forKeysAA011URLResourceD0VShySo16NSURLResourceKeyaG_tKF")
    public func resourceValues(forKeys keys: Set<URLResourceKey>) throws -> URLResourceValues {
        let values = try (self as NSURL).resourceValues(forKeys: Array(keys))
        return URLResourceValues(keys: keys, values: values)
    }

    @_silgen_name("$s10Foundation3URLV26promisedItemResourceValues7forKeysAA011URLResourceF0VShySo16NSURLResourceKeyaG_tKF")
    public func promisedItemResourceValues(forKeys keys: Set<URLResourceKey>) throws -> URLResourceValues {
        let values = try (self as NSURL).promisedItemResourceValues(forKeys: Array(keys))
        return URLResourceValues(keys: keys, values: values)
    }

    @_silgen_name("$s10Foundation3URLV17setResourceValuesyyAA011URLResourceE0VKF")
    public mutating func setResourceValues(_ values: URLResourceValues) throws {
        try (self as NSURL).setResourceValues(values.allValues)
    }

    @_silgen_name("$s10Foundation3URLV12bookmarkData7options30includingResourceValuesForKeys10relativeToAA0D0VSo28NSURLBookmarkCreationOptionsV_ShySo16NSURLResourceKeyaGSgACSgtKF")
    public func bookmarkData(options: BookmarkCreationOptions, includingResourceValuesForKeys keys: Set<URLResourceKey>?,
                             relativeTo url: URL?) throws -> Data {
        try (self as NSURL).bookmarkData(options: options, includingResourceValuesForKeys: keys.map(Array.init),
                                         relativeTo: url)
    }

    @_silgen_name("$s10Foundation3URLV14resourceValues7forKeys16fromBookmarkDataAA011URLResourceD0VSgShySo16NSURLResourceKeyaG_AA0I0VtFZ")
    public static func resourceValues(forKeys keys: Set<URLResourceKey>, fromBookmarkData data: Data) -> URLResourceValues? {
        NSURL.resourceValues(forKeys: Array(keys), fromBookmarkData: data).map {
            URLResourceValues(keys: keys, values: $0)
        }
    }

    @_silgen_name("$s10Foundation3URLV17writeBookmarkData_2toyAA0E0V_ACtKFZ")
    public static func writeBookmarkData(_ data: Data, to url: URL) throws {
        try NSURL.writeBookmarkData(data, to: url, options: 0)
    }

    @_silgen_name("$s10Foundation3URLV12bookmarkData14withContentsOfAA0D0VAC_tKFZ")
    public static func bookmarkData(withContentsOf url: URL) throws -> Data {
        try NSURL.bookmarkData(withContentsOf: url)
    }

    // The pre-Swift 4.2 entry point also returns an optional on success.
    @_silgen_name("$s10Foundation3URLV21resolvingBookmarkData7options10relativeTo08bookmarkE7IsStaleACSgAA0E0Vh_So30NSURLBookmarkResolutionOptionsVAHhSbztKcfC")
    public init?(legacyResolvingBookmarkData data: __shared Data, options: BookmarkResolutionOptions,
                 relativeTo url: __shared URL?, bookmarkDataIsStale: inout Bool) throws {
        try self.init(resolvingBookmarkData: data, options: options, relativeTo: url,
                      bookmarkDataIsStale: &bookmarkDataIsStale)
    }

    @_silgen_name("$s10Foundation3URLV21resolvingBookmarkData7options10relativeTo08bookmarkE7IsStaleAcA0E0Vh_So30NSURLBookmarkResolutionOptionsVACSghSbztKcfC")
    public init(resolvingBookmarkData data: __shared Data, options: BookmarkResolutionOptions,
                relativeTo url: __shared URL?, bookmarkDataIsStale: inout Bool) throws {
        var stale: ObjCBool = false
        self = try NSURL(resolvingBookmarkData: data, options: options, relativeTo: url,
                         bookmarkDataIsStale: &stale) as URL
        bookmarkDataIsStale = stale.boolValue
    }

    @_silgen_name("$s10Foundation3URLV20resolvingAliasFileAt7optionsA2Ch_So30NSURLBookmarkResolutionOptionsVtKcfC")
    public init(resolvingAliasFileAt url: __shared URL, options: BookmarkResolutionOptions) throws {
        self = try NSURL(resolvingAliasFileAt: url, options: options) as URL
    }
}

extension URL {
    @_silgen_name("$s10Foundation3URLV36startAccessingSecurityScopedResourceSbyF")
    public func startAccessingSecurityScopedResource() -> Bool {
        (self as NSURL).startAccessingSecurityScopedResource()
    }

    @_silgen_name("$s10Foundation3URLV35stopAccessingSecurityScopedResourceyyF")
    public func stopAccessingSecurityScopedResource() {
        (self as NSURL).stopAccessingSecurityScopedResource()
    }
}
