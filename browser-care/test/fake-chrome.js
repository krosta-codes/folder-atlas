export const tick = () => new Promise((resolve) => setImmediate(resolve));
export const settle = async () => { for (let i = 0; i < 20; i++) await tick(); };

const event = () => {
  const listeners = [];
  return { addListener: (f) => listeners.push(f), emit: (...a) => listeners.forEach((f) => f(...a)), listeners };
};

export function tab(id, extra = {}) {
  return { id, windowId: 1, index: id, title: `Invented ${id}`, url: `https://example.test/${id}`, active: false,
    pinned: false, audible: false, discarded: false, incognito: false, lastAccessed: 1000 + id, ...extra };
}

export function fakeChrome(tabs = []) {
  const chrome = {
    ports: [], calls: [], badge: "", title: "", store: new Map(tabs.map((t) => [t.id, t])),
    action: {
      onClicked: event(),
      setBadgeText: async ({ text }) => { chrome.badge = text; },
      setTitle: async ({ title }) => { chrome.title = title; },
    },
    runtime: {
      lastError: undefined,
      getManifest: () => ({ version: "1.0.0" }),
      connectNative(name) {
        const port = { name, sent: [], closed: false, onMessage: event(), onDisconnect: event(),
          postMessage(m) { if (port.closed) throw new Error("disconnected"); port.sent.push(structuredClone(m)); },
          disconnect() { port.closed = true; } };
        chrome.ports.push(port);
        return port;
      },
    },
    tabs: {
      query: async () => [...chrome.store.values()],
      get: async (id) => {
        chrome.calls.push(["get", id]);
        if (!chrome.store.has(id)) throw new Error(`No tab with id: ${id}.`);
        return { ...chrome.store.get(id) };
      },
      remove: async (id) => { chrome.calls.push(["remove", id]); chrome.store.delete(id); },
      discard: async (id) => {
        chrome.calls.push(["discard", id]);
        const next = { ...chrome.store.get(id), id: id + 10_000, discarded: true };
        chrome.store.delete(id);
        chrome.store.set(next.id, next);
        return next;
      },
    },
    // Test helpers.
    click: () => chrome.action.onClicked.emit({}),
    drop(port, error) {
      chrome.runtime.lastError = error ? { message: error } : undefined;
      port.closed = true;
      port.onDisconnect.emit(port);
      chrome.runtime.lastError = undefined;
    },
  };
  return chrome;
}

let loads = 0;
// A fresh service worker against its own fake.
export async function load(tabs) {
  const chrome = fakeChrome(tabs);
  globalThis.chrome = chrome;
  const worker = await import(`../service-worker.js?load=${++loads}`);
  return { chrome, worker };
}
