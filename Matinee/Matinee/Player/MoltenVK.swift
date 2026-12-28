import Foundation

/// Points the Vulkan loader at the bundled MoltenVK before mpv creates its Vulkan instance.
enum MoltenVK {
    /// The loader reads this manifest again for every video, and finds the library by its path relative to it
    /// (Scripts/build_mpv.sh). It stays in the signed bundle, where another copy of the app can't change it.
    /// False when it's missing: then mpv would find no Vulkan driver, and the caller uses OpenGL.
    static func configure() -> Bool {
        if ProcessInfo.processInfo.environment["VK_DRIVER_FILES"] != nil { return true }   // set by hand, for debugging
        guard let mpv = Bundle.main.url(forResource: "Mpv", withExtension: "bundle") else { return false }
        let manifest = mpv.appending(path: "vulkan/MoltenVK_icd.json").path
        guard FileManager.default.fileExists(atPath: manifest) else {
            NSLog("MoltenVK: no manifest at %@", manifest)
            return false
        }
        setenv("VK_DRIVER_FILES", manifest, 1)
        return true
    }
}
