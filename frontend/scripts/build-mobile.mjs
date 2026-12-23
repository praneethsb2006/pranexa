import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import path from "node:path";
import { repairMobileSegments } from "./repair-mobile-segments.mjs";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const nextCli = path.join(root, "node_modules", "next", "dist", "bin", "next");
const build = spawnSync(process.execPath, [nextCli, "build"], {
  cwd: root,
  env: { ...process.env, PRANEXA_MOBILE_EXPORT: "1" },
  stdio: "inherit",
});

if (build.error) throw build.error;
if (build.status !== 0) {
  throw new Error(`Mobile Next.js build failed (${build.signal ?? build.status}).`);
}

const repaired = await repairMobileSegments(path.join(root, "mobile-out"));
console.log(`Mobile export: repaired ${repaired} segment payload path(s).`);
