import Foundation

@main struct ApplicationsCheck {
    static func main() throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
        let app = root.appendingPathComponent("Fixture.app")
        let mac = app.appendingPathComponent("Contents/MacOS")
        try fm.createDirectory(at: mac, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let exe = mac.appendingPathComponent("fixture")
        try Data([1]).write(to: exe)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: exe.path)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: app.path)
        let plist = app.appendingPathComponent("Contents/Info.plist")
        func write(_ key: String) throws {
            let dict = ["CFBundleIdentifier": key, "CFBundlePackageType": "APPL", "CFBundleExecutable": "fixture",
                        "CFBundleShortVersionString": "1.2"]
            try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0).write(to: plist, options: .atomic)
        }
        try write("com.example.Test")
        let item = AtlasApplication.info(app)!
        precondition(item.revalidated(roots: [root], ownBundle: nil, running: []))
        precondition(!item.revalidated(roots: [root], ownBundle: nil, running: [item.bundle]))
        precondition(!item.revalidated(roots: [root], ownBundle: item.bundle, running: []))
        precondition(!item.revalidated(roots: [mac], ownBundle: nil, running: []))
        let alias = root.appendingPathComponent("Alias.app")
        try fm.createSymbolicLink(at: alias, withDestinationURL: app)
        precondition(AtlasApplication.info(alias) == nil)
        try write(item.bundle)
        precondition(!item.revalidated(roots: [root], ownBundle: nil, running: []))
        try write("com.apple.Test")
        precondition(!AtlasApplication.info(app)!.eligible(roots: [root], ownBundle: nil, running: []))
        for key in ["com.example.Test", "org.fixture.Gone", "com.apple.System"] {
            try fm.createDirectory(at: root.appendingPathComponent(key), withIntermediateDirectories: false)
        }
        precondition(AtlasApplication.residues([root], installed: [item.bundle]).map(\.lastPathComponent) == ["org.fixture.Gone"])
        let xml = """
        <rss xmlns:sparkle="https://sparkle-project.org/xml-namespaces/sparkle"><channel>
        <item><sparkle:shortVersionString>1.10</sparkle:shortVersionString></item>
        <item><sparkle:channel>beta</sparkle:channel><enclosure sparkle:shortVersionString="4.0"/></item>
        <item><enclosure sparkle:shortVersionString="1.5"/></item></channel></rss>
        """
        precondition(AtlasAppcast.latest(Data(xml.utf8), current: "1.9") == "1.10")
        precondition(AtlasAppcast.latest(Data(xml.utf8), current: "1.10.0") == nil)
        precondition(AtlasApplication.trustedFeed("https://iterm2.com.example.org/appcasts/final_new.xml", bundle: "com.googlecode.iterm2") == nil)
        print("PASS app metadata, ownership scope, symlink, running, self, Apple, stale identity, residues and offline appcast parsing")
    }
}
