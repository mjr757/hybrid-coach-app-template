// Secrets are not in wrangler.jsonc, so `wrangler types` doesn't know them. Declare them here.
interface HybridCoachSecrets {
  SUPABASE_SECRET_KEY: string;
  OURA_CLIENT_SECRET: string;
  GARMIN_API_KEY: string;
  HEVY_API_KEY: string;
  /** Hevy sends this in the Authorization header of webhook calls. Webhooks answer 503 until set. */
  HEVY_WEBHOOK_TOKEN?: string;
  /** The athlete's verified inbox (Email Routing destination). Kept out of git. */
  ALERT_TO: string;
  /** Signs the Approve links in the Sunday email. */
  APPROVE_LINK_SECRET: string;
  /** Optional until set; admin routes answer 503 without it. */
  ADMIN_TOKEN?: string;
  /** Cloudflare API token (Access: Apps and Policies Edit, Access: Organizations, Identity Providers, and Groups Edit, Access: Audit Logs Read). Sunday sign-out and
   *  the intruder alert do nothing until it is set. */
  CF_ACCESS_API_TOKEN?: string;
  /** The one Google account allowed through Access, if it differs from ALERT_TO. Kept out of git. */
  ACCESS_ALLOWED_EMAIL?: string;
  /** Token for the dashboard's read-only database role (coach_dash), made with scripts/new-dash-key.mjs.
   *  /app/api answers 503 until it is set. Never the secret key. */
  SUPABASE_DASH_JWT?: string;
}

interface Env extends HybridCoachSecrets {}
declare namespace Cloudflare {
  interface Env extends HybridCoachSecrets {}
}

// HTML files bundled as text (wrangler rule "Text" for **/*.html).
declare module "*.html" {
  const text: string;
  export default text;
}

// Font files bundled as binary (wrangler rule "Data" for **/*.woff2).
declare module "*.woff2" {
  const data: ArrayBuffer;
  export default data;
}

// Home-screen icons bundled as binary (wrangler rule "Data" for **/*.png); built by scripts/build-icons.mjs.
declare module "*.png" {
  const data: ArrayBuffer;
  export default data;
}
