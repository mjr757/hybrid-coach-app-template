import APPLE from "./icons/apple-touch-icon.png";
import I192 from "./icons/icon-192.png";
import I512 from "./icons/icon-512.png";
import MASK from "./icons/icon-maskable-512.png";

// The Hub's home-screen icons. Public on purpose: iPhone's "Add to Home Screen" and the manifest's icon fetch go out
// without the Access sign-in, so /icons is a bypass path in Cloudflare Access ("Public paths"). Only these four
// fixed images are served; nothing else lives under /icons.
const ICONS: Record<string, ArrayBuffer> = {
  "apple-touch-icon.png": APPLE,
  "icon-192.png": I192,
  "icon-512.png": I512,
  "icon-maskable-512.png": MASK,
};

export function icon(name: string): Response {
  const data = ICONS[name];
  if (!data) return new Response("Not found", { status: 404 });
  return new Response(data, {
    headers: {
      "content-type": "image/png",
      "cache-control": "public, max-age=86400",
      "x-content-type-options": "nosniff",
      "x-robots-tag": "noindex, nofollow",
    },
  });
}
