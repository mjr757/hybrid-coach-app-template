/**
 * Outbound email through the Email Routing send_email binding. It only delivers to
 * verified destination addresses (the athlete's inbox), which is all this system needs.
 */
export type Mail = {
  to: string;
  subject: string;
  text: string;
  html: string;
  replyTo?: string;
  inReplyTo?: string;
};

function encodeHeader(s: string): string {
  // RFC 2047 for non-ASCII subjects (·, –, curly quotes).
  return /^[\x20-\x7e]*$/.test(s) ? s : `=?UTF-8?B?${btoa(String.fromCharCode(...new TextEncoder().encode(s)))}?=`;
}

function b64Lines(s: string): string {
  const bytes = new TextEncoder().encode(s);
  let bin = "";
  for (let i = 0; i < bytes.length; i += 0x8000) bin += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  return btoa(bin).replace(/.{1,76}/g, "$&\r\n").trimEnd();
}

export function buildMime(from: string, fromName: string, m: Mail): { raw: string; messageId: string } {
  const domain = from.split("@")[1] ?? "localhost";
  const messageId = `<${crypto.randomUUID()}@${domain}>`;
  const boundary = `hc-${crypto.randomUUID()}`;
  const headers = [
    `From: ${encodeHeader(fromName)} <${from}>`,
    `To: <${m.to}>`,
    `Subject: ${encodeHeader(m.subject)}`,
    `Date: ${new Date().toUTCString()}`,
    `Message-ID: ${messageId}`,
    ...(m.replyTo ? [`Reply-To: <${m.replyTo}>`] : []),
    ...(m.inReplyTo ? [`In-Reply-To: ${m.inReplyTo}`, `References: ${m.inReplyTo}`] : []),
    "MIME-Version: 1.0",
    `Content-Type: multipart/alternative; boundary="${boundary}"`,
  ];
  const raw = [
    ...headers, "",
    `--${boundary}`, "Content-Type: text/plain; charset=utf-8", "Content-Transfer-Encoding: base64", "", b64Lines(m.text),
    `--${boundary}`, "Content-Type: text/html; charset=utf-8", "Content-Transfer-Encoding: base64", "", b64Lines(m.html),
    `--${boundary}--`, "",
  ].join("\r\n");
  return { raw, messageId };
}

export async function sendMail(env: Env, m: Mail): Promise<string> {
  const { raw, messageId } = buildMime(env.COACH_FROM, "Hybrid Coach", m);
  // Loaded here so the rendering helpers in this file also run outside Workers (local tests).
  const { EmailMessage } = await import("cloudflare:email");
  await env.EMAIL.send(new EmailMessage(env.COACH_FROM, m.to, raw));
  return messageId;
}

export function esc(s: string): string {
  return s.replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" })[c]!);
}

/** Small Markdown subset for the review text: headings, bullets, numbered lists, bold, italics, paragraphs. */
export function mdToHtml(md: string): string {
  const inline = (s: string) => esc(s).replace(/\*\*(.+?)\*\*/g, "<strong>$1</strong>").replace(/(^|[^*])\*([^*]+)\*/g, "$1<em>$2</em>").replace(/_([^_]+)_/g, "<em>$1</em>");
  const out: string[] = [];
  let list: "ul" | "ol" | null = null;
  const close = () => { if (list) { out.push(`</${list}>`); list = null; } };
  for (const line of md.replace(/\r/g, "").split("\n")) {
    const h = line.match(/^#{1,6}\s+(.*)$/);
    const ul = line.match(/^\s*[-*]\s+(.*)$/);
    const ol = line.match(/^\s*\d+[.)]\s+(.*)$/);
    if (h) { close(); out.push(`<p style="${S.h3}">${inline(h[1]!)}</p>`); }
    else if (ul) { if (list !== "ul") { close(); out.push(`<ul style="${S.list}">`); list = "ul"; } out.push(`<li style="${S.li}">${inline(ul[1]!)}</li>`); }
    else if (ol) { if (list !== "ol") { close(); out.push(`<ol style="${S.list}">`); list = "ol"; } out.push(`<li style="${S.li}">${inline(ol[1]!)}</li>`); }
    else if (!line.trim()) close();
    else { close(); out.push(`<p style="${S.p}">${inline(line)}</p>`); }
  }
  close();
  return out.join("\n");
}

/** Inline styles from the starter theme (email clients ignore <style> blocks). */
export const S = {
  body: "margin:0;padding:0;background:#f6f7f9;",
  wrap: "max-width:600px;margin:0 auto;background:#ffffff;border:1px solid #dfe3e8;",
  bar: "background:#ffffff;color:#111827;padding:14px 20px;font:600 14px Inter,'Segoe UI',Helvetica,Arial,sans-serif;border-bottom:1px solid #dfe3e8;",
  pad: "padding:20px;",
  kicker: "margin:0 0 4px;font:400 12px Inter,'Segoe UI',Helvetica,Arial,sans-serif;color:#5b6472;",
  title: "margin:0 0 16px;font:600 24px/1.2 Inter,'Segoe UI',Helvetica,Arial,sans-serif;color:#111827;",
  h3: "margin:20px 0 6px;font:600 14px Inter,'Segoe UI',Helvetica,Arial,sans-serif;color:#111827;",
  p: "margin:0 0 10px;font:15px/1.5 Inter,'Segoe UI',Helvetica,Arial,sans-serif;color:#374151;",
  list: "margin:0 0 10px;padding-left:20px;",
  li: "margin:0 0 6px;font:15px/1.5 Inter,'Segoe UI',Helvetica,Arial,sans-serif;color:#374151;",
  row: "padding:10px 0;border-top:1px solid #dfe3e8;font:15px/1.4 Inter,'Segoe UI',Helvetica,Arial,sans-serif;color:#111827;",
  muted: "font:13px/1.4 Inter,'Segoe UI',Helvetica,Arial,sans-serif;color:#5b6472;",
  btn: "display:inline-block;margin:0 8px 8px 0;border-radius:8px;padding:13px 18px;background:#1d4ed8;color:#ffffff;text-decoration:none;font:600 15px Inter,'Segoe UI',Helvetica,Arial,sans-serif;",
  btn2: "display:inline-block;margin:0 8px 8px 0;border-radius:8px;padding:12px 17px;border:1px solid #7d8794;color:#111827;text-decoration:none;font:600 15px Inter,'Segoe UI',Helvetica,Arial,sans-serif;",
  note: "margin:16px 0 0;padding:10px 12px;background:#fdf0c8;color:#5c4300;border-radius:8px;font:13px/1.4 Inter,'Segoe UI',Helvetica,Arial,sans-serif;",
  foot: "padding:14px 20px;border-top:1px solid #dfe3e8;font:12px/1.4 Inter,'Segoe UI',Helvetica,Arial,sans-serif;color:#5b6472;",
};

export function shell(inner: string, footer: string): string {
  return `<!doctype html><html><body style="${S.body}"><div style="${S.wrap}"><div style="${S.bar}">Hybrid Coach</div><div style="${S.pad}">${inner}</div><div style="${S.foot}">${footer}</div></div></body></html>`;
}
