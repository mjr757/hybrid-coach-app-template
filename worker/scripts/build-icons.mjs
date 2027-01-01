// Builds the Hub's home-screen icons (PNG) from one logo file.
//   node scripts/build-icons.mjs [logo.svg|logo.png]   (default: src/icons/logo.svg, a placeholder)
// Writes src/icons/: apple-touch-icon.png (180, iPhone), icon-192.png and icon-512.png (Android / manifest),
// icon-maskable-512.png (logo shrunk into the middle 80% so Android's round crop never cuts it).
// iPhone draws its own rounded corners and shows transparency as black, so every icon gets a solid background.
// Needs Playwright with Chromium (installed globally in Claude's cloud sessions: run with
//   NODE_PATH=$(npm root -g) node scripts/build-icons.mjs). Then deploy.
import { createRequire } from "node:module";
const { chromium } = createRequire(import.meta.url)("playwright"); // global install in cloud sessions
import { readFileSync, writeFileSync } from "node:fs";
import { extname, resolve } from "node:path";

const src = resolve(process.argv[2] ?? "src/icons/logo.svg");
const bg = process.env.ICON_BG ?? "#2563eb";
const ext = extname(src).toLowerCase();
const mime = { ".svg": "image/svg+xml", ".png": "image/png", ".jpg": "image/jpeg", ".jpeg": "image/jpeg", ".webp": "image/webp" }[ext];
if (!mime) throw new Error(`unsupported logo type ${ext}`);
const dataUrl = `data:${mime};base64,${readFileSync(src).toString("base64")}`;

const out = [
  ["src/icons/apple-touch-icon.png", 180, 1],
  ["src/icons/icon-192.png", 192, 1],
  ["src/icons/icon-512.png", 512, 1],
  ["src/icons/icon-maskable-512.png", 512, 0.8],
];

const browser = await chromium.launch();
const page = await browser.newPage({ deviceScaleFactor: 1 });
for (const [file, size, scale] of out) {
  await page.setViewportSize({ width: size, height: size });
  const inner = Math.round(size * scale);
  await page.setContent(
    `<html><body style="margin:0;width:${size}px;height:${size}px;background:${bg};display:grid;place-items:center">` +
      `<img id="l" src="${dataUrl}" style="width:${inner}px;height:${inner}px;object-fit:contain"></body></html>`,
  );
  await page.waitForFunction(() => document.getElementById("l").complete);
  writeFileSync(file, await page.screenshot({ omitBackground: false }));
  console.log(`${file} ${size}x${size}`);
}
await browser.close();
