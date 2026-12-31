import test from "node:test";
import assert from "node:assert/strict";
import { load, settle, tab } from "./fake-chrome.js";

process.on("exit", (code) => { if (code === 0) console.log("PASS browser-care service worker"); });

const address = (id) => `https://example.test/${id}`;
const pick = (...ids) => ids.map((id) => ({ tab: id, url: address(id) }));

async function connected(tabs) {
  const context = await load(tabs);
  context.chrome.click();
  context.port = context.chrome.ports.at(-1);
  context.ask = async (message) => {
    context.port.onMessage.emit(message);
    await settle();
    return context.port.sent.at(-1);
  };
  return context;
}
const acted = (chrome) => chrome.calls.filter(([name]) => name !== "get");

test("a click connects once and says hello", async () => {
  const { chrome, port, ask } = await connected([tab(1)]);
  assert.equal(chrome.action.onClicked.listeners.length, 1);
  chrome.click();
  assert.equal(chrome.ports.length, 1);
  assert.equal(port.name, "local.folderatlas.browsercare");
  assert.deepEqual(port.sent, [{ type: "hello", protocol: 1, version: "1.0.0" }]);
  assert.equal(chrome.title, "Connecting to Folder Atlas");
  assert.equal((await ask({ type: "list", id: 1 })).type, "tabs");
  assert.equal(chrome.badge, "ON");
  chrome.click();
  assert.equal(chrome.ports.length, 1);
  assert.equal(chrome.badge, "ON");
});

test("state texts for closed, missing setup and disconnect; the next click resets", async () => {
  for (const [reason, title] of [["notOpen", "Open Browser Care in Folder Atlas, then click again"], ["refused", /refused/], ["ended", /^Disconnected/]]) {
    const { chrome, port } = await connected();
    port.onMessage.emit({ type: "closed", reason });
    typeof title === "string" ? assert.equal(chrome.title, title) : assert.match(chrome.title, title);
    assert.equal(port.closed, true);
    chrome.drop(port, "Native host has exited.");
    typeof title === "string" ? assert.equal(chrome.title, title) : assert.match(chrome.title, title);
    chrome.click();
    assert.equal(chrome.ports.length, 2);
    assert.equal(chrome.badge, "...");
  }
  const setup = await connected();
  setup.chrome.drop(setup.port, "Specified native messaging host not found.");
  assert.equal(setup.chrome.badge, "SET");
  assert.match(setup.chrome.title, /not set up/);
  const later = await connected();
  await later.ask({ type: "list", id: 1 });
  later.chrome.drop(later.port, "Native host has exited.");
  assert.match(later.chrome.title, /^Disconnected/);
  assert.equal(later.chrome.badge, "");
  const thrown = await load();
  thrown.chrome.runtime.connectNative = () => { throw new Error("x"); };
  thrown.chrome.click();
  assert.equal(thrown.chrome.badge, "SET");
});

test("close: results in request order, one failure does not stop the others", async () => {
  const { chrome, ask } = await connected([tab(1), tab(2, { url: "https://example.test/elsewhere" }), tab(3), tab(4), tab(5, { active: true }),
    tab(6, { pendingUrl: "https://example.test/next" })]);
  const remove = chrome.tabs.remove;
  chrome.tabs.remove = async (id) => {
    if (id === 3) { chrome.calls.push(["remove", id]); throw new Error("Tabs cannot be edited right now."); }
    return remove(id);
  };
  const answer = await ask({ type: "close", id: 9, tabs: pick(5, 2, 99, 3, 6, 4, 1, 4) });
  assert.deepEqual(answer, { type: "results", id: 9, results: [
    { tab: 5, result: "done" }, { tab: 2, result: "changed" }, { tab: 99, result: "missing" }, { tab: 3, result: "failed" },
    { tab: 6, result: "changed" }, { tab: 4, result: "done" }, { tab: 1, result: "done" }] });
  assert.deepEqual(acted(chrome), [["remove", 5], ["remove", 3], ["remove", 4], ["remove", 1]]);
});

test("a tab that navigates between list and close stays open", async () => {
  const { chrome, ask } = await connected([tab(1)]);
  const listed = await ask({ type: "list", id: 1 });
  chrome.store.set(1, tab(1, { url: "https://example.test/new" }));
  const answer = await ask({ type: "close", id: 2, tabs: [{ tab: 1, url: listed.tabs[0].url }] });
  assert.equal(answer.results[0].result, "changed");
  assert.deepEqual(acted(chrome), []);
});

