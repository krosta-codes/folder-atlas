// sources: BrowserData.swift
import Foundation
import SQLite3

#if !HEALTH_TEST
#error("Build with -D HEALTH_TEST, so the shared engine cannot reach a real profile")
#endif

func expect(_ condition: Bool, _ what: String, line: UInt = #line) {
    if !condition {
        print("FAIL line \(line): \(what)")
        exit(1)
    }
}

let fm = FileManager.default
let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("browser-check-\(UUID().uuidString)")

// MARK: - SQLite helpers

func open(_ url: URL) -> OpaquePointer {
    var handle: OpaquePointer?
    expect(sqlite3_open(url.path, &handle) == SQLITE_OK, "open fixture")
    return handle!
}

func run(_ db: OpaquePointer, _ sql: String) {
    expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "sql: \(String(cString: sqlite3_errmsg(db))) in \(sql.prefix(80))")
}

func make(_ url: URL, _ sql: String) {
    try! fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let db = open(url)
    run(db, sql)
    sqlite3_close(db)
}

func edit(_ url: URL, _ sql: String) { make(url, sql) }

func strings(_ db: OpaquePointer, _ sql: String) -> [String] {
    var statement: OpaquePointer?
    expect(sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, "prepare \(sql)")
    var rows: [String] = []
    while sqlite3_step(statement) == SQLITE_ROW {
        rows.append((0..<sqlite3_column_count(statement)).map {
            sqlite3_column_text(statement, $0).map { String(cString: $0) } ?? "NULL"
        }.joined(separator: "|"))
    }
    sqlite3_finalize(statement)
    return rows
}

func query(_ url: URL, _ sql: String) -> [String] {
    // A copy, so looking never checkpoints the file under test.
    let work = base.appendingPathComponent("look-\(UUID().uuidString)")
    try! fm.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: work) }
    for suffix in ["", "-wal"] where fm.fileExists(atPath: url.path + suffix) {
        try! fm.copyItem(atPath: url.path + suffix, toPath: work.path + "/db" + suffix)
    }
    let db = open(work.appendingPathComponent("db"))
    defer { sqlite3_close(db) }
    return strings(db, sql)
}

/// Every row of every table, each value with its type.
func dump(_ url: URL) -> [String] {
    var result: [String] = []
    for table in query(url, "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name") {
        let columns = query(url, "SELECT name FROM pragma_table_info('\(table)')")
        let list = columns.map { "quote(\"\($0)\")" }.joined(separator: "||','||")
        result += query(url, "SELECT \(list) FROM \(table)").sorted().map { table + ":" + $0 }
    }
    return result
}

func bytes(_ url: URL) -> Data {
    ["", "-wal", "-journal"].reduce(into: Data()) { $0 += (try? Data(contentsOf: URL(fileURLWithPath: url.path + $1))) ?? Data() }
}

func contains(_ url: URL, _ text: String) -> Bool { bytes(url).range(of: Data(text.utf8)) != nil }

// MARK: - Chromium fixtures

