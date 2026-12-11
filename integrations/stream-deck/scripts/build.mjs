import { build } from "esbuild";
import { execFileSync } from "node:child_process";
import { mkdir, readFile, writeFile, rm } from "node:fs/promises";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
const root = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const plugin = resolve(root, "com.joeblau.stream-studio.sdPlugin");
process.chdir(root);
await mkdir(resolve(plugin, "bin"), { recursive: true });
await build({ entryPoints: ["src/plugin.ts"], bundle: true, minify: true, platform: "node", format: "esm", target: "node24",
  outfile: resolve(plugin, "bin/plugin.js"), legalComments: "linked",
  banner: { js: 'import {createRequire} from "node:module"; const require = createRequire(import.meta.url);' } });
// No native helper: the plugin pairs with Stream automatically and keeps the token in memory.
await rm(resolve(plugin, "bin/keychain-helper"), { force: true });
await rm(resolve(plugin, ".DS_Store"), { force: true });
execFileSync("python3", ["scripts/build-icons.py"]);
execFileSync("python3", ["scripts/generate-profiles.py"]);
let licenses = "Stream Studio uses the following pinned, permissively licensed runtime packages.\n\n";
for (const name of ["@elgato/streamdeck", "@elgato/utils", "@elgato/schemas", "zod", "ws"]) {
  const pkg = JSON.parse(await readFile(resolve(root, `node_modules/${name}/package.json`), "utf8"));
  const notice = (await readFile(resolve(root, `node_modules/${name}/LICENSE`), "utf8")).replaceAll("\r\n", "\n").trimEnd();
  licenses += `${name} ${pkg.version} (${pkg.license})\n${notice}\n\n`;
}
await writeFile(resolve(plugin, "THIRD_PARTY_LICENSES.txt"), licenses.trimEnd() + "\n\nProfile template notice (Elgato MemoryGame):\n" + await readFile(resolve(root, "profiles/ELGATO_MEMORYGAME_LICENSE.txt"), "utf8"));
console.log("Built plugin.");
