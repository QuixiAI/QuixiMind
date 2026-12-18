// Private line protocol on the Tauri child's stdio. Keep PGlite and the embedding
// sidecar open for the lifetime of the window. No listening port or SQL from the UI.
import { createInterface } from "node:readline";
import { openMindDb, type MindDb, type QueryRunner } from "./db";
import { loadEmbedConfig, loadServiceEmbeddings, tryEmbedOne, type EmbedConfig } from "./embed";
import { indexText, parseTextSource } from "./ingest";
import { prepareImage, decodeImage, storeImage } from "./images";
import { z } from "zod";

const session = z.string().regex(/^ui-[a-f0-9-]{36}$/);
const uuid = z.string().uuid();
const scope = `s.tenant_id=mind.current_tenant() AND s.owner_id IS NOT DISTINCT FROM mind.current_owner()
 AND s.namespace='default' AND mind.can_access_namespace(s.namespace) AND mind.can_access_uri(s.uri)
 AND s.deleted_at IS NULL AND s.metadata->>'project_id' IS NULL`;
const conversations = `${scope} AND s.source_kind='conversation' AND s.metadata->>'session_id' LIKE 'ui-%'`;
const imports = `${scope} AND s.uri LIKE 'desktop/%' AND s.source_kind<>'conversation'`;

