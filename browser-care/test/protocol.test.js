import test from "node:test";
import assert from "node:assert/strict";
import { cut, wireBytes, parse, tabsMessage, sameAddress, MAX_BYTES, MAX_URL } from "../protocol.js";
import { tab } from "./fake-chrome.js";

test("cut never leaves half a surrogate pair", () => {
  assert.equal(cut("ab😀", 3), "ab");
  assert.equal(cut("ab😀", 4), "ab😀");
  assert.equal(cut("a\ud800b", 10), "a�b");
  assert.equal(cut(undefined, 10), "");
  const long = cut("x" + "😀".repeat(400), 300);
  assert.equal(long.length, 299);
  assert.ok(long.isWellFormed());
});

test("wire size counts UTF-8 bytes and Chrome's escapes", () => {
  assert.equal(wireBytes("é😀"), 8);
  assert.equal(wireBytes("<"), 8);
  assert.equal(wireBytes("\u2028"), 8);
});

test("list entries carry the agreed fields, missing values handled", () => {
  const { tabs, truncated } = tabsMessage(1, [tab(1), tab(2, { url: undefined, title: undefined, lastAccessed: undefined }),
    tab(undefined), tab(-1), tab(3, { incognito: true })]);
  assert.equal(truncated, false);
  assert.deepEqual(tabs.map((t) => t.tab), [1, 2]);
  assert.deepEqual(tabs[0], { tab: 1, window: 1, index: 1, title: "Invented 1", url: "https://example.test/1",
    active: false, pinned: false, audible: false, discarded: false, lastAccessed: 1001 });
  assert.equal(tabs[1].url, "");
  assert.equal(tabs[1].title, "");
  assert.ok(!("lastAccessed" in tabs[1]));
});

test("2,001 tabs are cut to 2,000 and marked", () => {
  const message = tabsMessage(1, Array.from({ length: 2001 }, (_, i) => tab(i + 1, { title: "", url: "a:b" })));
  assert.equal(message.tabs.length, 2000);
  assert.equal(message.truncated, true);
  assert.equal(tabsMessage(1, Array.from({ length: 2000 }, (_, i) => tab(i + 1))).truncated, false);
});

test("long titles, emoji and escaped characters stay under the size limit", () => {
  for (const filler of ["😀", "<", "€"]) {
    const many = Array.from({ length: 2000 }, (_, i) => tab(i + 1, { title: filler.repeat(500), url: "https://example.test/" + filler.repeat(2500) }));
    const message = tabsMessage(7, many);
    assert.equal(message.truncated, true, filler);
    assert.ok(message.tabs.length > 0);
    assert.ok(wireBytes(message) <= MAX_BYTES, filler);
    const sent = JSON.stringify(message);
    assert.ok(sent.isWellFormed());
    assert.doesNotMatch(sent, /\\ud[89a-f]/i);
  }
});

test("valid commands, extra fields ignored, duplicates once", () => {
  assert.deepEqual(parse({ type: "list", id: 1, extra: true }), { kind: "command", type: "list", id: 1 });
  const close = parse({ type: "close", id: 2, tabs: [{ tab: 5, url: "a", x: 1 }, { tab: 6, url: "" }, { tab: 5, url: "b" }] });
  assert.deepEqual(close.tabs, [{ tab: 5, url: "a" }, { tab: 6, url: "" }]);
  const full = Array.from({ length: 500 }, (_, i) => ({ tab: i, url: "a" }));
  assert.equal(parse({ type: "suspend", id: 3, tabs: full }).tabs.length, 500);
});

test("unknown and malformed input is refused", () => {
  for (const bad of [null, undefined, 5, "list", [], {}, { type: 1, id: 1 }, { type: "list" }, { type: "list", id: 0 },
    { type: "list", id: -1 }, { type: "list", id: 1.5 }, { type: "list", id: "1" }]) {
    assert.deepEqual(parse(bad), { kind: "ignore" });
  }
  assert.equal(parse({ type: "open", id: 4 }).reply.reason, "unknownCommand");
  const entry = { tab: 1, url: "a" };
  for (const tabs of [undefined, {}, "x", [null], [[]], [{ tab: "1", url: "a" }], [{ tab: 1.5, url: "a" }],
    [{ tab: -1, url: "a" }], [{ tab: 1 }], [{ tab: 1, url: 2 }], [{ tab: 1, url: "a".repeat(MAX_URL + 1) }],
    [entry, {}], Array(501).fill(entry)]) {
    assert.deepEqual(parse({ type: "close", id: 4, tabs }), { kind: "error", reply: { type: "error", id: 4, reason: "badRequest" } });
  }
  assert.equal(parse({ type: "list", id: 4, junk: "é".repeat(500_001) }).reply.reason, "badRequest");
});

test("closed messages from the host", () => {
  assert.equal(parse({ type: "closed", reason: "notOpen" }).reason, "notOpen");
  assert.equal(parse({ type: "closed", reason: "refused" }).reason, "refused");
  assert.equal(parse({ type: "closed", reason: "other" }).reason, "ended");
});

test("address check compares cut values and pending navigation", () => {
  const url = "https://example.test/" + "a".repeat(3000);
  assert.ok(sameAddress({ url }, cut(url, MAX_URL)));
  assert.ok(sameAddress({}, ""));
  assert.ok(sameAddress({ url: "a:1", pendingUrl: "a:1" }, "a:1"));
  assert.ok(!sameAddress({ url: "a:1", pendingUrl: "a:2" }, "a:1"));
  assert.ok(!sameAddress({ url: "a:2" }, "a:1"));
  assert.ok(!sameAddress({}, "a:1"));
});
