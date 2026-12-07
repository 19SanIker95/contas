// calendario-ics: devolve o Calendário familiar em formato iCalendar (.ics), para subscrever
// no Google Calendar ou no Calendário do iPhone. Acesso por link privado: ?t=<token>
// (tabela calendario_ics). Não usa sessão: o token é a única credencial, por isso
// o link pode ser regenerado na app e o antigo deixa de funcionar.
import { createClient } from "npm:@supabase/supabase-js@2";

const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
  auth: { persistSession: false },
});

const EMOJI: Record<string, string> = {
  consulta: "🩺", atividade: "⚽", aniversario: "🎂", escola: "🏫", reuniao: "👥", ferias: "🏖️", outro: "📌",
};

const esc = (s: string) =>
  String(s ?? "").replace(/\\/g, "\\\\").replace(/;/g, "\\;").replace(/,/g, "\\,").replace(/\r?\n/g, "\\n");

// Dobra linhas com mais de 75 octetos (RFC 5545), sem partir caracteres UTF-8.
function fold(line: string): string {
  const enc = new TextEncoder();
  if (enc.encode(line).length <= 75) return line;
  const out: string[] = [];
  let cur = "", n = 0;
  for (const ch of line) {
    const b = enc.encode(ch).length;
    if (n + b > (out.length ? 74 : 75)) { out.push(cur); cur = ""; n = 0; }
    cur += ch; n += b;
  }
  out.push(cur);
  return out.join("\r\n ");
}

const d8 = (iso: string) => iso.replaceAll("-", "");
function addDays(iso: string, n: number): string {
  const [y, m, d] = iso.split("-").map(Number);
  const x = new Date(Date.UTC(y, m - 1, d + n));
  return x.toISOString().slice(0, 10);
}
function stamp(): string {
  return new Date().toISOString().replace(/[-:]/g, "").replace(/\.\d{3}/, "");
}

// Regra de repetição igual à da app: nos meses mais curtos, o dia passa para o último dia do mês.
function rrule(rep: string, iso: string): string | null {
  const [, m, d] = iso.split("-").map(Number);
  if (rep === "semanal") return "FREQ=WEEKLY";
  if (rep === "mensal") {
    if (d <= 28) return "FREQ=MONTHLY";
    const dias = Array.from({ length: d - 27 }, (_, i) => 28 + i).join(",");
    return `FREQ=MONTHLY;BYMONTHDAY=${dias};BYSETPOS=-1`;
  }
  if (rep === "anual") {
    if (m === 2 && d === 29) return "FREQ=YEARLY;BYMONTH=2;BYMONTHDAY=28,29;BYSETPOS=-1";
    return "FREQ=YEARLY";
  }
  return null;
}

const VTZ = [
  "BEGIN:VTIMEZONE", "TZID:Europe/Lisbon",
  "BEGIN:DAYLIGHT", "TZOFFSETFROM:+0000", "TZOFFSETTO:+0100", "TZNAME:WEST",
  "DTSTART:19700329T010000", "RRULE:FREQ=YEARLY;BYMONTH=3;BYDAY=-1SU", "END:DAYLIGHT",
  "BEGIN:STANDARD", "TZOFFSETFROM:+0100", "TZOFFSETTO:+0000", "TZNAME:WET",
  "DTSTART:19701025T020000", "RRULE:FREQ=YEARLY;BYMONTH=10;BYDAY=-1SU", "END:STANDARD",
  "END:VTIMEZONE",
];

