// sources: Version.swift Releases.swift
import Foundation

@main struct ReleasesCheck {
    static func main() async {
        let slug = "krosta-codes/test-app_1"
        for value in ["other/project", "krosta-codes/..", "krosta-codes/fake.git",
                      "krosta-codes/foo/bar", "krosta-codes/abc?x", "krosta-codes/x\n",
                      "https://github.com/krosta-codes/project", "krosta-codes/%2f", ""] {
            precondition(Releases.repository(value) == nil)
        }
        precondition(Releases.request(source: nil, installed: "1.0") == nil)
        precondition(Releases.request(source: slug, installed: "1\nAuthorization: bad") == nil)
        let request = Releases.request(source: slug, installed: "1.9.3")!
        precondition(request.url?.absoluteString == "https://api.github.com/repos/\(slug)/releases/latest")
        precondition(request.timeoutInterval == 10 && request.httpMethod == "GET")
        precondition(request.value(forHTTPHeaderField: "User-Agent") == "FolderAtlas/1.9.3")
        precondition(request.value(forHTTPHeaderField: "Accept") == "application/vnd.github+json")
        precondition(request.value(forHTTPHeaderField: "Authorization") == nil)
        for version in ["v1.10.0", "1.10.0"] {
            precondition(Releases.page(version: version, source: slug)?.absoluteString ==
                         "https://github.com/\(slug)/releases/tag/v1.10.0")
        }
        precondition(Releases.page(version: "1/../bad", source: slug) == nil)
        func compare(_ tag: String, draft: Bool = false, beta: Bool = false) -> UpdateResult {
            let json = #"{"tag_name":"\#(tag)","draft":\#(draft),"prerelease":\#(beta)}"#
            return Releases.compare(Data(json.utf8), installed: "1.9")
        }
        precondition(compare("v1.10.0") == .newer("1.10.0"))
        precondition(compare("v1.9.0") == .current)
        precondition(compare("v1.8.9") == .ahead)
        precondition(compare("v2.0", draft: true) == .unavailable)
        precondition(compare("v2.0", beta: true) == .unavailable)
        precondition(compare("v2.0-rc") == .unavailable && compare("2.0") == .unavailable)
        precondition(Releases.compare(Data(), installed: "1.9") == .unavailable)
        precondition(!Releases.configured)
        let absent = await Releases.check(installed: "1.9")
        precondition(absent == .unavailable)
        print("PASS release configuration, endpoint, numeric stable tags, safe links and unconfigured build")
    }
}