export class Desktop {
  constructor(
    private db: MindDb,
    public config: EmbedConfig,
    public loading = false,
  ) {}
  private run<T>(fn: (tx: QueryRunner) => Promise<T>) {
    return this.db.withContext(
      process.env.QUIXIMIND_TENANT_ID ?? "default",
      process.env.QUIXIMIND_PRINCIPAL_ID || null,
      fn,
      process.env.QUIXIMIND_OWNER_ID || null,
    );
  }
  async call(action: string, input: Record<string, unknown>): Promise<any> {
    switch (action) {
      case "home":
        return this.run(async (tx) => {
          const chats = await tx.query(`SELECT s.metadata->>'session_id' id, s.updated_at AS date,
      (SELECT left(c.content,84) FROM mind.source_chunks c WHERE c.source_id=s.id ORDER BY c.chunk_index LIMIT 1) title
      FROM mind.sources s WHERE ${conversations} ORDER BY s.updated_at DESC,s.id`);
          const docs =
            await tx.query(`SELECT s.id,s.uri,s.title,s.source_kind kind,s.trust,s.updated_at AS date,
      (SELECT count(*)::int FROM mind.source_chunks c WHERE c.source_id=s.id AND c.chunk_index>=0) chunks
      FROM mind.sources s WHERE ${imports} ORDER BY s.updated_at DESC`);
          const [r] = await tx.query(`SELECT mind.profile() AS profile, mind.memory_stats() AS stats`);
          return {
            chats,
            docs,
            ...r,
            engine: this.db.kind,
            embedding: this.loading ? "starting" : this.config.url ? this.config.model : "off",
          };
        });
      case "search":
        return this.run((tx) =>
          tx.query(
            `SELECT DISTINCT s.metadata->>'session_id' id
     FROM mind.sources s JOIN mind.source_chunks c ON c.source_id=s.id WHERE ${conversations}
     AND strpos(lower(c.content),lower($1))>0`,
            [z.string().min(1).max(512).parse(input.text)],
          ),
        );
      case "thread":
        return this.run((tx) =>
          tx.query(
            `SELECT c.id,c.content AS text,c.metadata->>'speaker' role,
    c.metadata->>'turn_at' AS date,c.metadata->>'model' model,c.metadata->'citations' citations,
    EXISTS(SELECT FROM mind.memories m WHERE m.tenant_id=s.tenant_id AND m.namespace=s.namespace
     AND m.owner_id IS NOT DISTINCT FROM s.owner_id AND m.metadata->>'desktop_turn'=c.id::text AND mind.eligible(m.id)) pinned
    FROM mind.source_chunks c JOIN mind.sources s ON s.id=c.source_id WHERE ${conversations}
    AND s.metadata->>'session_id'=$1 ORDER BY c.chunk_index`,
            [session.parse(input.id)],
          ),
        );
      case "document":
        return this.run(
          async (tx) =>
            (
              await tx.query(
                `SELECT s.id,s.title,s.uri,s.content,s.trust
     FROM mind.sources s WHERE ${imports} AND s.id=$1`,
                [uuid.parse(input.id)],
              )
            )[0] ?? null,
        );
      case "ingest": {
        const uri = z
          .string()
          .regex(/^desktop\/[a-f0-9]{24}\/[^/]+$/)
          .parse(input.uri);
        const trust = input.trust === true ? "verified_doc" : "external_raw";
        const run = this.run.bind(this);
        if (input.image) {
          if (!this.config.url)
            throw Error("Image import needs the embedding model. Wait for it to start and retry.");
          const image = await prepareImage(uri, decodeImage(input.image), this.config);
          return run(async (tx) => {
            const result = await storeImage(tx, image, "default");
            await tx.query(`UPDATE mind.sources s SET trust=$2::mind.trust_tier WHERE ${imports} AND id=$1`, [
              result.source_id,
              trust,
            ]);
            return result;
          });
        }
        const content = z.string().trim().min(1).max(8_000_000).parse(input.text);
        const page = parseTextSource(uri, content);
        if (page.title === uri) page.title = uri.split("/").at(-1)!;
        const result = await indexText(run, page, "default", this.config.url ? this.config : null, { trust });
        // Changing trust must also apply to a byte-identical re-import.
        await run((tx) =>
          tx.query(`UPDATE mind.sources s SET trust=$2::mind.trust_tier WHERE ${imports} AND id=$1`, [
            result.source_id,
            trust,
          ]),
        );
        return result;
      }
      case "record": {
        const { id, role, text, message, model, citations } = z
          .object({
            id: session,
            role: z.enum(["user", "assistant"]),
            text: z.string().min(1).max(200000),
            message: uuid,
            model: z.string().optional(),
            citations: z
              .array(
                z.object({
                  label: z.string(),
                  source: z.string().optional(),
                  chat: z.string().optional(),
                  line: z.number().optional(),
                }),
              )
              .max(12)
              .optional(),
          })
          .parse(input);
        const safe = await this.run(
          async (tx) => (await tx.query("SELECT mind.screen($1) IS NULL ok", [text]))[0].ok,
        );
        const vec = safe && role === "user" ? await tryEmbedOne(text, "search_document", this.config) : null;
        return this.run(async (tx) => {
          const [row] = await tx.query<{ r: { chunk_id: string } }>(
            `SELECT mind.record_turn($1,$2,$3,'default',$4::vector,false,$5::text::jsonb) r`,
            [id, text, role, vec, JSON.stringify({ message_id: message, model, citations })],
          );
          return { ...row.r, safe };
        });
      }
      case "pin":
        return this.run(async (tx) => {
          const [turn] = await tx.query<{ id: string; text: string; session: string }>(
            `SELECT c.id,c.content AS text,s.metadata->>'session_id' AS session
        FROM mind.source_chunks c JOIN mind.sources s ON s.id=c.source_id WHERE ${conversations}
        AND c.id=$1 AND c.metadata->>'speaker'='user' AND mind.screen(c.content) IS NULL FOR UPDATE OF c`,
            [uuid.parse(input.id)],
          );
          if (!turn) throw Error("This message cannot be added to core memory.");
          const text = turn.text.replace(/^remember(?: that)?[: ,]+/i, "").trim() || turn.text;
          if (text.length > 1375)
            throw Error("Choose a shorter message for core memory (1,375 characters maximum).");
          const [existing] = await tx.query(
            `SELECT id FROM mind.memories WHERE tenant_id=mind.current_tenant() AND namespace='default'
        AND owner_id IS NOT DISTINCT FROM mind.current_owner() AND metadata->>'desktop_turn'=$1 AND mind.eligible(id)`,
            [turn.id],
          );
          if (existing) return existing;
          const [r] = await tx.query(
            `SELECT mind.remember($1,'preference',p_metadata:=$2::text::jsonb,p_actor:='desktop')->>'memory_id' AS id`,
            [text, JSON.stringify({ desktop_turn: turn.id, session_id: turn.session })],
          );
          return r;
        });
      case "unpin":
        return this.run(async (tx) => {
          const [out] = await tx.query(
            `SELECT mind.forget(id,'desktop unpin') r FROM mind.memories WHERE tenant_id=mind.current_tenant()
        AND owner_id IS NOT DISTINCT FROM mind.current_owner() AND namespace='default' AND metadata ? 'desktop_turn'
        AND metadata->>'project_id' IS NULL AND id=$1 AND deleted_at IS NULL`,
            [uuid.parse(input.id)],
          );
          if (!out) throw Error("Manage this external memory with qm profile.");
          return out.r;
        });
      case "forget":
        return this.run(async (tx) => {
          const chat = input.kind === "session";
          const [source] = await tx.query<{ origin: string }>(
            chat
              ? `SELECT s.metadata->>'session_id' origin FROM mind.sources s WHERE ${conversations} AND s.metadata->>'session_id'=$1`
              : `SELECT s.uri origin FROM mind.sources s WHERE ${imports} AND s.id=$1`,
            [chat ? session.parse(input.id) : uuid.parse(input.id)],
          );
          if (!source) throw Error("Already removed.");
          const [r] = await tx.query(`SELECT mind.forget_origin($1,$2,'default',$3) r`, [
            chat ? "session" : "source",
            source.origin,
            input.confirm ?? null,
          ]);
          return r.r;
        });
      case "recall":
        return this.recall(
          session.parse(input.id),
          z.string().trim().min(1).max(32000).parse(input.text),
          uuid.parse(input.turn),
        );
      default:
        throw Error("Unknown desktop operation");
    }
  }
  private async recall(id: string, text: string, turn: string) {
    const question = text.slice(0, 4000);
    const vec = await tryEmbedOne(question, "search_query", this.config);
    return this.run(async (tx) => {
      const [r] = await tx.query<{
        plan: { items: any[]; estimated_tokens: number };
        profile: { items: any[] };
      }>(`SELECT mind.context($1,$2::vector,$3::text::jsonb) plan, mind.profile() profile`, [
        question,
        vec,
        JSON.stringify({ session_id: id, preferences: false, limit: 5, turn_id: turn }),
      ]);
      const refs: { label: string; text: string; source?: string; line?: number; chat?: string }[] = [];
      const seen = new Set<string>();
      function add(label: string, text: string, source?: string, line?: number, chat?: string) {
        if (!text || seen.has(text) || refs.length >= 10) return;
        seen.add(text);
        refs.push({
          label,
          text: text.slice(0, 1500),
          source: source ?? undefined,
          line: line ?? undefined,
          chat: chat ?? undefined,
        });
      }
      for (const item of r.plan.items) {
        const cite = item.citations?.[0];
        add(
          cite?.uri?.split("/").at(-1) ?? (item.reason === "reminder" ? "Reminder" : "Memory"),
          item.content,
          cite?.uri?.startsWith("desktop/") ? cite.source_id : undefined,
          cite?.line_start,
        );
      }
      // Archive search is separate from automatic evidence. Only the owner's own
      // words and explicitly enabled documents can supplement the ranked plan.
      const matches = await tx.query<{ uri: string; content: string; id: string; chat?: string; line: number }>(
        `WITH terms AS (
      SELECT string_agg(quote_literal(term),' | ')::tsquery q FROM
        (SELECT unnest(tsvector_to_array(to_tsvector('english',$1))) term LIMIT 48) t WHERE length(term)>1
    )
    SELECT s.uri,c.content,s.id,s.metadata->>'session_id' chat,c.line_start AS line
    FROM mind.sources s JOIN mind.source_chunks c ON c.source_id=s.id CROSS JOIN terms
    WHERE ((${conversations} AND c.metadata->>'speaker'='user' AND c.id<>$2)
      OR (${imports} AND mind.source_eligible(s))) AND c.chunk_index>=0 AND mind.screen(c.content) IS NULL
      AND (c.search_vector @@ q OR ($3::vector IS NOT NULL AND c.embedding_model=$4 AND c.embedding <=> $3::vector < 0.38))
    ORDER BY coalesce(ts_rank(c.search_vector,q),0)+coalesce(1-(c.embedding <=> $3::vector),0) DESC,c.created_at DESC LIMIT 5`,
        [question, turn, vec, this.config.model],
      );
      for (const m of matches)
        add(
          m.chat ? "Chat history" : m.uri.split("/").at(-1)!,
          m.content,
          m.chat ? undefined : m.id,
          m.chat ? undefined : m.line,
          m.chat,
        );
      for (const m of r.profile.items.slice(0, 4)) add("Core memory", m.content);
      const recent = await tx.query(
        `SELECT c.metadata->>'speaker' role,left(c.content,4000) content FROM mind.sources s
      JOIN mind.source_chunks c ON c.source_id=s.id WHERE ${conversations} AND s.metadata->>'session_id'=$1
      AND c.id<>$2 AND mind.screen(c.content) IS NULL ORDER BY c.chunk_index DESC LIMIT 10`,
        [id, turn],
      );
      return { refs, recent: recent.reverse(), hybrid: !!vec, tokens: r.plan.estimated_tokens };
    });
  }
}
export async function serveDesktop() {
  const cfg = loadEmbedConfig();
  const db = await openMindDb(cfg.model);
  const desktop = new Desktop(db, { ...cfg, url: null }, !!cfg.url);
  if (cfg.url)
    void loadServiceEmbeddings().then((config) => {
      desktop.config = config;
      desktop.loading = false;
    });
  try {
    for await (const line of createInterface({ input: process.stdin, crlfDelay: Infinity })) {
      try {
        const { action, input } = JSON.parse(line);
        const result = await desktop.call(action, input);
        console.log(JSON.stringify({ result }));
      } catch (error) {
        const msg = error instanceof Error ? error.message : "Memory operation failed";
        console.log(JSON.stringify({ error: msg.slice(0, 280) }));
      }
    }
  } finally {
    await db.close();
    process.exit(0);
  }
}
