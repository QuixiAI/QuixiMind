import { z } from "zod";
import type { QueryRunner } from "./db";
import { parseTextSource } from "./ingest";
import { tryEmbedOne, type EmbedConfig } from "./embed";

export const provider = z.object({
  namespace: z.string().min(1),
  project_id: z.string().optional(),
  session_id: z.string().optional(),
  action: z.enum([
    "health",
    "usage",
    "refresh",
    "search",
    "get",
    "recall",
    "sources",
    "graph",
    "history",
    "conflicts",
    "store",
    "import",
    "record",
    "mirror",
    "candidates",
  ]),
  query: z.string().max(8000).optional(),
  text: z.string().trim().min(1).max(2_000_000).optional(),
  root: z
    .string()
    .regex(/^[0-9a-f]{64}$/)
    .optional(),
  uri: z.string().optional(),
  model_tokens: z.number().int().min(0).max(10000000).optional(),
  cost_usd: z.number().finite().nonnegative().optional(),
  operation: z.enum(["add", "replace", "remove"]).optional(),
  target: z.enum(["memory", "user"]).optional(),
  previous: z.string().max(100000).optional(),
  message_id: z.string().min(1).max(256).optional(),
  parent_session_id: z.string().optional(),
  root_session_id: z.string().optional(),
  turn_at: z.string().datetime({ offset: true }).optional(),
  speaker: z.string().optional(),
  participant_id: z.string().optional(),
  kind: z.enum(["project", "trigger"]).optional(),
  limit: z.number().int().min(1).max(50).default(8),
  lexical: z.boolean().optional(),
});