// Structure of a current History and Cookies file, table for table.
let historySchema = strict("""
CREATE TABLE meta(key LONGVARCHAR NOT NULL UNIQUE PRIMARY KEY, value LONGVARCHAR);
CREATE TABLE urls(id INTEGER PRIMARY KEY AUTOINCREMENT,url LONGVARCHAR,title LONGVARCHAR,visit_count INTEGER DEFAULT 0 NOT NULL,typed_count INTEGER DEFAULT 0 NOT NULL,last_visit_time INTEGER NOT NULL,hidden INTEGER DEFAULT 0 NOT NULL);
CREATE TABLE visits(id INTEGER PRIMARY KEY AUTOINCREMENT,url INTEGER NOT NULL,visit_time INTEGER NOT NULL,from_visit INTEGER,external_referrer_url TEXT,transition INTEGER DEFAULT 0 NOT NULL,segment_id INTEGER,visit_duration INTEGER DEFAULT 0 NOT NULL,incremented_omnibox_typed_score BOOLEAN DEFAULT FALSE NOT NULL,opener_visit INTEGER,originator_cache_guid TEXT,originator_visit_id INTEGER,originator_from_visit INTEGER,originator_opener_visit INTEGER,is_known_to_sync BOOLEAN DEFAULT FALSE NOT NULL,consider_for_ntp_most_visited BOOLEAN DEFAULT FALSE NOT NULL,visited_link_id INTEGER DEFAULT 0 NOT NULL,app_id TEXT);
CREATE TABLE visit_source(id INTEGER PRIMARY KEY,source INTEGER NOT NULL);
CREATE INDEX visits_url_index ON visits (url);
CREATE INDEX visits_from_index ON visits (from_visit);
CREATE INDEX visits_time_index ON visits (visit_time);
CREATE INDEX visits_originator_id_index ON visits (originator_visit_id);
CREATE TABLE keyword_search_terms (keyword_id INTEGER NOT NULL,url_id INTEGER NOT NULL,term LONGVARCHAR NOT NULL,normalized_term LONGVARCHAR NOT NULL);
CREATE INDEX keyword_search_terms_index1 ON keyword_search_terms (keyword_id, normalized_term);
CREATE INDEX keyword_search_terms_index2 ON keyword_search_terms (url_id);
CREATE INDEX keyword_search_terms_index3 ON keyword_search_terms (term);
CREATE TABLE downloads (id INTEGER PRIMARY KEY,guid VARCHAR NOT NULL,current_path LONGVARCHAR NOT NULL,target_path LONGVARCHAR NOT NULL,start_time INTEGER NOT NULL,received_bytes INTEGER NOT NULL,total_bytes INTEGER NOT NULL,state INTEGER NOT NULL,danger_type INTEGER NOT NULL,interrupt_reason INTEGER NOT NULL,hash BLOB NOT NULL,end_time INTEGER NOT NULL,opened INTEGER NOT NULL,last_access_time INTEGER NOT NULL,transient INTEGER NOT NULL,referrer VARCHAR NOT NULL,site_url VARCHAR NOT NULL,embedder_download_data VARCHAR NOT NULL,tab_url VARCHAR NOT NULL,tab_referrer_url VARCHAR NOT NULL,http_method VARCHAR NOT NULL,by_ext_id VARCHAR NOT NULL,by_ext_name VARCHAR NOT NULL,by_web_app_id VARCHAR NOT NULL,etag VARCHAR NOT NULL,last_modified VARCHAR NOT NULL,mime_type VARCHAR(255) NOT NULL,original_mime_type VARCHAR(255) NOT NULL);
CREATE TABLE downloads_url_chains (id INTEGER NOT NULL,chain_index INTEGER NOT NULL,url LONGVARCHAR NOT NULL, PRIMARY KEY (id, chain_index) );
CREATE TABLE downloads_slices (download_id INTEGER NOT NULL,offset INTEGER NOT NULL,received_bytes INTEGER NOT NULL,finished INTEGER NOT NULL DEFAULT 0,PRIMARY KEY (download_id, offset) );
CREATE TABLE segments (id INTEGER PRIMARY KEY,name VARCHAR,url_id INTEGER NON NULL);
CREATE INDEX segments_name ON segments(name);
CREATE INDEX segments_url_id ON segments(url_id);
CREATE TABLE segment_usage (id INTEGER PRIMARY KEY,segment_id INTEGER NOT NULL,time_slot INTEGER NOT NULL,visit_count INTEGER DEFAULT 0 NOT NULL);
CREATE INDEX segment_usage_time_slot_segment_id ON segment_usage(time_slot, segment_id);
CREATE INDEX segments_usage_seg_id ON segment_usage(segment_id);
CREATE TABLE content_annotations(visit_id INTEGER PRIMARY KEY,visibility_score NUMERIC,floc_protected_score NUMERIC,categories VARCHAR,page_topics_model_version INTEGER,annotation_flags INTEGER NOT NULL,entities VARCHAR,related_searches VARCHAR,search_normalized_url VARCHAR,search_terms LONGVARCHAR,alternative_title VARCHAR,page_language VARCHAR,password_state INTEGER DEFAULT 0 NOT NULL,has_url_keyed_image BOOLEAN NOT NULL);
CREATE TABLE context_annotations(visit_id INTEGER PRIMARY KEY,context_annotation_flags INTEGER NOT NULL,duration_since_last_visit INTEGER,page_end_reason INTEGER,total_foreground_duration INTEGER,browser_type INTEGER DEFAULT 0 NOT NULL,window_id INTEGER DEFAULT -1 NOT NULL,tab_id INTEGER DEFAULT -1 NOT NULL,task_id INTEGER DEFAULT -1 NOT NULL,root_task_id INTEGER DEFAULT -1 NOT NULL,parent_task_id INTEGER DEFAULT -1 NOT NULL,response_code INTEGER DEFAULT 0 NOT NULL);
CREATE TABLE clusters(cluster_id INTEGER PRIMARY KEY AUTOINCREMENT,should_show_on_prominent_ui_surfaces BOOLEAN NOT NULL,label VARCHAR NOT NULL,raw_label VARCHAR NOT NULL,triggerability_calculated BOOLEAN NOT NULL,originator_cache_guid TEXT NOT NULL,originator_cluster_id INTEGER NOT NULL);
CREATE TABLE clusters_and_visits(cluster_id INTEGER NOT NULL,visit_id INTEGER NOT NULL,score NUMERIC DEFAULT 0 NOT NULL,engagement_score NUMERIC DEFAULT 0 NOT NULL,url_for_deduping LONGVARCHAR NOT NULL,normalized_url LONGVARCHAR NOT NULL,url_for_display LONGVARCHAR NOT NULL,interaction_state INTEGER DEFAULT 0 NOT NULL,PRIMARY KEY(cluster_id,visit_id))WITHOUT ROWID;
CREATE INDEX clusters_for_visit ON clusters_and_visits(visit_id);
CREATE TABLE cluster_keywords(cluster_id INTEGER NOT NULL,keyword VARCHAR NOT NULL,type INTEGER NOT NULL,score NUMERIC NOT NULL,collections VARCHAR NOT NULL);
CREATE INDEX cluster_keywords_cluster_id_index ON cluster_keywords(cluster_id);
CREATE TABLE cluster_visit_duplicates(visit_id INTEGER NOT NULL,duplicate_visit_id INTEGER NOT NULL,PRIMARY KEY(visit_id,duplicate_visit_id))WITHOUT ROWID;
CREATE TABLE visited_links(id INTEGER PRIMARY KEY AUTOINCREMENT,link_url_id INTEGER NOT NULL,top_level_url LONGVARCHAR NOT NULL,frame_url LONGVARCHAR NOT NULL,visit_count INTEGER DEFAULT 0 NOT NULL);
CREATE INDEX visited_links_index ON visited_links (link_url_id, top_level_url, frame_url);
CREATE TABLE history_sync_metadata (storage_key INTEGER PRIMARY KEY NOT NULL, value BLOB);
CREATE TABLE journeys (journey_id TEXT PRIMARY KEY NOT NULL, title TEXT NOT NULL, emoji TEXT, overview TEXT, short_overview TEXT, creation_time_micros INTEGER NOT NULL);
CREATE INDEX journeys_creation_time_idx ON journeys (creation_time_micros);
CREATE TABLE journey_history_entries (journey_id TEXT NOT NULL, visit_timestamp_micros INTEGER NOT NULL, PRIMARY KEY (journey_id, visit_timestamp_micros)) WITHOUT ROWID;
CREATE INDEX journey_history_entries_timestamp_idx ON journey_history_entries (visit_timestamp_micros);
CREATE TABLE journey_continuation_queries (id INTEGER PRIMARY KEY, journey_id TEXT NOT NULL, title TEXT NOT NULL, prompt TEXT NOT NULL);
CREATE INDEX journey_continuation_queries_journey_id_idx ON journey_continuation_queries (journey_id);
CREATE TABLE journey_collections (journey_id TEXT NOT NULL, position INTEGER NOT NULL, title TEXT NOT NULL, PRIMARY KEY (journey_id, position)) WITHOUT ROWID;
CREATE TABLE journey_collection_items (journey_id TEXT NOT NULL, collection_position INTEGER NOT NULL, item_position INTEGER NOT NULL, visit_timestamp_micros INTEGER NOT NULL, PRIMARY KEY (journey_id, collection_position, item_position)) WITHOUT ROWID;
CREATE TABLE journey_sync_metadata (storage_key TEXT PRIMARY KEY NOT NULL, value BLOB NOT NULL);
CREATE INDEX urls_url_index ON urls (url);
INSERT INTO meta VALUES('version','70'),('last_compatible_version','16');
""")

