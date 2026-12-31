export const PROTOCOL = 1;
export const MAX_BYTES = 1_000_000;
export const MAX_LIST = 2000;
export const MAX_ACT = 500;
export const MAX_TITLE = 300;
export const MAX_URL = 2000;

// Cuts by UTF-16 units without leaving half a surrogate pair.
export function cut(value, max) {
  let text = typeof value === "string" ? value : "";
  if (text.length > max) {
    text = text.slice(0, max);
    const last = text.charCodeAt(max - 1);
    if (last >= 0xd800 && last <= 0xdbff) text = text.slice(0, -1);
  }
  return text.toWellFormed();
}

// UTF-8 size as Chrome writes it: its JSON writer also escapes "<", U+2028 and U+2029.
export function wireBytes(value) {
  const json = JSON.stringify(value);
  const less = json.match(/</g)?.length ?? 0;
  const separators = json.match(/[\u2028\u2029]/g)?.length ?? 0;
  return new TextEncoder().encode(json).length + 5 * less + 3 * separators;
}

const isObject = (v) => typeof v === "object" && v !== null && !Array.isArray(v);
const isCount = (v) => Number.isSafeInteger(v) && v >= 0;

// Returns {kind: "closed"|"command"|"error"|"ignore", ...}.
export function parse(message) {
  if (!isObject(message) || typeof message.type !== "string") return { kind: "ignore" };
  const { type, id } = message;
  if (type === "closed") {
    const reason = ["notOpen", "refused"].includes(message.reason) ? message.reason : "ended";
    return { kind: "closed", reason };
  }
  // Without a usable id there is nothing an answer could refer to.
  if (!Number.isSafeInteger(id) || id <= 0) return { kind: "ignore" };
  const error = (reason) => ({ kind: "error", reply: { type: "error", id, reason } });
  if (!["list", "close", "suspend"].includes(type)) return error("unknownCommand");
  if (wireBytes(message) > MAX_BYTES) return error("badRequest");
  if (type === "list") return { kind: "command", type, id };
  const { tabs } = message;
  if (!Array.isArray(tabs) || tabs.length > MAX_ACT) return error("badRequest");
  const unique = new Map();
  for (const entry of tabs) {
    if (!isObject(entry) || !isCount(entry.tab) || typeof entry.url !== "string" || entry.url.length > MAX_URL) {
      return error("badRequest");
    }
    if (!unique.has(entry.tab)) unique.set(entry.tab, { tab: entry.tab, url: entry.url });
  }
  return { kind: "command", type, id, tabs: [...unique.values()] };
}

function describe(tab) {
  const entry = {
    tab: tab.id,
    window: tab.windowId,
    index: tab.index,
    title: cut(tab.title, MAX_TITLE),
    url: cut(tab.url, MAX_URL),
    active: tab.active === true,
    pinned: tab.pinned === true,
    audible: tab.audible === true,
    discarded: tab.discarded === true,
  };
  if (Number.isFinite(tab.lastAccessed)) entry.lastAccessed = tab.lastAccessed;
  return entry;
}

export function tabsMessage(id, chromeTabs) {
  const usable = chromeTabs.filter((t) => isCount(t.id) && !t.incognito);
  const message = { type: "tabs", id, tabs: [], truncated: false };
  let size = wireBytes(message);
  for (const tab of usable) {
    const entry = describe(tab);
    const added = wireBytes(entry) + (message.tabs.length ? 1 : 0);
    if (message.tabs.length === MAX_LIST || size + added > MAX_BYTES) {
      message.truncated = true;
      break;
    }
    message.tabs.push(entry);
    size += added;
  }
  return message;
}

// A tab that is on its way to another address counts as changed.
export function sameAddress(tab, url) {
  return cut(tab.url, MAX_URL) === url && (!tab.pendingUrl || cut(tab.pendingUrl, MAX_URL) === url);
}
