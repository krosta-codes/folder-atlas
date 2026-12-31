import test from "node:test";
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { existsSync, readFileSync, readdirSync } from "node:fs";

const root = new URL("../", import.meta.url);
const read = (name) => readFileSync(new URL(name, root), "utf8");
const manifest = JSON.parse(read("manifest.json"));
export const EXTENSION_ID = "pbobjkgleigongokagkfbicocbjcboeg";

test("permissions and reach are exactly as agreed", () => {
  assert.deepEqual(Object.keys(manifest).sort(), ["action", "background", "description", "icons", "incognito", "key",
    "manifest_version", "minimum_chrome_version", "name", "permissions", "version"]);
  assert.equal(manifest.manifest_version, 3);
  assert.equal(manifest.name, "Folder Atlas Browser Care");
  assert.equal(manifest.version, "1.0.0");
  assert.deepEqual(manifest.permissions, ["tabs", "nativeMessaging"]);
  assert.equal(manifest.incognito, "not_allowed");
  assert.equal(manifest.minimum_chrome_version, "121");
  assert.deepEqual(Object.keys(manifest.action).sort(), ["default_icon", "default_title"]);
});

test("the public key gives the fixed extension ID", () => {
  const hex = createHash("sha256").update(Buffer.from(manifest.key, "base64")).digest("hex").slice(0, 32);
  const id = [...hex].map((c) => String.fromCharCode(97 + parseInt(c, 16))).join("");
  assert.equal(id, EXTENSION_ID);
});

test("icons exist in the named sizes", () => {
  for (const [size, path] of Object.entries(manifest.icons)) {
    assert.ok(existsSync(new URL(path, root)));
    const png = readFileSync(new URL(path, root));
    assert.equal(png.readUInt32BE(16), Number(size));
    assert.equal(png.readUInt32BE(20), Number(size));
  }
});

test("no console, storage, timers, alarms or remote code", () => {
  for (const name of readdirSync(root).filter((n) => n.endsWith(".js"))) {
    assert.doesNotMatch(read(name), /console\.|chrome\.storage|chrome\.alarms|setTimeout|setInterval|localStorage|indexedDB|fetch\(|https?:\/\/|eval\(/, name);
  }
});