export async function providerRequest(tx: QueryRunner, cfg: EmbedConfig, args: z.infer<typeof provider>) {
  const { namespace: ns, project_id: project, action, query, limit, text } = args;
  const [acl] = await tx.query("SELECT mind.can_access_namespace($1) ok", [ns]);
  if (!acl.ok) throw new Error("Namespace denied");
  if (action === "usage") {
    await tx.query("SELECT mind.require_admin(),mind.require_write_access($1)", [ns]);
    await tx.query(
      `INSERT INTO mind.memory_metrics AS m(namespace,project_id,model_calls,model_tokens,reported_cost_usd)
      VALUES($1,$2,1,$3,$4) ON CONFLICT(tenant_id,owner_id,namespace,project_id) DO UPDATE SET
      model_calls=m.model_calls+1,model_tokens=m.model_tokens+excluded.model_tokens,
      reported_cost_usd=CASE WHEN excluded.reported_cost_usd IS NULL THEN m.reported_cost_usd
        ELSE coalesce(m.reported_cost_usd,0)+excluded.reported_cost_usd END`,
      [ns, project ?? null, args.model_tokens ?? 0, args.cost_usd ?? null],
    );
    return { ok: true };
  }
  if (action === "health") return { status: "ready" };
  if (action === "refresh") {
    await tx.query("SELECT mind.maintain($1)", [ns]);
    return { status: "ready" };
  }
  if (["store", "import", "record"].includes(action)) {
    if (!text) throw new Error("Missing content");
    await tx.query("SELECT mind.require_write_access($1)", [ns]);
    const meta = JSON.stringify({
      project_id: project,
      review_only: action === "store" ? true : undefined,
      session_id: args.session_id,
      participant_id: args.participant_id,
      model_tokens: z.number().int().min(0).max(10000000).optional(),
      cost_usd: z.number().finite().nonnegative().optional(),
      operation: z.enum(["add", "replace", "remove"]).optional(),
      target: z.enum(["memory", "user"]).optional(),
      previous: z.string().max(100000).optional(),
      message_id: args.message_id,
      turn_at: args.turn_at,
      parent_session_id: args.parent_session_id,
      root_session_id: args.root_session_id,
    });
    if (action === "record") {
      if (
        (await tx.query("SELECT mind.screen($1) reason", [text]))[0].reason ||
        /<\/?(?:quiximind|memory-context)\b/i.test(text)
      )
        return { skipped: true };
      if (!args.session_id || !args.speaker || !["user", "assistant"].includes(args.speaker))
        throw new Error("Invalid transcript");
      return (
        await tx.query("SELECT mind.record_turn($1,$2,$3,$4,p_metadata:=$5::text::jsonb) r", [
          args.session_id,
          text,
          args.speaker,
          ns,
          meta,
        ])
      )[0].r;
    }
    if (action === "import") {
      if (!args.root || !args.uri || !/^(USER|MEMORY|memory\/[^/]+)\.md$/.test(args.uri))
        throw new Error("Invalid file");
      await tx.query(
        `INSERT INTO mind.roots(namespace,root,path,project_id) VALUES($1,$2,'OpenClaw notes',$3)
        ON CONFLICT DO NOTHING`,
        [ns, args.root, project ?? null],
      );
      const page = parseTextSource("openclaw/" + args.uri, text);
      return (
        await tx.query(
          `SELECT mind.ingest_source_chunks($1,$2,$3::text::jsonb,$4,p_trust:='verified_doc',
        p_namespace:=$5,p_metadata:=$6::text::jsonb) r`,
          [
            page.uri,
            text,
            JSON.stringify(page.chunks),
            page.title,
            ns,
            JSON.stringify({ ingest_root: args.root, project_id: project }),
          ],
        )
      )[0].r;
    }
    const safe = (await tx.query("SELECT mind.screen($1) IS NULL ok", [text]))[0].ok;
    const vector = safe ? await tryEmbedOne(text, "search_document", cfg) : null;
    const note: any = (
      await tx.query(
        `SELECT mind.remember($1,p_namespace:=$2,p_trust:='agent_inferred',p_metadata:=$3::text::jsonb,
      p_embedding:=$4::vector,p_actor:='openclaw') r`,
        [text, ns, meta, vector],
      )
    )[0].r;
    if (safe) {
      const input = {
        namespace: ns,
        project_id: project,
        session_id: args.session_id,
        participant_id: args.participant_id,
        action: "propose",
        changes: [{ op: "publish", id: note.memory_id }],
      };
      const [proposal] = await tx.query("SELECT mind.memory_action($1::text::jsonb)->>'id' id", [
        JSON.stringify(input),
      ]);
      note.proposal_id = proposal.id;
    }
    return note;
  }
  const params = [ns, project ?? null, query ?? "", limit];
  const visible = `m.tenant_id=mind.current_tenant() AND m.namespace=$1 AND m.owner_id IS NOT DISTINCT FROM mind.current_owner()
    AND m.metadata->>'project_id' IS NOT DISTINCT FROM $2::text AND m.deleted_at IS NULL`;
  if (action === "mirror") {
    await tx.query("SELECT mind.require_admin(),mind.require_write_access($1)", [ns]);
    if (!args.target || !args.operation || !args.session_id || (args.operation !== "add" && !args.previous))
      throw Error("Invalid mirror operation");
    // A Hermes notification is authoritative about the native entry, not its truth.
    // Match complete entries only. Never edit a human-curated QuixiMind memory.
    if (args.previous && args.operation !== "add")
      await tx.query(
        `SELECT mind.forget(id,'native edit') FROM mind.memories m WHERE ${visible}
        AND metadata->>'hermes_target'=$3 AND content=$4 AND metadata->>'review_only'='true'`,
        [ns, project ?? null, args.target, args.previous.trim()],
      );
    if (!text || args.operation === "remove") return { removed: true };
    const meta = {
      hermes_target: args.target,
      review_only: true,
      project_id: project,
      session_id: args.session_id,
      participant_id: args.participant_id,
    };
    await tx.query("SELECT pg_advisory_xact_lock(hashtext($1))", [text]);
    await tx.query(
      `SELECT mind.remember($4,p_namespace:=$1,p_metadata:=$5::text::jsonb,p_trust:='agent_inferred',p_actor:='hermes')
      WHERE NOT EXISTS(SELECT FROM mind.memories m WHERE ${visible} AND metadata->>'hermes_target'=$3 AND content=$4)`,
      [ns, project ?? null, args.target, text, JSON.stringify(meta)],
    );
    return { mirrored: true };
  }
  if (action === "candidates" && args.kind === "trigger") {
    return tx.query(
      `SELECT m.id, i.message AS text, array_to_string(i.keywords,', ') AS triggers, true eligible
      FROM mind.intents i JOIN mind.memories m ON m.id=i.memory_id
      WHERE ${visible} AND i.status IN ('armed','fired') AND i.remaining>0 AND i.expires_at>now()
        AND i.channel IS NULL AND i.session_id IS NULL AND mind.eligible(m.id) AND mind.screen(i.message) IS NULL
        AND (i.last_fired IS NULL OR i.last_fired<=now()-interval '24 hours') ORDER BY i.id LIMIT $3`,
      [ns, project ?? null, limit],
    );
  }
  if (action === "get" || action === "candidates") {
    return tx.query(
      `SELECT id,content AS text,mind.eligible(id) eligible FROM mind.memories m WHERE ${visible}
        AND (id::text=$3 OR ($3='' AND mind.eligible(id) AND NOT metadata ? 'evidence_only'))
      UNION ALL SELECT c.id,c.content,(mind.source_eligible(s) AND mind.screen(c.content) IS NULL) FROM mind.source_chunks c JOIN mind.sources s ON c.source_id=s.id
        WHERE c.id::text=$3 AND s.namespace=$1 AND s.tenant_id=mind.current_tenant() AND s.owner_id IS NOT DISTINCT FROM mind.current_owner()
        AND s.deleted_at IS NULL AND s.metadata->>'project_id' IS NOT DISTINCT FROM $2::text AND mind.can_access_uri(s.uri)
      ORDER BY id LIMIT $4`,
      params,
    );
  }
  if (!query?.trim()) return [];
  if (action === "history") {
    return tx.query(
      `SELECT 'event-'||e.id id,concat(e.event_type,' ',e.recorded_at,' ',e.posterior_confidence) AS text
      FROM mind.belief_events e JOIN mind.memories m ON m.id=e.memory_id WHERE ${visible}
        AND m.id::text=$3 AND mind.eligible(m.id) ORDER BY e.id DESC LIMIT $4`,
      params,
    );
  }
  if (action === "graph" || action === "conflicts") {
    return tx.query(
      `WITH live AS (SELECT m.id::text id,m.content FROM mind.memories m WHERE ${visible} AND mind.eligible(m.id))
      SELECT DISTINCT b.id,b.content AS text FROM mind.edges e JOIN live a ON a.id=$3
      JOIN live b ON (e.src_id=a.id AND e.dst_id=b.id OR e.dst_id=a.id AND e.src_id=b.id)
      WHERE e.tenant_id=mind.current_tenant() AND e.namespace=$1 AND e.owner_id IS NOT DISTINCT FROM mind.current_owner()
        AND e.src_type='memory' AND e.dst_type='memory' AND e.valid_from<=now() AND (e.valid_until IS NULL OR e.valid_until>now())
        AND ($5::boolean OR e.rel_type='CONTRADICTS') ORDER BY b.id LIMIT $4`,
      [...params, action === "graph"],
    );
  }
  const automatic = action !== "search";
  const vector = args.lexical ? null : await tryEmbedOne(query, "search_query", cfg);
  const opts = JSON.stringify({
    namespace: ns,
    project_id: project ?? null,
    limit,
    context: automatic,
    reinforce: false,
    context_tokens: 0,
  });
  const hits = [];
  for (const fn of action === "search"
    ? ["recall", "search_sources"]
    : [action === "sources" ? "search_sources" : "recall"]) {
    const [row] = await tx.query<{ r: { results: Array<Record<string, any>> } }>(
      `SELECT mind.${fn}($1,$2::vector,$3::text::jsonb) r`,
      [query, vector, opts],
    );
    for (const h of row.r.results)
      hits.push({
        id: h.memory_id ?? h.chunk_id,
        text: h.content ?? h.snippet,
        uri: h.uri,
        line: h.line_start,
        score: h.rerank_score ?? h.score,
        eligible: automatic,
        source: h.source_kind === "conversation" ? "sessions" : "memory",
      });
  }
  const ranked = hits
    .filter((h) => h.id)
    .sort((a, b) => b.score - a.score)
    .slice(0, limit);
  if (!automatic) {
    const eligible = await tx.query<{ id: string }>(
      `SELECT id FROM mind.memories m WHERE id=ANY($1::uuid[]) AND mind.eligible(id)
      AND NOT metadata ? 'evidence_only' UNION ALL SELECT c.id FROM mind.source_chunks c JOIN mind.sources s ON s.id=c.source_id
      WHERE c.id=ANY($1::uuid[]) AND (mind.source_eligible(s) AND mind.screen(c.content) IS NULL)`,
      [ranked.map((row) => row.id)],
    );
    const trusted = new Set(eligible.map((row) => row.id));
    for (const row of ranked) row.eligible = trusted.has(row.id);
  }
  return ranked;
}
