import { PROTOCOL, parse, tabsMessage, sameAddress } from "./protocol.js";

const HOST = "local.folderatlas.browsercare";

export const STATES = {
  connecting: { badge: "...", title: "Connecting to Folder Atlas" },
  connected: { badge: "ON", title: "Connected to Folder Atlas" },
  notOpen: { badge: "!", title: "Open Browser Care in Folder Atlas, then click again" },
  setup: { badge: "SET", title: "Folder Atlas is not installed or the connection is not set up. Open Browser Care in Folder Atlas, press Connect Chrome, then click again" },
  refused: { badge: "NO", title: "Folder Atlas refused the connection. Open Browser Care in Folder Atlas, then click again" },
  ended: { badge: "", title: "Disconnected. Click to connect again" },
};

let port = null;

function show(name) {
  const { badge, title } = STATES[name];
  chrome.action.setBadgeText({ text: badge }).catch(() => {});
  chrome.action.setTitle({ title }).catch(() => {});
}

function connect() {
  if (port) return;
  let opened;
  try {
    opened = chrome.runtime.connectNative(HOST);
  } catch {
    show("setup");
    return;
  }
  port = opened;
  let answered = false;
  let queue = Promise.resolve();
  show("connecting");

  opened.onMessage.addListener((message) => {
    if (port !== opened) return;
    const request = parse(message);
    if (request.kind === "closed") {
      port = null;
      opened.disconnect();
      show(request.reason);
    } else if (request.kind === "error") {
      send(opened, request.reply);
    } else if (request.kind === "command") {
      if (!answered) show("connected");
      answered = true;
      queue = queue
        .then(() => run(opened, request))
        .catch(() => send(opened, { type: "error", id: request.id, reason: "failed" }));
    }
  });
  opened.onDisconnect.addListener(() => {
    // Reading lastError keeps Chrome from logging it.
    const failed = chrome.runtime.lastError !== undefined;
    if (port !== opened) return;
    port = null;
    show(failed && !answered ? "setup" : "ended");
  });
  send(opened, { type: "hello", protocol: PROTOCOL, version: chrome.runtime.getManifest().version });
}

function send(to, message) {
  if (port !== to) return;
  try {
    to.postMessage(message);
  } catch {
    // The port closed first; onDisconnect reports it.
  }
}

async function run(from, { type, id, tabs }) {
  if (port !== from) return;
  if (type === "list") {
    send(from, tabsMessage(id, await chrome.tabs.query({})));
    return;
  }
  const results = [];
  for (const { tab, url } of tabs) {
    const result = await act(from, type, tab, url);
    if (result === null) return;
    results.push({ tab, result });
  }
  send(from, { type: "results", id, results });
}

// One attempt for one tab. null: the connection is gone, do nothing more.
async function act(from, type, id, url) {
  if (port !== from) return null;
  let tab;
  try {
    tab = await chrome.tabs.get(id);
  } catch (error) {
    return /no tab with id/i.test(error?.message) ? "missing" : "failed";
  }
  if (port !== from) return null;
  if (!sameAddress(tab, url)) return "changed";
  try {
    if (type === "close") {
      await chrome.tabs.remove(id);
      return "done";
    }
    if (tab.active) return "active";
    if (tab.discarded) return "done";
    // The returned tab can carry a new id.
    const discarded = await chrome.tabs.discard(id);
    return discarded && discarded.discarded !== false ? "done" : "failed";
  } catch (error) {
    return /no tab with id/i.test(error?.message) ? "missing" : "failed";
  }
}

chrome.action.onClicked.addListener(connect);