let cookieSchema = strict("""
CREATE TABLE meta(key LONGVARCHAR NOT NULL UNIQUE PRIMARY KEY, value LONGVARCHAR);
CREATE TABLE cookies(creation_utc INTEGER NOT NULL,host_key TEXT NOT NULL,top_frame_site_key TEXT NOT NULL,name TEXT NOT NULL,value TEXT NOT NULL,encrypted_value BLOB NOT NULL,path TEXT NOT NULL,expires_utc INTEGER NOT NULL,is_secure INTEGER NOT NULL,is_httponly INTEGER NOT NULL,last_access_utc INTEGER NOT NULL,has_expires INTEGER NOT NULL,is_persistent INTEGER NOT NULL,priority INTEGER NOT NULL,samesite INTEGER NOT NULL,source_scheme INTEGER NOT NULL,source_port INTEGER NOT NULL,last_update_utc INTEGER NOT NULL,source_type INTEGER NOT NULL,has_cross_site_ancestor INTEGER NOT NULL);
CREATE UNIQUE INDEX cookies_unique_index ON cookies(host_key, top_frame_site_key, has_cross_site_ancestor, name, path, source_scheme, source_port);
INSERT INTO meta VALUES('version','24'),('last_compatible_version','24');
""")

/// The fixtures fill only the columns that matter here.
func strict(_ sql: String) -> String { sql.replacingOccurrences(of: " NOT NULL", with: "") + "\n" }

/// One visit per address, with something in every table that hangs on it.
func page(_ id: Int, _ host: String, _ tag: String) -> String {
    let url = "https://\(host)/MARKPATH\(tag)?q=MARKQUERY\(tag)", time = 1000 + id
    return """
    INSERT INTO urls VALUES(\(id),'\(url)','MARKTITLE\(tag)',1,0,\(time),0);
    INSERT INTO visits(id,url,visit_time,from_visit,segment_id,opener_visit,visited_link_id) VALUES(\(id),\(id),\(time),0,\(id),0,\(id));
    INSERT INTO visit_source VALUES(\(id),1);
    INSERT INTO keyword_search_terms VALUES(2,\(id),'MARKTERM\(tag)','markterm');
    INSERT INTO segments VALUES(\(id),'\(url)',\(id));
    INSERT INTO segment_usage VALUES(\(id),\(id),5,1);
    INSERT INTO content_annotations(visit_id,annotation_flags,search_terms,has_url_keyed_image) VALUES(\(id),0,'MARKSEARCH\(tag)',0);
    INSERT INTO context_annotations(visit_id,context_annotation_flags) VALUES(\(id),0);
    INSERT INTO clusters(cluster_id,label) VALUES(\(id),'MARKLABEL\(tag)');
    INSERT INTO clusters_and_visits(cluster_id,visit_id,url_for_display) VALUES(\(id),\(id),'\(url)');
    INSERT INTO cluster_keywords(cluster_id,keyword) VALUES(\(id),'MARKWORD\(tag)');
    INSERT INTO cluster_visit_duplicates VALUES(\(id),\(id + 500));
    INSERT INTO visited_links VALUES(\(id),\(id),'\(url)','\(url)',1);
    INSERT INTO journeys(journey_id,title) VALUES('j\(id)','MARKJOURNEY\(tag)');
    INSERT INTO journey_history_entries VALUES('j\(id)',\(time));
    INSERT INTO journey_continuation_queries(id,journey_id,title) VALUES(\(id),'j\(id)','MARKNEXT\(tag)');
    INSERT INTO journey_collections VALUES('j\(id)',0,'MARKSHELF\(tag)');
    INSERT INTO journey_collection_items VALUES('j\(id)',0,0,\(time));
    """
}

let goneHosts = ["shop.example", "www.shop.example", "sub.shop.example"]
let keptHosts = ["evil-shop.example", "news.co.uk", "other.co.uk", "one.github.io", "two.github.io", "192.0.2.7", "localhost"]

func history(_ url: URL, gone: Bool = true) {
    var sql = historySchema
    if gone { for (index, host) in goneHosts.enumerated() { sql += page(index + 1, host, "GONE") } }
    for (index, host) in keptHosts.enumerated() { sql += page(index + 11, host, "KEPT") }
    sql += "INSERT INTO downloads(id,guid,current_path,tab_url,site_url) VALUES(1,'g','/tmp/x','https://shop.example/file','');"
    make(url, sql)
}

let goneCookieHosts = [".shop.example", "shop.example", "sub.shop.example"]
let keptCookieHosts = [".evil-shop.example", "one.github.io", "two.github.io", ".news.co.uk"]

func cookie(_ host: String, _ tag: String, _ name: String = "") -> String {
    "INSERT INTO cookies(creation_utc,host_key,top_frame_site_key,name,value,encrypted_value,path,expires_utc) VALUES(1,'\(host)','','MARKNAME\(tag)\(name)','MARKVALUE\(tag)',CAST('MARKSECRET\(tag)' AS BLOB),'/',0);"
}

func cookies(_ url: URL, gone: Bool = true) {
    var sql = cookieSchema
    if gone { for host in goneCookieHosts { sql += cookie(host, "GONE") } }
    for host in keptCookieHosts { sql += cookie(host, "KEPT") }
    make(url, sql)
}

// MARK: - Firefox fixtures

