// Serwer Stackie (Cloudflare Worker). Na razie jedno zadanie: raporty błędów z apki.
//
// POST /report: apka wysyła opis techniczny awarii (z MetricKit) albo zgłoszenie użytkownika,
// bez treści karteczek. Serwer zakłada zgłoszenie w prywatnym repozytorium na GitHubie.
// Ta sama awaria u wielu osób = jedno zgłoszenie z kolejnymi wpisami; zamknięte (naprawione)
// zgłoszenie otwiera się samo, gdy awaria wraca. Na wzór serwera Suflera (Serwer/src/crash.ts).

interface Env {
  /** Klucz GitHub z prawem tylko do zgłoszeń (issues) w repozytorium raportów. */
  GITHUB_TOKEN?: string;
  /** Repozytorium na zgłoszenia, np. "woreczko/stackie-bledy". */
  REPORT_REPO?: string;
  REPORTS?: KVNamespace;
}

interface Report {
  /** "awaria": apka się wyłączyła; "błąd": użytkownik zgłasza, że coś nie działa; "sugestia": pomysł, co dodać albo poprawić. */
  kind?: string;
  /** Krótki opis, np. "EXC_BREAKPOINT w Store.save". */
  title?: string;
  /** Po czym rozpoznać tę samą awarię (typ wyjątku + miejsca w kodzie Stackie). */
  signature?: string;
  /** Szczegóły techniczne (ślad z MetricKit). */
  details?: string;
  /** Słowa użytkownika (przy zgłoszeniu ręcznym albo dopisane do awarii). */
  note?: string;
  version?: string;
  /** Adres do odpowiedzi, jeśli użytkownik go podał (tylko przy sugestii i zgłoszeniu ręcznym). */
  contact?: string;
  /** "macOS 27.1", "iOS 27.2", "watchOS 27.0". */
  system?: string;
  model?: string;
}

const MAX_DETAILS = 20_000;
const MAX_NOTE = 2_000;
/** Najwyżej tyle raportów dziennie z jednego adresu: zabezpieczenie przed zalaniem zgłoszeniami. */
const PER_ADDRESS_DAILY = 20;

function reply(status: number, body: object): Response {
  return new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json" } });
}

function clip(text: unknown, max: number): string {
  return String(text ?? "").trim().slice(0, max);
}

async function hash(text: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text));
  return [...new Uint8Array(digest)].slice(0, 8).map((b) => b.toString(16).padStart(2, "0")).join("");
}

async function github(env: Env, path: string, method: string, body?: object): Promise<any> {
  const response = await fetch(`https://api.github.com/repos/${env.REPORT_REPO}${path}`, {
    method,
    headers: {
      authorization: `Bearer ${env.GITHUB_TOKEN?.trim()}`,
      accept: "application/vnd.github+json",
      "user-agent": "stackie-serwer",
      "content-type": "application/json",
    },
    body: body ? JSON.stringify(body) : undefined,
  });
  if (!response.ok) throw new Error(`GitHub ${response.status}: ${(await response.text()).slice(0, 200)}`);
  return response.json();
}

async function handleReport(request: Request, env: Env): Promise<Response> {
  if (!env.GITHUB_TOKEN || !env.REPORT_REPO) return reply(503, { error: "reports_disabled" });

  let report: Report;
  try {
    report = (await request.json()) as Report;
  } catch {
    return reply(400, { error: "bad_json" });
  }
  const kind = report.kind === "błąd" || report.kind === "sugestia" ? report.kind : "awaria";
  const details = clip(report.details, MAX_DETAILS);
  const note = clip(report.note, MAX_NOTE);
  // awaria musi mieć ślad, zgłoszenie ręczne musi mieć opis
  if (kind === "awaria" ? !details : !note) return reply(400, { error: "empty" });

  if (env.REPORTS) {
    const address = request.headers.get("cf-connecting-ip") ?? "unknown";
    const key = `ip:${new Date().toISOString().slice(0, 10)}:${address}`;
    const count = Number((await env.REPORTS.get(key)) ?? "0");
    if (count >= PER_ADDRESS_DAILY) return reply(429, { error: "too_many" });
    await env.REPORTS.put(key, String(count + 1), { expirationTtl: 2 * 24 * 3600 });
  }

  const version = clip(report.version, 40) || "?";
  const title = clip(report.title, 120) || (kind === "awaria" ? "Awaria Stackie" : note.split("\n")[0].slice(0, 80));
  const entry = [
    `**Wersja:** ${version} · **System:** ${clip(report.system, 60) || "?"} · **Urządzenie:** ${clip(report.model, 60) || "?"}`,
    note ? `\n**Użytkownik pisze:**\n\n> ${note.replace(/\n/g, "\n> ")}` : "",
    clip(report.contact, 120) ? `\n**Odpowiedź na:** ${clip(report.contact, 120)}` : "",
    details ? "\n<details><summary>Szczegóły techniczne</summary>\n\n```\n" + details.replace(/```/g, "'''") + "\n```\n</details>" : "",
  ].join("\n");

  try {
    // zgłoszenia ręczne są zawsze osobne; awarie łączą się po podpisie
    if (kind === "awaria") {
      const signature = await hash(clip(report.signature, 2_000) || title);
      const known = env.REPORTS ? await env.REPORTS.get(`issue:${signature}`) : null;
      if (known) {
        const number = Number(known);
        const issue = await github(env, `/issues/${number}`, "GET");
        if (issue.state === "closed") {
          await github(env, `/issues/${number}`, "PATCH", { state: "open" });
          await github(env, `/issues/${number}/comments`, "POST", {
            body: `⚠️ **Wraca mimo zamknięcia zgłoszenia** (wersja ${version}).\n\n${entry}`,
          });
        } else {
          await github(env, `/issues/${number}/comments`, "POST", { body: `Kolejne wystąpienie.\n\n${entry}` });
        }
        return reply(200, { ok: true, issue: number, repeated: true });
      }
      const issue = await github(env, "/issues", "POST", {
        title: `[awaria] ${title}`,
        body: `Raport wysłany ze Stackie (podpis \`${signature}\`).\n\n${entry}`,
        labels: ["awaria"],
      });
      if (env.REPORTS) await env.REPORTS.put(`issue:${signature}`, String(issue.number));
      return reply(200, { ok: true, issue: issue.number });
    }
    const issue = await github(env, "/issues", "POST", {
      title: `[${kind}] ${title}`,
      body: `${kind === "sugestia" ? "Sugestia wysłana" : "Zgłoszenie wysłane"} ze Stackie.\n\n${entry}`,
      labels: [kind],
    });
    return reply(200, { ok: true, issue: issue.number });
  } catch (error) {
    console.error("Raport:", error);
    return reply(502, { error: "github_failed" });
  }
}

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const url = new URL(request.url);
    if (request.method === "POST" && url.pathname === "/report") return handleReport(request, env);
    if (url.pathname === "/") return new Response("Stackie\n");
    return reply(404, { error: "not_found" });
  },
};
