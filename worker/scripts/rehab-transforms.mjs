// Shared by the rehab preview and the production page: turns the claude.ai tracker page
// (coach/injuries/tracker_page.html) into a page with YouTube players on every drill.
export function withPlayers(src) {
  let page = src;
  const sub = (a, b) => { if (!page.includes(a)) throw new Error("not found: " + a.slice(0, 70)); page = page.replace(a, b); };
  sub("function links(v){", "function links(v){return player(v)}function linksOld(v){");
  sub("function drillRow(id){", `function ytId(u){var m=/[?&]v=([A-Za-z0-9_-]{11})/.exec(u||"");return m?m[1]:null}
function player(v){var id=ytId(v.url),b=ytId(v.backup);
  if(!id)return '<span class="rt">No video: follow the cue</span>';
  return '<div class="yt" data-yt="'+id+'"><button type="button" class="ytp" data-play="'+id+'" aria-label="Play video: '+esc(v.name)+'"><img src="https://i.ytimg.com/vi/'+id+'/hqdefault.jpg" alt="" loading="lazy" onerror="this.remove()"><span class="pl">Play</span></button></div>'
   +'<div class="links">'+(b?'<button type="button" class="lk ytb" data-play="'+b+'">Other video</button>':'')
   +'<a class="lk" href="https://www.youtube.com/watch?v='+id+'" target="_blank" rel="noopener">YouTube ›</a><span class="rt '+rating(v.id)+'">'+ratingLabel(rating(v.id))+'</span></div>'}
function drillRow(id){`);
  page = page.split("'<div class=\"links\">'+links(v)+'</div>'").join("links(v)");
  sub("view.addEventListener(\"click\",function(e){var t=e.target.closest(\"button\");if(!t)return;",
`view.addEventListener("click",function(e){var t=e.target.closest("button");if(!t)return;
  if(t.dataset.play){var row=t.closest(".row")||t.parentNode,box=row.querySelector(".yt");if(box){box.innerHTML='<iframe src="https://www.youtube-nocookie.com/embed/'+t.dataset.play+'?autoplay=1&playsinline=1&rel=0&modestbranding=1" title="Exercise video" allow="autoplay; encrypted-media; picture-in-picture; fullscreen" allowfullscreen referrerpolicy="strict-origin-when-cross-origin"></iframe>'}return}`);
  sub("</style>", `.yt{position:relative;width:100%;aspect-ratio:16/9;background:#1f2937;margin-top:8px;max-width:100%}
.yt iframe{position:absolute;inset:0;width:100%;height:100%;border:0}
.ytp{position:absolute;inset:0;width:100%;height:100%;padding:0;border:0;background:#1f2937;cursor:pointer}
.ytp img{width:100%;height:100%;object-fit:cover;display:block;opacity:.85}
.ytp .pl{position:absolute;left:8px;bottom:8px;border-radius:8px;background:var(--accent-strong);color:var(--on-accent);font-weight:600;font-size:15px;padding:10px 16px;min-height:44px;box-sizing:border-box;display:flex;align-items:center}
.ytp:focus-visible{outline:2px solid var(--focus);outline-offset:2px}
.ytb{cursor:pointer}
</style>`);
  return { page, sub: (a, b) => { if (!page.includes(a)) throw new Error("not found: " + a.slice(0, 70)); page = page.replace(a, b); return page; }, get: () => page };
}

/** Wrap page content in a full document (the claude.ai host adds this skeleton itself). */
export function documentFor(page, extraHead = "") {
  return `<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover"><meta name="robots" content="noindex">${extraHead}<style>:root{box-sizing:border-box;padding-top:env(safe-area-inset-top,0px);padding-bottom:env(safe-area-inset-bottom,0px)}body{margin:0}img{max-width:100%}[hidden]{display:none!important}</style></head><body>
${page}
</body></html>
`;
}
