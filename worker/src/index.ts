import { getAgentByName } from "agents";
import PostalMime from "postal-mime";
import { home, privacy, terms } from "./pages";
import { handleRehab } from "./rehab";
import { handleApp } from "./dash";
import { icon } from "./icons";

export { AgentCoach } from "./agent";

/**
 * Public entry point. Only these routes exist; the agent is never exposed directly
 * (no /agents/* routing, no WebSocket or RPC access from outside).
 */
export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const { pathname } = new URL(request.url);

    if (request.method === "GET") {
      if (pathname === "/") return home();
      if (pathname === "/privacy") return privacy(env.COACH_FROM);
      if (pathname === "/terms") return terms(env.COACH_FROM);
      if (pathname === "/health") return Response.json({ ok: true });
      // Home-screen icons: public (Access bypass "/icons"), since phones fetch them without the sign-in.
      if (pathname.startsWith("/icons/")) return icon(pathname.slice(7));
      if (pathname === "/robots.txt") return new Response("User-agent: *\nDisallow: /\n");
    }

    // Data dashboard (Access token checked again inside, read-only database role).
    const app = await handleApp(request, env);
    if (app) return app;

    // Injury tracker (signed link): page, manifest and its small API.
    const rehab = await handleRehab(request, env);
    if (rehab) return rehab;

    if (
      pathname.startsWith("/oauth/") || pathname.startsWith("/admin/") || pathname === "/webhooks/hevy" ||
      pathname === "/jobs/poke" || pathname === "/plan"
    ) {
      const coach = await getAgentByName(env.COACH, "main");
      return coach.fetch(request);
    }

    return new Response("Not found", { status: 404 });
  },

  /** Mail to coach@: replies to the Sunday email are handled; everything else goes to the athlete's inbox. */
  async email(message: ForwardableEmailMessage, env: Env): Promise<void> {
    let handled = false;
    try {
      const raw = await new Response(message.raw).arrayBuffer();
      const parsed = await PostalMime.parse(raw);
      const coach = await getAgentByName(env.COACH, "main");
      handled = await coach.inboundEmail({
        from: parsed.from?.address ?? message.from,
        subject: parsed.subject ?? "",
        text: parsed.text ?? "",
      });
    } catch (e) {
      console.error("inbound email failed", e);
    }
    if (!handled) await message.forward(env.ALERT_TO);
  },
} satisfies ExportedHandler<Env>;