let placesSchema = """
PRAGMA user_version=80;
CREATE TABLE moz_places(id INTEGER PRIMARY KEY, url LONGVARCHAR, title LONGVARCHAR, rev_host LONGVARCHAR, visit_count INTEGER DEFAULT 0, typed INTEGER DEFAULT 0 NOT NULL, frecency INTEGER DEFAULT -1 NOT NULL, last_visit_date INTEGER, foreign_count INTEGER DEFAULT 0 NOT NULL, origin_id INTEGER REFERENCES moz_origins(id), recalc_frecency INTEGER NOT NULL DEFAULT 0);
CREATE TABLE moz_historyvisits(id INTEGER PRIMARY KEY, from_visit INTEGER, place_id INTEGER, visit_date INTEGER, visit_type INTEGER, triggeringPlaceId INTEGER);
CREATE TABLE moz_historyvisits_extra(visit_id INTEGER PRIMARY KEY NOT NULL, sync_json TEXT);
CREATE TABLE moz_places_extra(place_id INTEGER PRIMARY KEY NOT NULL, sync_json TEXT);
CREATE TABLE moz_origins(id INTEGER PRIMARY KEY, prefix TEXT NOT NULL, host TEXT NOT NULL, frecency INTEGER NOT NULL, recalc_frecency INTEGER NOT NULL DEFAULT 0, UNIQUE(host, prefix));
CREATE TABLE moz_bookmarks(id INTEGER PRIMARY KEY, type INTEGER, fk INTEGER, title LONGVARCHAR);
CREATE TABLE moz_keywords(id INTEGER PRIMARY KEY AUTOINCREMENT, keyword TEXT UNIQUE, place_id INTEGER);
CREATE TABLE moz_inputhistory(place_id INTEGER NOT NULL, input LONGVARCHAR NOT NULL, use_count INTEGER, PRIMARY KEY(place_id, input));
CREATE TABLE moz_annos(id INTEGER PRIMARY KEY, place_id INTEGER NOT NULL, content LONGVARCHAR);
CREATE TABLE moz_places_metadata(id INTEGER PRIMARY KEY, place_id INTEGER NOT NULL, referrer_place_id INTEGER, search_query_id INTEGER);
CREATE TABLE moz_places_metadata_search_queries(id INTEGER PRIMARY KEY, terms TEXT NOT NULL UNIQUE);
CREATE TABLE moz_meta(key TEXT PRIMARY KEY, value NOT NULL) WITHOUT ROWID;
CREATE INDEX moz_places_originidindex ON moz_places(origin_id);
"""

func places(_ url: URL) {
    var sql = placesSchema
    let hosts = ["shop.example", "sub.shop.example", "evil-shop.example"]
    for (index, host) in hosts.enumerated() {
        let id = index + 1, tag = host == "evil-shop.example" ? "KEPT" : "GONE"
        sql += """
        INSERT INTO moz_origins VALUES(\(id),'https://','\(host)',10,0);
        INSERT INTO moz_places VALUES(\(id),'https://\(host)/MARKPATH\(tag)','MARKTITLE\(tag)','x',1,1,10,5,0,\(id),0);
        INSERT INTO moz_historyvisits VALUES(\(id),0,\(id),5,1,NULL);
        INSERT INTO moz_historyvisits_extra VALUES(\(id),'{}');
        INSERT INTO moz_places_extra VALUES(\(id),'{}');
        INSERT INTO moz_inputhistory VALUES(\(id),'MARKINPUT\(tag)',1);
        INSERT INTO moz_annos VALUES(\(id),\(id),'MARKNOTE\(tag)');
        INSERT INTO moz_places_metadata_search_queries VALUES(\(id),'MARKTERM\(tag)\(id)');
        INSERT INTO moz_places_metadata VALUES(\(id),\(id),NULL,\(id));
        """
    }
    // A bookmarked page on a removed site, and a kept visit that came from a removed one.
    sql += """
    INSERT INTO moz_places VALUES(4,'https://shop.example/bookmarked','Saved','x',2,0,10,5,1,1,0);
    INSERT INTO moz_bookmarks VALUES(1,1,4,'Saved');
    INSERT INTO moz_historyvisits VALUES(4,3,4,6,1,NULL);
    INSERT INTO moz_historyvisits VALUES(5,4,3,7,1,1);
    INSERT INTO moz_places_metadata VALUES(9,3,1,NULL);
    """
    make(url, sql)
}

func firefoxCookies(_ url: URL) {
    var sql = "PRAGMA user_version=17; CREATE TABLE moz_cookies(id INTEGER PRIMARY KEY, originAttributes TEXT NOT NULL DEFAULT '', name TEXT, value TEXT, host TEXT, path TEXT);"
    for (host, tag) in [(".shop.example", "GONE"), ("shop.example", "GONE"), ("evil-shop.example", "KEPT")] {
        sql += "INSERT INTO moz_cookies(name,value,host,path) VALUES('MARKNAME\(tag)','MARKVALUE\(tag)','\(host)','/');"
    }
    make(url, sql)
}

// MARK: - World

final class Switches: @unchecked Sendable {
    var running: Set<String> = []
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    var beforeWrite: (URL) -> Void = { _ in }
    var passes = true
    var restoreFails = false
}

struct World {
    let root: URL, backups: URL, switches = Switches()
    let engine: BrowserData

    init(_ name: String) {
        let folder = base.appendingPathComponent(name)
        root = folder.appendingPathComponent("support")
        backups = folder.appendingPathComponent("backups")
        let switches = switches
        var environment = BrowserEnvironment(supportRoot: root, backupRoot: backups,
                                             workRoot: folder.appendingPathComponent("work"), running: { switches.running })
        environment.now = { switches.now }
        environment.beforeWrite = { switches.beforeWrite($0) }
        environment.checkAfterWrite = { _ in switches.passes }
        environment.restoreCopy = {
            if switches.restoreFails { throw CocoaError(.fileWriteOutOfSpace) }
            try FileManager.default.copyItem(at: $0, to: $1)
        }
        engine = BrowserData(environment: environment)
    }

    func file(_ path: String) -> URL { root.appendingPathComponent(path) }
}

