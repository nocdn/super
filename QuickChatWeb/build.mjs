import { build } from "esbuild";
import { execFileSync } from "node:child_process";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import path from "node:path";

const root = path.dirname(fileURLToPath(import.meta.url));
const outdir = path.resolve(process.argv[2] ?? path.join(root, "dist"));
await mkdir(outdir, { recursive: true });
await build({
  absWorkingDir: root,
  entryPoints: { app: "src/main.tsx" },
  outdir,
  bundle: true,
  splitting: true,
  format: "esm",
  target: "safari18",
  minify: true,
  sourcemap: false,
  define: { "process.env.NODE_ENV": '"production"' },
  loader: { ".svg": "dataurl", ".woff2": "file", ".woff": "file", ".ttf": "file" },
  chunkNames: "chunks/[name]-[hash]",
  assetNames: "assets/[name]-[hash]",
  legalComments: "linked",
});
execFileSync(process.execPath, [
  path.join(root, "node_modules/@tailwindcss/cli/dist/index.mjs"),
  "-i", path.join(root, "src/styles.css"), "-o", path.join(outdir, "styles.css"), "--minify",
], { cwd: root, stdio: "inherit" });
await writeFile(path.join(outdir, "index.html"), await readFile(path.join(root, "index.html")));
console.log(`Bundled Quick Chat → ${outdir}`);