test("a long address is compared in full, not only up to the cut", async () => {
  const long = "https://example.test/?q=" + "a".repeat(3000);
  const { chrome, ask } = await connected([tab(1, { url: long + "1" }), tab(2, { url: long + "2" }), tab(3, { url: "https://example.test/" })]);
  const listed = await ask({ type: "list", id: 1 });
  chrome.store.set(1, tab(1, { url: long + "changed" }));
  chrome.store.set(3, tab(3, { url: long + "3" }));
  const targets = listed.tabs.map((t) => ({ tab: t.tab, url: t.url }));
  targets[2].url = targets[0].url;
  const answer = await ask({ type: "close", id: 2, tabs: targets });
  assert.deepEqual(answer.results.map((r) => r.result), ["changed", "done", "changed"]);
  assert.deepEqual(acted(chrome), [["remove", 2]]);
});

test("suspend: active, already discarded, refused, undefined and new ids", async () => {
  const { chrome, ask } = await connected([tab(1, { active: true }), tab(2, { discarded: true }), tab(3), tab(4), tab(5), tab(6)]);
  const discard = chrome.tabs.discard;
  chrome.tabs.discard = async (id) => {
    if (id === 3) throw new Error("Cannot discard tab with id: 3.");
    if (id === 4) return undefined;
    if (id === 5) return { ...tab(5), discarded: false };
    return discard(id);
  };
  const answer = await ask({ type: "suspend", id: 2, tabs: pick(1, 2, 3, 4, 5, 6) });
  assert.deepEqual(answer.results.map((r) => r.result), ["active", "done", "failed", "failed", "failed", "done"]);
  assert.deepEqual(acted(chrome), [["discard", 6]]);
  const again = await ask({ type: "suspend", id: 3, tabs: pick(6) });
  assert.equal(again.results[0].result, "missing");
});

test("errors: unknown command, bad input, failing query; no title or address leaves in them", async () => {
  const { chrome, ask, port } = await connected([tab(1)]);
  assert.deepEqual(await ask({ type: "navigate", id: 5, url: address(1) }), { type: "error", id: 5, reason: "unknownCommand" });
  assert.deepEqual(await ask({ type: "close", id: 6, tabs: [{ tab: 1 }] }), { type: "error", id: 6, reason: "badRequest" });
  chrome.tabs.query = async () => { throw new Error(`secret ${address(1)}`); };
  assert.deepEqual(await ask({ type: "list", id: 7 }), { type: "error", id: 7, reason: "failed" });
  const count = port.sent.length;
  await ask("garbage");
  assert.equal(port.sent.length, count);
  assert.deepEqual(acted(chrome), []);
});

test("commands run one after another", async () => {
  const { chrome, port } = await connected([tab(1), tab(2)]);
  let release;
  const remove = chrome.tabs.remove;
  chrome.tabs.remove = async (id) => { if (id === 1) await new Promise((r) => { release = r; }); return remove(id); };
  port.onMessage.emit({ type: "close", id: 1, tabs: pick(1) });
  port.onMessage.emit({ type: "close", id: 2, tabs: pick(2) });
  await settle();
  assert.deepEqual(chrome.calls, [["get", 1]]);
  release();
  await settle();
  assert.deepEqual(port.sent.slice(1).map((m) => m.id), [1, 2]);
});

test("after a disconnect nothing more is done and the old port is ignored", async () => {
  for (const moment of ["get", "remove"]) {
    const { chrome, port } = await connected([tab(1), tab(2), tab(3)]);
    const original = chrome.tabs[moment];
    chrome.tabs[moment] = async (id) => { const value = await original(id); chrome.drop(port); return value; };
    port.onMessage.emit({ type: "close", id: 1, tabs: pick(1, 2, 3) });
    port.onMessage.emit({ type: "close", id: 2, tabs: pick(3) });
    await settle();
    assert.deepEqual(acted(chrome), moment === "get" ? [] : [["remove", 1]]);
    assert.equal(port.sent.length, 1);
    chrome.click();
    const next = chrome.ports.at(-1);
    port.onMessage.emit({ type: "close", id: 3, tabs: pick(3) });
    port.onDisconnect.emit(port);
    await settle();
    assert.ok(chrome.store.has(3));
    assert.equal(chrome.badge, "...");
    assert.equal(next.sent.length, 1);
  }
});