var transcript = ""
func note<T>(_ value: T) -> T {
    transcript += String(describing: value) + "\n"
    if let results = value as? [BrowserResult] { transcript += results.map(\.text).joined(separator: "\n") }
    return value
}

func select(_ profiles: [BrowserProfile], _ browser: BrowserKind, _ folder: String, _ site: String,
            _ kind: BrowserDataKind) -> Set<BrowserSelection> {
    let profile = profiles.first { $0.browser == browser && $0.folderName == folder }!
    return [BrowserSelection(profileID: profile.id, site: site, kind: kind)]
}

func only(_ results: [BrowserResult], line: UInt = #line) -> BrowserOutcome {
    expect(results.count == 1, "one database, got \(results.count)", line: line)
    return results[0].outcome
}

func isRefused(_ outcome: BrowserOutcome, _ part: String) -> Bool {
    if case .refused(let why) = outcome { return why.contains(part) }
    return false
}

@main struct BrowserDataCheck {
    static func main() {
        defer { try? fm.removeItem(at: base) }

        // MARK: - Grouping and addresses

        for (host, site) in [("shop.example", "shop.example"), ("sub.shop.example", "shop.example"), ("evil-shop.example", "evil-shop.example"),
                             ("a.b.news.co.uk", "news.co.uk"), ("other.co.uk", "other.co.uk"), ("co.uk", "co.uk"),
                             ("shop.com.au", "shop.com.au"), ("one.github.io", "one.github.io"), ("x.two.github.io", "two.github.io"),
                             ("a.vercel.app", "a.vercel.app"), ("a.herokuapp.com", "a.herokuapp.com"), ("www.example.de", "example.de"),
                             ("192.0.2.7", "192.0.2.7"), ("[2001:db8::1]", "[2001:db8::1]"), ("localhost", "localhost"),
                             ("a.tokyo.jp", "a.tokyo.jp"), ("b.tokyo.jp", "b.tokyo.jp"), ("x.k12.ca.us", "x.k12.ca.us"),
                             ("bucket.s3.eu.amazonaws.com", "bucket.s3.eu.amazonaws.com")] {
            expect(BrowserSites.site(of: host) == site, "site of \(host) is \(BrowserSites.site(of: host))")
        }
        expect(BrowserSites.host(ofAddress: "https://user:pw@Shop.Example:8443/a@b.example/?x#y") == "shop.example", "host only")
        expect(BrowserSites.host(ofAddress: "blob:https://shop.example/123") == "shop.example", "blob")
        expect(BrowserSites.host(ofAddress: "https://evil.example?u=https://shop.example") == "evil.example", "query is not the host")
        expect(BrowserSites.host(ofAddress: "file:///tmp/x") == nil && BrowserSites.host(ofAddress: "chrome://settings") == nil, "no host")

        // The shared engine of a test build sees nothing and treats every browser as running.
        expect(BrowserData.shared.profiles().isEmpty && BrowserData.shared.backups().isEmpty, "shared is inert")
        expect(BrowserKind.allCases.allSatisfy { $0.isRunning(BrowserData.shared.environment.running()) }, "shared refuses")
        expect(BrowserKind.chrome.isRunning(["com.google.Chrome.helper.renderer"]), "helper counts")
        expect(!BrowserKind.chrome.isRunning(["com.google.ChromeRemoteDesktop"]), "another app does not")

        // MARK: - Listing

        let world = World("main")
        let chromeHistory = world.file("Google/Chrome/Default/History"), chromeCookies = world.file("Google/Chrome/Default/Cookies")
        history(chromeHistory)
        cookies(chromeCookies)
        history(world.file("Google/Chrome/Profile 1/History"))
        cookies(world.file("Google/Chrome/Profile 1/Cookies"))
        cookies(world.file("Dia/User Data/Default/Network/Cookies"))
        history(world.file("Google/Chrome/System Profile/History"))
        let outside = base.appendingPathComponent("outside")
        history(outside.appendingPathComponent("History"))
        try! fm.createSymbolicLink(at: world.file("Google/Chrome/Profile 2"), withDestinationURL: outside)
        try! fm.createDirectory(at: world.file("Google/Chrome/Profile 3"), withIntermediateDirectories: true)
        try! fm.createSymbolicLink(at: world.file("Google/Chrome/Profile 3/History"), withDestinationURL: outside.appendingPathComponent("History"))

        var profiles = note(world.engine.profiles())
        expect(profiles.map { "\($0.browser.rawValue) \($0.folderName)" } == ["chrome Default", "chrome Profile 1", "dia Default"],
               "profiles: \(profiles.map(\.folderName))")
        let first = profiles[0]
        expect(first.problems.isEmpty, "readable: \(first.problems)")
        let shop = first.sites.first { $0.name == "shop.example" }!
        expect(shop.hosts == ["shop.example", "sub.shop.example", "www.shop.example"], "exact hosts \(shop.hosts)")
        expect(shop.cookies == 3 && shop.pages == 3 && shop.visits == 3, "shop counts \(shop)")
        expect(first.sites.map(\.name).contains("one.github.io") && first.sites.map(\.name).contains("two.github.io"), "github split")
        expect(!fm.fileExists(atPath: world.engine.environment.workRoot.path), "read copies removed")
        expect(world.engine.preview([], in: profiles).items.isEmpty, "nothing preselected")
        let empty = note(world.engine.remove(world.engine.preview([], in: profiles)))
        expect(empty.isEmpty, "nothing to do")

        // MARK: - Cookies of one profile

        let untouched = [chromeHistory, world.file("Google/Chrome/Profile 1/History"), world.file("Google/Chrome/Profile 1/Cookies"),
                         world.file("Dia/User Data/Default/Network/Cookies")]
        let untouchedBytes = untouched.map { bytes($0) }
        let cleanCookies = base.appendingPathComponent("clean/Cookies")
        cookies(cleanCookies, gone: false)
        let cookiePreview = note(world.engine.preview(select(profiles, .chrome, "Default", "shop.example", .cookies), in: profiles))
        expect(cookiePreview.totals == BrowserCounts(cookies: 3), "preview \(cookiePreview.totals)")
        var results = note(world.engine.remove(cookiePreview))
        expect(only(results) == .removed(BrowserCounts(cookies: 3)), "cookies removed: \(results[0].text)")
        expect(results[0].schemaVersion == 24, "version recorded")
        expect(dump(chromeCookies) == dump(cleanCookies), "other cookie rows identical")
        expect(untouched.map { bytes($0) } == untouchedBytes, "history and other profiles untouched")
        for marker in ["MARKVALUEGONE", "MARKNAMEGONE", "MARKSECRETGONE", "sub.shop.example"] {
            expect(!contains(chromeCookies, marker), "\(marker) still in the file")
        }
        expect(contains(chromeCookies, "MARKVALUEKEPT"), "marker search works")

        // MARK: - History

        let cleanHistory = base.appendingPathComponent("clean/History")
        history(cleanHistory, gone: false)
        let downloads = query(chromeHistory, "SELECT * FROM downloads")
        results = note(world.engine.remove(world.engine.preview(select(profiles, .chrome, "Default", "shop.example", .history), in: profiles)))
        expect(only(results) == .removed(BrowserCounts(pages: 3, visits: 3)), "history removed: \(results[0].text)")
        expect(results[0].text.contains("Synced history") && results[0].schemaVersion == 70, "sync warning")
        let after = dump(chromeHistory), wanted = dump(cleanHistory).filter { !$0.hasPrefix("downloads:") }
        expect(after.filter { !$0.hasPrefix("downloads:") } == wanted,
               "other rows identical: \(Set(after).symmetricDifference(Set(wanted)).prefix(5))")
        expect(query(chromeHistory, "SELECT * FROM downloads") == downloads, "downloads list kept")
        for marker in ["MARKPATHGONE", "MARKQUERYGONE", "MARKTITLEGONE", "MARKTERMGONE", "MARKSEARCHGONE", "MARKLABELGONE",
                       "MARKWORDGONE", "MARKJOURNEYGONE", "MARKNEXTGONE", "MARKSHELFGONE", "www.shop.example"] {
            expect(!contains(chromeHistory, marker), "\(marker) still in the file")
        }

        // Kept rows that pointed at removed ones.
        let second = world.file("Google/Chrome/Profile 1/History")
        edit(second, """
        UPDATE visits SET from_visit=11 WHERE id=2;
        UPDATE visits SET from_visit=2 WHERE id=3;
        UPDATE visits SET from_visit=3, opener_visit=2, external_referrer_url='https://shop.example/MARKPATHGONE' WHERE id=12;
        UPDATE visits SET visited_link_id=99 WHERE id=13;
        INSERT INTO visited_links VALUES(99,13,'https://shop.example/','https://shop.example/',1);
        INSERT INTO clusters_and_visits(cluster_id,visit_id,url_for_display) VALUES(11,1,'x');
        INSERT INTO journey_history_entries VALUES('j14',1001);
        """)
        profiles = note(world.engine.profiles())
        results = note(world.engine.remove(world.engine.preview(select(profiles, .chrome, "Profile 1", "shop.example", .history), in: profiles)))
        expect(only(results) == .removed(BrowserCounts(pages: 3, visits: 3)), "crossed rows: \(results[0].text)")
        expect(query(second, "SELECT from_visit, opener_visit, external_referrer_url FROM visits WHERE id=12") == ["11|0|NULL"],
               "relinked: \(query(second, "SELECT from_visit, opener_visit, external_referrer_url FROM visits WHERE id=12"))")
        expect(query(second, "SELECT visited_link_id FROM visits WHERE id=13") == ["0"], "visited link cleared")
        expect(query(second, "SELECT visit_id FROM clusters_and_visits WHERE cluster_id=11") == ["11"], "shared group stays")
        expect(query(second, "SELECT count(*) FROM journeys WHERE journey_id='j14'") == ["0"], "mixed journey goes")

        // MARK: - Refusals

        func fresh(_ name: String) -> (World, URL, BrowserPreview) {
            let world = World(name)
            let file = world.file("Google/Chrome/Default/History")
            history(file)
            let profiles = world.engine.profiles()
            return (world, file, world.engine.preview(select(profiles, .chrome, "Default", "shop.example", .history), in: profiles))
        }

        func refused(_ name: String, _ part: String, line: UInt = #line, _ prepare: (World, URL) -> Void) {
            let (world, file, preview) = fresh(name)
            prepare(world, file)
            let before = dump(file)
            let outcome = only(note(world.engine.remove(preview)), line: line)
            expect(isRefused(outcome, part), "\(name): \(outcome)", line: line)
            expect(dump(file) == before, "\(name) left alone", line: line)
            expect(world.engine.backups().isEmpty, "\(name) leaves no backup", line: line)
        }

        refused("running", "is running") { world, _ in world.switches.running = ["com.google.Chrome.helper"] }
        refused("singleton", "holds this profile") { world, _ in
            try! fm.createSymbolicLink(atPath: world.file("Google/Chrome/SingletonLock").path, withDestinationPath: "mac-\(getpid())")
        }
        refused("started meanwhile", "is running") { world, _ in
            world.switches.beforeWrite = { _ in world.switches.running = ["com.google.Chrome"] }
        }
        refused("trigger", "does not know") { _, file in
            edit(file, "CREATE TRIGGER t AFTER DELETE ON urls BEGIN DELETE FROM meta; END;")
        }
        refused("unknown table", "does not know") { _, file in edit(file, "CREATE TABLE extra(url_id INTEGER);") }
        refused("virtual table", "does not know") { _, file in edit(file, "CREATE VIRTUAL TABLE words USING fts5(body);") }
        refused("missing column", "does not know") { _, file in edit(file, "ALTER TABLE keyword_search_terms RENAME COLUMN url_id TO other;") }
        refused("swapped", "changed since") { _, file in
            let other = file.path + ".new"
            try! fm.copyItem(atPath: file.path, toPath: other)
            expect(rename(other, file.path) == 0, "swap")
        }
        refused("swapped late", "changed since") { world, _ in
            world.switches.beforeWrite = { file in
                try! fm.copyItem(atPath: file.path, toPath: file.path + ".new")
                _ = rename(file.path + ".new", file.path)
            }
        }
        refused("symlinked profile", "changed since") { world, _ in
            let profile = world.file("Google/Chrome/Default"), moved = world.file("Google/Chrome/elsewhere")
            try! fm.moveItem(at: profile, to: moved)
            try! fm.createSymbolicLink(at: profile, withDestinationURL: moved)
        }

        do {
            let (world, file, preview) = fresh("locked")
            let holder = open(file)
            run(holder, "BEGIN EXCLUSIVE")
            let outcome = only(note(world.engine.remove(preview)))
            expect(isRefused(outcome, "in use"), "locked: \(outcome)")
            run(holder, "ROLLBACK")
            sqlite3_close(holder)
            try! fm.createSymbolicLink(atPath: world.file("Google/Chrome/SingletonLock").path, withDestinationPath: "mac-99999999")
            expect(only(world.engine.remove(preview)) == .removed(BrowserCounts(pages: 3, visits: 3)), "a stale lock does not block")
        }

        // MARK: - Write-ahead log, failed check, backups, restore

        /// Leaves rows that exist only in the log, as a browser that was killed would.
        func logged(_ file: URL) {
            let source = base.appendingPathComponent("wal-\(UUID().uuidString)")
            cookies(source)
            let writer = open(source)
            run(writer, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;" + cookie("shop.example", "GONE", "late") + cookie("kept.example", "KEPT"))
            try! fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try! fm.copyItem(at: source, to: file)
            try! fm.copyItem(atPath: source.path + "-wal", toPath: file.path + "-wal")
            sqlite3_close(writer)
        }

        let wal = World("wal")
        let walFile = wal.file("Google/Chrome/Default/Cookies")
        logged(walFile)
        var walProfiles = note(wal.engine.profiles())
        let walSelection = select(walProfiles, .chrome, "Default", "shop.example", .cookies)
        let walPreview = wal.engine.preview(walSelection, in: walProfiles)
        expect(walPreview.totals.cookies == 4, "rows in the log are counted: \(walPreview.totals)")
        let original = (try! Data(contentsOf: walFile), try! Data(contentsOf: URL(fileURLWithPath: walFile.path + "-wal")))
        let originalRows = dump(walFile)

        wal.switches.passes = false
        var outcome = only(note(wal.engine.remove(walPreview)))
        if case .restored = outcome {} else { expect(false, "failed check restores: \(outcome)") }
        expect((try! Data(contentsOf: walFile)) == original.0, "database restored byte for byte")
        expect((try? Data(contentsOf: URL(fileURLWithPath: walFile.path + "-wal"))) == original.1, "log restored byte for byte")
        expect(dump(walFile) == originalRows, "rows back")

        expect(isRefused(only(wal.engine.remove(walPreview)), "changed since"), "a restored file has to be listed again")
        walProfiles = wal.engine.profiles()
        wal.switches.restoreFails = true
        outcome = only(note(wal.engine.remove(wal.engine.preview(select(walProfiles, .chrome, "Default", "shop.example", .cookies), in: walProfiles))))
        if case .restoreFailed(_, let path) = outcome {
            expect(fm.fileExists(atPath: path + "/database"), "the named backup exists")
            expect(wal.engine.backups().contains { $0.folder.path == path }, "and is listed")
        } else {
            expect(false, "failed restore is reported: \(outcome)")
        }

        let good = World("restore")
        let goodFile = good.file("Google/Chrome/Default/Cookies")
        logged(goodFile)
        walProfiles = good.engine.profiles()
        let goodRows = dump(goodFile)
        results = note(good.engine.remove(good.engine.preview(select(walProfiles, .chrome, "Default", "shop.example", .cookies), in: walProfiles)))
        expect(only(results) == .removed(BrowserCounts(cookies: 4)), "log case: \(results[0].text)")
        for marker in ["MARKVALUEGONE", "MARKNAMEGONE"] { expect(!contains(goodFile, marker), "\(marker) left in file or log") }
        expect(query(goodFile, "SELECT count(*) FROM cookies WHERE host_key='kept.example'") == ["1"], "logged row of another site kept")

        let backup = note(good.engine.backups())[0]
        expect(backup.kind == .cookies && backup.sites == 1 && backup.browser == .chrome && backup.profileName == "Default", "\(backup)")
        func mode(_ url: URL) -> Int { (try! fm.attributesOfItem(atPath: url.path)[.posixPermissions] as! NSNumber).intValue }
        expect(mode(good.backups) == 0o700 && mode(backup.folder) == 0o700, "folder modes")
        let files = try! fm.contentsOfDirectory(atPath: backup.folder.path)
        expect(files.contains("database") && files.contains("database-wal") && files.contains("manifest.json"), "backup files \(files)")
        for name in files { expect(mode(backup.folder.appendingPathComponent(name)) == 0o600, "mode of \(name)") }
        let manifest = try! String(contentsOf: backup.folder.appendingPathComponent("manifest.json"), encoding: .utf8)
        expect(!manifest.contains(".example"), "no hosts in the manifest")
        transcript += manifest

        good.switches.running = ["com.google.Chrome"]
        expect(isRefused(note([good.engine.restore(backup)])[0].outcome, "is running"), "no restore while running")
        good.switches.running = []
        var forged = try! JSONSerialization.jsonObject(with: Data(manifest.utf8)) as! [String: Any]
        forged["original"] = outside.appendingPathComponent("History").path
        try! JSONSerialization.data(withJSONObject: forged).write(to: backup.folder.appendingPathComponent("manifest.json"))
        expect(isRefused(good.engine.restore(backup).outcome, "no longer"), "no restore outside the browser folders")
        try! Data(manifest.utf8).write(to: backup.folder.appendingPathComponent("manifest.json"))
        good.switches.now += 60
        let restored = note([good.engine.restore(backup)])[0]
        expect(restored.outcome == .restoredBackup, "restore by hand: \(restored.text)")
        expect(dump(goodFile) == goodRows, "all rows back")
        expect(good.engine.backups().count == 2 && good.engine.backups()[0].sites == 0, "state before the restore kept")

        // Expiry
        let foreign = good.backups.appendingPathComponent("mine")
        try! fm.createDirectory(at: foreign, withIntermediateDirectories: true)
        try! Data("keep".utf8).write(to: foreign.appendingPathComponent("database"))
        let older = good.engine.backups()[1].folder, newer = good.engine.backups()[0].folder
        let extra = good.backups.appendingPathComponent("with-extra")
        try! fm.copyItem(at: older, to: extra)
        try! Data().write(to: extra.appendingPathComponent("notes.txt"))
        let elsewhere = base.appendingPathComponent("elsewhere")
        try! fm.copyItem(at: older, to: elsewhere)
        try! fm.createSymbolicLink(at: good.backups.appendingPathComponent("link"), withDestinationURL: elsewhere)
        expect(good.engine.removeExpired(now: good.switches.now + 6 * 86_400) == 0, "six days: kept")
        expect(good.engine.removeExpired(now: good.switches.now + 7 * 86_400 - 30) == 1, "only the older one")
        expect(!fm.fileExists(atPath: older.path) && fm.fileExists(atPath: newer.path), "older gone")
        expect(good.engine.removeExpired(now: good.switches.now + 30 * 86_400) == 1, "then the newer one")
        for kept in [foreign, extra, elsewhere] { expect(fm.fileExists(atPath: kept.appendingPathComponent("database").path), "\(kept.lastPathComponent) kept") }

        // MARK: - Firefox

        let fox = World("firefox")
        let placesFile = fox.file("Firefox/Profiles/abc.default/places.sqlite")
        let foxCookies = fox.file("Firefox/Profiles/abc.default/cookies.sqlite")
        places(placesFile)
        firefoxCookies(foxCookies)
        let foxProfiles = note(fox.engine.profiles())
        expect(foxProfiles.count == 1 && foxProfiles[0].problems.isEmpty, "firefox readable \(foxProfiles.map(\.problems))")
        let both = select(foxProfiles, .firefox, "abc.default", "shop.example", .history)
            .union(select(foxProfiles, .firefox, "abc.default", "shop.example", .cookies))
        let foxPreview = note(fox.engine.preview(both, in: foxProfiles))
        expect(foxPreview.totals == BrowserCounts(cookies: 2, pages: 3, visits: 3), "firefox counts \(foxPreview.totals)")

        // Held by another process, as a running Firefox does.
        let lockPath = placesFile.deletingLastPathComponent().appendingPathComponent(".parentlock").path
        fm.createFile(atPath: lockPath, contents: nil)
        let holder = Process(), ready = Pipe()
        holder.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        holder.arguments = ["-e", "use Fcntl qw(:DEFAULT F_SETLK F_WRLCK); open(my $f, '+<', $ARGV[0]) or die; my $l = pack('q q l s s', 0, 0, 0, F_WRLCK, 0); fcntl($f, F_SETLK, $l) or die; $| = 1; print 'ok'; sleep 15;", lockPath]
        holder.standardOutput = ready
        try! holder.run()
        expect(ready.fileHandleForReading.availableData == Data("ok".utf8), "lock helper")
        for result in note(fox.engine.remove(foxPreview)) { expect(isRefused(result.outcome, "holds this profile"), "firefox held: \(result.text)") }
        holder.terminate()
        holder.waitUntilExit()

        for result in note(fox.engine.remove(foxPreview)) {
            if case .removed = result.outcome {} else { expect(false, "firefox: \(result.text)") }
        }
        expect(query(placesFile, "SELECT id, visit_count, last_visit_date FROM moz_places ORDER BY id") == ["3|1|5", "4|0|NULL"], "bookmark survives without history")
        expect(query(placesFile, "SELECT count(*) FROM moz_bookmarks") == ["1"], "bookmarks kept")
        expect(query(placesFile, "SELECT host FROM moz_origins ORDER BY id") == ["shop.example", "evil-shop.example"], "origins")
        expect(query(placesFile, "SELECT id, from_visit, triggeringPlaceId FROM moz_historyvisits ORDER BY id") == ["3|0|NULL", "5|3|NULL"], "visits relinked")
        expect(query(placesFile, "SELECT place_id, referrer_place_id FROM moz_places_metadata ORDER BY id") == ["3|NULL", "3|NULL"], "metadata")
        for table in ["moz_inputhistory", "moz_annos", "moz_places_extra", "moz_places_metadata_search_queries"] {
            expect(query(placesFile, "SELECT count(*) FROM \(table)") == ["1"], "\(table) keeps only the other site")
        }
        expect(query(foxCookies, "SELECT host FROM moz_cookies") == ["evil-shop.example"], "firefox cookies")
        for marker in ["MARKPATHGONE", "MARKTITLEGONE", "MARKINPUTGONE", "MARKNOTEGONE", "MARKTERMGONE"] {
            expect(!contains(placesFile, marker), "\(marker) still in places")
        }
        expect(!contains(foxCookies, "MARKVALUEGONE"), "firefox cookie value gone")

        // MARK: - Nothing private comes out, and no query reads a secret

        for marker in ["MARKVALUE", "MARKSECRET", "MARKNAME", "MARKPATH", "MARKQUERY", "MARKTITLE", "MARKTERM", "MARKSEARCH",
                       "MARKINPUT", "https://"] {
            expect(!transcript.contains(marker), "\(marker) in public output")
        }
        let source = try! String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("BrowserData.swift"), encoding: .utf8)
        expect(!source.contains("encrypted_value"), "encrypted_value is never named")
        let reading = source.components(separatedBy: "\n").filter { $0.contains("SELECT") && $0.range(of: "\\b(value|name|title)\\b", options: .regularExpression) != nil }
        expect(reading.allSatisfy { $0.contains("FROM meta WHERE key = 'version'") || $0.contains("FROM sqlite_master") }, "queries: \(reading)")
        expect(!source.contains("SELECT *") && !source.contains(" LIKE "), "no star, no pattern")

        print("PASS browser data: listing, exact-host removal, refusals, backup, restore, expiry, Firefox")
    }
}
