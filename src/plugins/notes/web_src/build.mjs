import { build } from "esbuild";
import { readFileSync } from "node:fs";
import { gzipSync } from "node:zlib";
import { fileURLToPath } from "node:url";
import { dirname, resolve } from "node:path";

const here = dirname(fileURLToPath(import.meta.url));
const outfile = resolve(here, "../web_assets/editor.js");

await build({
  entryPoints: [resolve(here, "src/index.js")],
  outfile,
  bundle: true,
  minify: true,
  format: "iife",
  platform: "browser",
  target: ["safari16"],
  legalComments: "none",
  charset: "utf8",
  define: {
    "process.env.NODE_ENV": '"production"'
  }
});

const raw = readFileSync(outfile);
const gz = gzipSync(raw, { level: 9 });
console.log(
  `Built ../web_assets/editor.js: ${raw.length} bytes (${(raw.length / 1024).toFixed(1)} KB) raw, ` +
  `${gz.length} bytes (${(gz.length / 1024).toFixed(1)} KB) gzip`
);
