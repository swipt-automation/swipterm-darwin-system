import Foundation
import LibSwiptermDarwinSystem

public enum DarwinSystem {
    public static let digest = String(cString: swipterm_darwin_system_digest())

    public static var imageURL: URL? {
        let name = "LibSwiptermDarwinSystem.framework"
        for directory in [Bundle.main.privateFrameworksURL, Bundle.main.sharedFrameworksURL, Bundle.main.bundleURL] {
            if let url = directory.flatMap({ Bundle(url: $0.appendingPathComponent(name)) })?
                .url(forResource: "darwin-system", withExtension: "apfs")
            {
                return url
            }
        }
        return nil
    }
}
