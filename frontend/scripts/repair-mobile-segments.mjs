import { readdir, readFile, copyFile } from "node:fs/promises";
import { constants } from "node:fs";
import path from "node:path";

export async function repairMobileSegments(exportDir) {
  let repaired = 0;

  async function visit(directory) {
    const entries = await readdir(directory, { withFileTypes: true });
    const isRoute = entries.some((entry) => entry.isFile() && entry.name === "index.html");
    for (const entry of entries) {
      const current = path.join(directory, entry.name);
      if (entry.isSymbolicLink()) {
        throw new Error(`Unexpected symbolic link in mobile export: ${current}`);
      }
      if (!entry.isDirectory()) continue;
      if (isRoute && entry.name.startsWith("__next.")) {
        await flattenSegments(current, directory, entry.name, []);
      } else if (!entry.name.startsWith("__next.")) {
        await visit(current);
      }
    }
  }

  async function flattenSegments(directory, routeDir, prefix, segments) {
    for (const entry of await readdir(directory, { withFileTypes: true })) {
      const source = path.join(directory, entry.name);
      if (entry.isSymbolicLink()) {
        throw new Error(`Unexpected symbolic link in mobile segment: ${source}`);
      }
      if (entry.isDirectory()) {
        await flattenSegments(source, routeDir, prefix, [...segments, entry.name]);
      } else if (entry.isFile() && entry.name.endsWith(".txt")) {
        const target = path.join(routeDir, [prefix, ...segments, entry.name].join("."));
        try {
          await copyFile(source, target, constants.COPYFILE_EXCL);
          repaired++;
        } catch (error) {
          if (error.code !== "EEXIST") throw error;
          const [original, existing] = await Promise.all([readFile(source), readFile(target)]);
          if (!original.equals(existing)) {
            throw new Error(`Conflicting mobile segment payload: ${target}`, { cause: error });
          }
        }
      } else {
        throw new Error(`Unexpected mobile segment entry: ${source}`);
      }
    }
  }

  await visit(exportDir);
  return repaired;
}
