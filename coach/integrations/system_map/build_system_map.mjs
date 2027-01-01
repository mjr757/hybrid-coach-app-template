// Builds integrations/system_map_page.html from the page template and the static map.
// The map stays a single source (system_map.svg); the page restyles it with theme tokens.
//   node integrations/build_system_map.mjs
import { readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const svg = readFileSync(join(here, "system_map.svg"), "utf8")
  .replace(/<style>[\s\S]*?<\/style>/, "")               // the page styles it with theme tokens
  .replace(/<svg\b[^>]*>/, (tag) => tag.replace(/\s(width|height)="[^"]*"/g, "")) // scale to the frame (outer tag only; shapes keep their sizes)
  .replace("<svg ", '<svg class="map" ')
  .replace(/id="sm-(title|desc)"/g, 'id="pg-$1"')
  .replace(/aria-labelledby="sm-title sm-desc"/, 'aria-labelledby="pg-title pg-desc"');
const page = readFileSync(join(here, "system_map_page.src.html"), "utf8").replace("<!--SVG-->", svg);
writeFileSync(join(here, "system_map_page.html"), page);
console.log(`system_map_page.html: ${page.length} bytes`);

// Standalone download: the same page as a complete HTML file that opens in any browser, offline included
// (fonts fall back to system fonts without internet; tapping and the Timeline tab still work).
const standalone = `<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<style>:root{box-sizing:border-box;padding-top:env(safe-area-inset-top,0px);padding-bottom:env(safe-area-inset-bottom,0px)}body{margin:0}[hidden]{display:none!important}</style>
</head><body>
${page}
</body></html>
`;
writeFileSync(join(here, "hybrid_coach_system_map.html"), standalone);
console.log(`hybrid_coach_system_map.html: ${standalone.length} bytes`);
