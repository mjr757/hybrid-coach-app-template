// Small public pages. Colors and type follow the starter theme (coach/design_system/tokens.json).
const STYLE = `
:root{--page:#f6f7f9;--surface:#fff;--ink:#111827;--ink-body:#374151;--ink-muted:#5b6472;--line:#dfe3e8;--on-accent:#fff;--accent:#2563eb;--accent-strong:#1d4ed8}
@media (prefers-color-scheme:dark){:root{--page:#0f1318;--surface:#181d24;--ink:#f3f5f8;--ink-body:#d5dae1;--ink-muted:#9aa5b3;--line:#374151;--on-accent:#0f1318;--accent-strong:#8fb4ff}}
*{box-sizing:border-box}
body{margin:0;background:var(--page);color:var(--ink-body);font:15px/22px Inter,system-ui,"Segoe UI",Helvetica,Arial,sans-serif}
header{background:var(--surface);color:var(--ink);padding:12px 16px;border-bottom:1px solid var(--line)}
header b{font:600 14px/18px Inter,system-ui,"Segoe UI",Helvetica,Arial,sans-serif;}
main{max-width:680px;margin:0 auto;padding:16px}
section{background:var(--surface);border:1px solid var(--line);padding:16px;margin-bottom:16px;border-radius:12px}
h1{margin:0 0 8px;color:var(--ink);font:600 24px/30px Inter,system-ui,"Segoe UI",Helvetica,Arial,sans-serif;}
h2{margin:24px 0 8px;color:var(--ink);font:600 14px/18px Inter,system-ui,"Segoe UI",Helvetica,Arial,sans-serif;}
.kicker{color:var(--ink-muted);font:400 12px/16px Inter,system-ui,"Segoe UI",Helvetica,Arial,sans-serif;}
a{color:var(--accent-strong)}
nav{font-size:13px;color:var(--ink-muted)}
form{margin:12px 0 0;display:flex;flex-direction:column;gap:8px}
label{color:var(--ink-muted);font:400 12px/16px Inter,system-ui,"Segoe UI",Helvetica,Arial,sans-serif;}
textarea{font:inherit;color:var(--ink);background:var(--surface);border:1px solid #7d8794;border-radius:8px;padding:10px 12px;min-height:44px;width:100%}
.btn,.btn2{min-height:48px;padding:0 16px;font:600 15px Inter,system-ui,"Segoe UI",Helvetica,Arial,sans-serif;border-radius:8px;cursor:pointer}
.btn{background:var(--accent-strong);color:var(--on-accent);border:0}
.btn2{background:var(--surface);color:var(--ink);border:1px solid #7d8794}
.btn:focus-visible,.btn2:focus-visible,textarea:focus-visible{outline:2px solid var(--accent-strong);outline-offset:2px}`;

export function page(title: string, body: string, status = 200, allowForm = false): Response {
  const html = `<!doctype html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="robots" content="noindex,nofollow">
<title>${title} · Hybrid Coach</title><style>${STYLE}</style></head>
<body><header><b>Hybrid Coach</b></header><main><section>${body}</section>
<nav><a href="/">Home</a> · <a href="/privacy">Privacy</a> · <a href="/terms">Terms</a></nav></main></body></html>`;
  return new Response(html, {
    status,
    headers: {
      "Content-Type": "text/html; charset=utf-8",
      "X-Robots-Tag": "noindex, nofollow",
      "Content-Security-Policy": `default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action ${allowForm ? "'self'" : "'none'"}; frame-ancestors 'none'`,
      "Cache-Control": "no-store",
      "Referrer-Policy": "no-referrer",
    },
  });
}

const UPDATED = "November 16, 2026";

export function home(): Response {
  return page("Home", `<div class="kicker">Personal use only</div><h1>Hybrid Coach</h1>
<p>A private coaching service for one athlete. It connects that athlete's own fitness accounts (Oura, Hevy, Garmin) to plan and adjust their training.</p>
<p>It is not offered to the public and has no sign-up.</p>`);
}

export function privacy(contact: string): Response {
  return page("Privacy", `<div class="kicker">Updated ${UPDATED}</div><h1>Privacy policy</h1>
<p>Hybrid Coach is a personal, non-commercial service used by a single person, the owner of this site, to coach their own training.</p>
<h2>What data it uses</h2>
<p>Only data from the owner's own accounts that the owner explicitly connects: sleep, readiness, heart rate, activity and related health data from Oura; logged workouts from Hevy; activities and heart rate from Garmin.</p>
<h2>How it is used</h2>
<p>To plan and adjust the owner's training and to show the owner trends in their own data. Analysis may use an AI model (Anthropic's Claude) acting for the owner. The data is not used to train AI models.</p>
<h2>Where it is stored</h2>
<p>In a private database (Supabase) and on Cloudflare's servers, protected by access controls. Access tokens are stored encrypted at rest by the hosting providers.</p>
<h2>Sharing</h2>
<p>The data is never sold, shared, or shown to anyone other than the owner.</p>
<h2>Removal</h2>
<p>Access can be revoked at any time in the connected service (for example, in the Oura account's app permissions). The owner can delete all stored data at any time.</p>
<h2>Contact</h2>
<p>${contact}</p>`);
}

export function terms(contact: string): Response {
  return page("Terms", `<div class="kicker">Updated ${UPDATED}</div><h1>Terms of service</h1>
<p>Hybrid Coach is a private tool for its owner's personal use. It is not available to other users and is provided as is, without warranty.</p>
<p>Training suggestions are not medical advice. The owner is responsible for their own training decisions.</p>
<p>Connected services (Oura, Hevy, Garmin) are used under their own terms.</p>
<h2>Contact</h2>
<p>${contact}</p>`);
}
