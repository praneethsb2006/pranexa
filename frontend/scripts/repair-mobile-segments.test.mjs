import assert from "node:assert/strict";
import { mkdtemp, mkdir, readFile, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { test } from "node:test";
import { repairMobileSegments } from "./repair-mobile-segments.mjs";

test("repairs nested payloads, preserves originals, and is idempotent", async (t) => {
  const root = await mkdtemp(path.join(os.tmpdir(), "pranexa-segments-"));
  t.after(() => rm(root, { recursive: true, force: true }));
  const directory = path.join(root, "courses", "chat", "__next.courses", "chat");
  await mkdir(directory, { recursive: true });
  const source = path.join(directory, "__PAGE__.txt");
  const target = path.join(root, "courses", "chat", "__next.courses.chat.__PAGE__.txt");
  await writeFile(path.join(root, "courses", "chat", "index.html"), "");
  await writeFile(source, "payload");
  assert.equal(await repairMobileSegments(root), 1);
  assert.equal(await readFile(source, "utf8"), "payload");
  assert.equal(await readFile(target, "utf8"), "payload");
  assert.equal(await repairMobileSegments(root), 0);
});

test("fails rather than overwriting a conflicting payload", async (t) => {
  const root = await mkdtemp(path.join(os.tmpdir(), "pranexa-segments-"));
  t.after(() => rm(root, { recursive: true, force: true }));
  const directory = path.join(root, "chat", "__next.chat");
  await mkdir(directory, { recursive: true });
  await writeFile(path.join(root, "chat", "index.html"), "");
  await writeFile(path.join(directory, "__PAGE__.txt"), "source");
  const target = path.join(root, "chat", "__next.chat.__PAGE__.txt");
  await writeFile(target, "different");
  await assert.rejects(repairMobileSegments(root), /Conflicting mobile segment payload/);
  assert.equal(await readFile(target, "utf8"), "different");
});

test("leaves already-flat exports unchanged", async (t) => {
  const root = await mkdtemp(path.join(os.tmpdir(), "pranexa-segments-"));
  t.after(() => rm(root, { recursive: true, force: true }));
  const route = path.join(root, "chat");
  await mkdir(route, { recursive: true });
  await writeFile(path.join(route, "index.html"), "");
  const target = path.join(route, "__next.chat.__PAGE__.txt");
  await writeFile(target, "flat");
  assert.equal(await repairMobileSegments(root), 0);
  assert.equal(await readFile(target, "utf8"), "flat");
});

test("does not flatten similarly named directories outside exported routes", async (t) => {
  const root = await mkdtemp(path.join(os.tmpdir(), "pranexa-segments-"));
  t.after(() => rm(root, { recursive: true, force: true }));
  const directory = path.join(root, "assets", "__next.example");
  await mkdir(directory, { recursive: true });
  await writeFile(path.join(directory, "notes.txt"), "asset");
  assert.equal(await repairMobileSegments(root), 0);
  await assert.rejects(readFile(path.join(root, "assets", "__next.example.notes.txt")), {
    code: "ENOENT",
  });
});
