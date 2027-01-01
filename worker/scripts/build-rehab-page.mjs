// Builds src/rehab_page.html, the production injury tracker served at /rehab.
// Source: coach/injuries/tracker_page.html (built, with its data). Check-ins, reports and
// ratings go to /rehab/api/entry.
//   node scripts/build-rehab-page.mjs [path to the coach folder]   then deploy
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { documentFor, withPlayers } from "./rehab-transforms.mjs";
const plan = process.argv[2] ?? "../coach";
// The built page keeps the current tracker_data.json as its default content; the Worker swaps in
// Supabase rehab_content (key "tracker") when that row exists, so later content changes need no deploy.
const src = readFileSync(join(plan, "injuries/tracker_page.html"), "utf8");
const t = withPlayers(src);
// Storage: the Worker API stands in for the claude.ai page database (same calls the page already makes).
t.sub("var ONSITE=false;", "var ONSITE=true;");
t.sub("var DATA=", `var SIG=(new URLSearchParams(location.search)).get("s")||"",API="/rehab/api/",STATE=null;
function state(){if(!STATE)STATE=fetch(API+"state?s="+encodeURIComponent(SIG),{cache:"no-store"}).then(function(r){if(!r.ok)throw new Error("state "+r.status);return r.json()});return STATE}
var claude={use:async function(n){if(n!=="db")return null;return {
  doc:function(p){return {set:async function(d){var r=await fetch(API+"entry?s="+encodeURIComponent(SIG),{method:"POST",headers:{"content-type":"application/json"},body:JSON.stringify(d)});if(!r.ok)throw new Error("save "+r.status);STATE=null},
    get:async function(){return {exists:false,data:function(){}}}}},
  collection:function(c){return {get:async function(){var s=await state();return {docs:(s[c]||[]).map(function(v){return {id:"",data:function(){return v}}})}}}}}}};
var DATA=`);
t.sub("if(!mcp){if(st&&data.kind!==\"report\")st.textContent=\"✓ Saved. Claude copies it to your training database in your next session.\";return}",
  "if(!mcp){if(st&&data.kind!==\"report\")st.textContent=\"✓ Saved to your training database\";return}");
t.sub("<title>Injury Tracker</title>", "<title>Injury Tracker</title><link rel=\"manifest\" href=\"/rehab/manifest.webmanifest\"><meta name=\"theme-color\" content=\"#ffffff\"><meta name=\"apple-mobile-web-app-capable\" content=\"yes\"><meta name=\"apple-mobile-web-app-title\" content=\"Rehab\">");
const html = documentFor(t.get());
if ((html.match(/\/\*DATA_START\*\//g) ?? []).length !== 1) throw new Error("expected one DATA block");
writeFileSync("src/rehab_page.html", html);
console.log(`src/rehab_page.html: ${html.length} bytes`);