Deno.serve(async (req) => {
  const url = new URL(req.url);
  const token = url.searchParams.get("t") || "";
  if (!/^[a-f0-9]{48}$/.test(token)) return new Response("Link inválido.", { status: 404 });

  const { data: cfg } = await sb.from("calendario_ics").select("user_id,dono_id,vencimentos").eq("token", token).maybeSingle();
  if (!cfg) return new Response("Link inválido ou desativado.", { status: 404 });
  // Link de um membro da partilha familiar: mostra o calendário do dono, nunca as contas a pagar.
  const dono = cfg.dono_id || cfg.user_id, membro = dono !== cfg.user_id;
  if (membro) {
    const { data: u } = await sb.auth.admin.getUserById(cfg.user_id);
    const email = (u?.user?.email || "").toLowerCase();
    const { data: p } = await sb.from("partilhas").select("id").eq("dono_id", dono).eq("membro_email", email).contains("areas", ["calendario"]).maybeSingle();
    if (!p) return new Response("Este calendário já não está partilhado contigo.", { status: 404 });
  }

  const [ev, ps, vn] = await Promise.all([
    sb.from("eventos").select("*").eq("user_id", dono),
    sb.from("familia_pessoas").select("id,nome").eq("user_id", dono),
    cfg.vencimentos && !membro
      ? sb.from("vencimentos").select("id,titulo,valor,data_venc").eq("user_id", cfg.user_id).eq("pago", false)
      : Promise.resolve({ data: [], error: null }),
  ]);
  if (ev.error) return new Response("Erro ao ler o calendário.", { status: 500 });

  const pessoa = new Map((ps.data || []).map((p: { id: string; nome: string }) => [p.id, p.nome]));
  const now = stamp();
  const L: string[] = [
    "BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//Contas familia//Calendario//PT", "CALSCALE:GREGORIAN",
    "METHOD:PUBLISH", "X-WR-CALNAME:Calendário familiar", "X-WR-TIMEZONE:Europe/Lisbon",
    "REFRESH-INTERVAL;VALUE=DURATION:PT1H", "X-PUBLISHED-TTL:PT1H", ...VTZ,
  ];

  for (const e of ev.data || []) {
    const quem = e.pessoa_id && pessoa.get(e.pessoa_id) ? ` (${pessoa.get(e.pessoa_id)})` : "";
    L.push("BEGIN:VEVENT", `UID:${e.id}@calendario-familiar`, `DTSTAMP:${now}`,
      `SUMMARY:${esc((EMOJI[e.tipo] || "📌") + " " + e.titulo + quem)}`);
    if (e.hora) {
      const h = String(e.hora).slice(0, 5).replace(":", "") + "00";
      L.push(`DTSTART;TZID=Europe/Lisbon:${d8(e.data)}T${h}`);
      if (e.data_fim && e.data_fim > e.data) L.push(`DTEND;TZID=Europe/Lisbon:${d8(e.data_fim)}T${h}`);
      else L.push("DURATION:PT1H");
    } else {
      L.push(`DTSTART;VALUE=DATE:${d8(e.data)}`,
        `DTEND;VALUE=DATE:${d8(addDays(e.data_fim && e.data_fim > e.data ? e.data_fim : e.data, 1))}`);
    }
    const r = rrule(e.repete, e.data);
    if (r) L.push(`RRULE:${r}`);
    if (e.local) L.push(`LOCATION:${esc(e.local)}`);
    if (e.descricao) L.push(`DESCRIPTION:${esc(e.descricao)}`);
    if (e.aviso_min != null) {
      // Sem hora, a app avisa a partir das 09:00 do dia; num evento de dia inteiro o início é às 00:00.
      const min = e.hora ? -e.aviso_min : 540 - e.aviso_min;
      L.push("BEGIN:VALARM", "ACTION:DISPLAY", `DESCRIPTION:${esc(e.titulo)}`,
        `TRIGGER:${min < 0 ? "-" : ""}PT${Math.abs(min)}M`, "END:VALARM");
    }
    L.push("END:VEVENT");
  }

  for (const v of vn.data || []) {
    const val = v.valor != null ? ` (${Number(v.valor).toFixed(2).replace(".", ",")} €)` : "";
    L.push("BEGIN:VEVENT", `UID:venc-${v.id}@calendario-familiar`, `DTSTAMP:${now}`,
      `SUMMARY:${esc("💶 Pagar: " + v.titulo + val)}`,
      `DTSTART;VALUE=DATE:${d8(v.data_venc)}`, `DTEND;VALUE=DATE:${d8(addDays(v.data_venc, 1))}`,
      "TRANSP:TRANSPARENT", "END:VEVENT");
  }

  L.push("END:VCALENDAR");
  return new Response(L.map(fold).join("\r\n") + "\r\n", {
    headers: {
      "Content-Type": "text/calendar; charset=utf-8",
      "Content-Disposition": 'inline; filename="calendario-familiar.ics"',
      "Cache-Control": "private, max-age=900",
    },
  });
});
