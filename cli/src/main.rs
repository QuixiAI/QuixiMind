use clap::{Parser, Subcommand};
use rustls::ClientConfig;
use serde_json::{json, Value};
use std::sync::Arc;
use tokio_postgres::NoTls;
use tokio_postgres_rustls::MakeRustlsConnect;
use uuid::Uuid;

fn needs_tls(dsn: &str) -> bool {
    let lower = dsn.to_lowercase();
    if lower.contains("sslmode=disable") {
        return false;
    }
    if lower.contains("sslmode=require")
        || lower.contains("sslmode=verify-ca")
        || lower.contains("sslmode=verify-full")
    {
        return true;
    }
    // Auto-enable TLS for non-loopback hosts (Supabase, Neon, RDS, etc.)
    !(lower.contains("127.0.0.1") || lower.contains("localhost") || lower.contains("::1"))
}

async fn connect_pg(dsn: &str) -> Result<tokio_postgres::Client, Box<dyn std::error::Error>> {
    if needs_tls(dsn) {
        let mut root_store = rustls::RootCertStore::empty();
        root_store.extend(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
        let config = ClientConfig::builder_with_provider(Arc::new(
            rustls::crypto::ring::default_provider(),
        ))
        .with_safe_default_protocol_versions()?
        .with_root_certificates(root_store)
        .with_no_client_auth();
        let tls = MakeRustlsConnect::new(config);
        let (client, connection) = tokio_postgres::connect(dsn, tls).await?;
        tokio::spawn(async move {
            if let Err(e) = connection.await {
                eprintln!("postgres tls connection error: {e}");
            }
        });
        Ok(client)
    } else {
        let (client, connection) = tokio_postgres::connect(dsn, NoTls).await?;
        tokio::spawn(async move {
            if let Err(e) = connection.await {
                eprintln!("postgres connection error: {e}");
            }
        });
        Ok(client)
    }
}

const EMBEDDED_SQL: &[(&str, &str)] = &[
    ("00_extensions_and_schema.sql", include_str!("../../sql/00_extensions_and_schema.sql")),
    ("01_tables.sql", include_str!("../../sql/01_tables.sql")),
    ("01a_screen.sql", include_str!("../../sql/01a_screen.sql")),
    ("01b_acl_oauth.sql", include_str!("../../sql/01b_acl_oauth.sql")),
    ("01c_origins.sql", include_str!("../../sql/01c_origins.sql")),
    ("02_indexes.sql", include_str!("../../sql/02_indexes.sql")),
    ("03_functions_write.sql", include_str!("../../sql/03_functions_write.sql")),
    ("03b_functions_recmem_desk.sql", include_str!("../../sql/03b_functions_recmem_desk.sql")),
    ("03c_diversity.sql", include_str!("../../sql/03c_diversity.sql")),
    ("04_functions_read.sql", include_str!("../../sql/04_functions_read.sql")),
    ("04b_context.sql", include_str!("../../sql/04b_context.sql")),
    ("04bb_proposals.sql", include_str!("../../sql/04bb_proposals.sql")),
    ("04c_capture.sql", include_str!("../../sql/04c_capture.sql")),
    ("04d_forget.sql", include_str!("../../sql/04d_forget.sql")),
    ("04e_profile.sql", include_str!("../../sql/04e_profile.sql")),
    ("04f_sessions.sql", include_str!("../../sql/04f_sessions.sql")),
    ("04g_status.sql", include_str!("../../sql/04g_status.sql")),
    ("05_functions_queues.sql", include_str!("../../sql/05_functions_queues.sql")),
    ("05b_functions_doctor.sql", include_str!("../../sql/05b_functions_doctor.sql")),
    ("06_views.sql", include_str!("../../sql/06_views.sql")),
    ("07_rls.sql", include_str!("../../sql/07_rls.sql")),
];

#[derive(Parser)]
#[command(
    name = "qm",
    version,
    about = "QuixiMind local memory, search and PostgreSQL tools"
)]
struct Cli {
    #[arg(long, env = "DATABASE_URL")]
    database_url: Option<String>,

    #[arg(long, env = "QUIXIMIND_TENANT_ID", default_value = "default")]
    tenant: String,

    /// Optional owner_id (e.g. 'agent:coder-7', 'user:alice'). Omit for shared org-wide context.
    #[arg(long, env = "QUIXIMIND_OWNER_ID")]
    owner: Option<String>,

    #[arg(long, env = "QUIXIMIND_PRINCIPAL_ID")]
    principal: Option<Uuid>,

    #[command(subcommand)]
    command: Commands,
}

#[derive(Subcommand)]
enum Commands {
    /// Download and test local embeddings and the embedded database
    Setup,
    /// Open the desktop chat and document memory demo
    Ui,
    /// Start the MCP server on standard input/output
    Mcp,
    /// Start the authenticated HTTP server
    Http,
    /// Run the PostgreSQL embedding worker
    Worker {
        #[arg(long)]
        once: bool,
    },
    /// Index a file or folder with embeddings by default
    Ingest {
        #[arg(required = true, trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<String>,
    },
    /// Build cited context for a query
    Context {
        #[arg(required = true, trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<String>,
    },
    /// List, trust or untrust a folder
    Roots {
        #[arg(required = true, trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<String>,
    },
    /// Show, pin, unpin or refresh core memory
    Profile {
        #[arg(required = true, trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<String>,
    },
    /// Manage memory proposals, reviews and diagnostics
    Memory {
        #[arg(required = true, trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<String>,
    },
    /// Browse, search, read or scroll conversation history
    Sessions {
        #[arg(required = true, trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<String>,
    },
    /// Create, list, match, complete or cancel a reminder
    Intent {
        #[arg(required = true, trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<String>,
    },
    /// Preview or confirm permanent removal by origin
    ForgetOrigin {
        #[arg(required = true, trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<String>,
    },
    /// Search by text or --image FILE, optionally with --modality image|text
    Search {
        #[arg(required = true, trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<String>,
    },
    /// Store a typed cognitive memory (Layer 2)
    Remember {
        content: String,
        #[arg(long, default_value = "semantic")]
        r#type: String,
        #[arg(long)]
        title: Option<String>,
        #[arg(long, default_value_t = 0.6)]
        confidence: f64,
        #[arg(long = "alias")]
        aliases: Vec<String>,
        #[arg(long, default_value = "default")]
        namespace: String,
    },
    /// Intent-aware hybrid recall over Layer 2 memories
    Recall {
        /// Return only evidence suitable for automatic context
        #[arg(long)]
        context: bool,
        /// Use the original fusion order without local rescoring
        #[arg(long)]
        no_local_rerank: bool,
        query: String,
        #[arg(long, default_value_t = 10)]
        limit: i32,
        #[arg(long, default_value = "all")]
        scope: String,
        #[arg(long, default_value = "default")]
        namespace: String,
    },
    /// Search Layer 1 verbatim sources (docs, code, images, conversations)
    SearchSources {
        /// Return only evidence suitable for automatic context
        #[arg(long)]
        context: bool,
        /// Use the original fusion order without local rescoring
        #[arg(long)]
        no_local_rerank: bool,
        /// Estimated token budget for neighboring passages per hit (zero disables)
        #[arg(long, default_value_t = 1024, value_parser = clap::value_parser!(u16).range(0..=4096))]
        context_tokens: u16,
        /// Follow a directed relationship from the query name (repeat up to three times)
        #[arg(long, allow_hyphen_values = true)]
        step: Vec<String>,
        /// Suppress an already supplied URI in context mode
        #[arg(long)]
        seen_uri: Vec<String>,
        query: String,
        #[arg(long, default_value_t = 10)]
        limit: i32,
        #[arg(long)]
        language: Option<String>,
        #[arg(long)]
        source_kind: Option<String>,
        #[arg(long, default_value = "all")]
        scope: String,
        #[arg(long, default_value = "default")]
        namespace: String,
    },
    /// Lookup indexed code symbol definitions
    FindSymbol {
        symbol: String,
        #[arg(long)]
        language: Option<String>,
        #[arg(long, default_value = "default")]
        namespace: String,
    },
    /// Revise belief confidence with independent supporting or contradicting evidence
    Evidence {
        memory_id: Uuid,
        stance: String,
        source_ref: String,
        #[arg(long, default_value_t = 0.8)]
        trust: f64,
    },
    /// Inspect hash-chained belief revision history
    History { memory_id: Uuid },
    /// Create or update a typed edge in the relational graph
    Link {
        src_id: String,
        rel_type: String,
        dst_id: String,
        #[arg(long, default_value = "memory")]
        src_type: String,
        #[arg(long, default_value = "memory")]
        dst_type: String,
        #[arg(long, default_value_t = 1.0)]
        weight: f64,
        #[arg(long, default_value = "default")]
        namespace: String,
    },
    /// Supersede an outdated memory with a replacement memory
    Supersede {
        old_id: Uuid,
        new_id: Uuid,
        reason: String,
    },
    /// Expand a multi-hop relational subgraph via WITH RECURSIVE
    Subgraph {
        seed_id: Uuid,
        #[arg(long, default_value_t = 2)]
        depth: i32,
        #[arg(long, default_value = "default")]
        namespace: String,
    },
    /// Record a conversation turn into Layer 1 (+ optional desk pin)
    RecordTurn {
        session_id: String,
        content: String,
        #[arg(long, default_value = "user")]
        speaker: String,
        #[arg(long)]
        pin: bool,
        #[arg(long, default_value = "default")]
        namespace: String,
    },
    /// List hydrated working desk items for a session
    DeskList { session_id: String },
    /// Clear unpinned (or all) items from a session's working desk
    DeskClear {
        session_id: String,
        #[arg(long)]
        include_pinned: bool,
    },
    /// Find recurring unpromoted conversation turns ready for consolidation
    Recurring {
        #[arg(long, default_value_t = 0.45)]
        min_similarity: f64,
        #[arg(long, default_value_t = 2)]
        min_occurrences: i32,
        #[arg(long, default_value = "default")]
        namespace: String,
    },
    /// Mint a team principal and OAuth Bearer token
    MintToken {
        subject: String,
        #[arg(long, default_value = "writer")]
        role: String,
        #[arg(long = "allow-ns", default_values_t = vec!["*".to_string()])]
        allowed_namespaces: Vec<String>,
        #[arg(long = "deny-prefix")]
        denied_prefixes: Vec<String>,
        #[arg(long, default_value_t = 720)]
        ttl_hours: i32,
        /// Optional owner_id to pin this principal to (omit for org-wide access)
        #[arg(long = "owner-id")]
        owner_id: Option<String>,
    },
    /// Soft-delete a memory (72h recovery window)
    Forget {
        memory_id: Uuid,
        #[arg(long, default_value = "user_requested")]
        reason: String,
    },
    /// Restore a soft-deleted memory
    Restore { memory_id: Uuid },
    /// Permanently purge a memory (requires passing --confirm <uuid>)
    Purge {
        memory_id: Uuid,
        #[arg(long)]
        confirm: String,
    },
    /// Compress older memories into a lossy summary with a fidelity receipt
    Compress {
        #[arg(long = "id", required = true)]
        memory_ids: Vec<Uuid>,
        summary: String,
        #[arg(long, default_value_t = 0.75)]
        fidelity: f64,
        #[arg(long, default_value = "default")]
        namespace: String,
    },
    /// Point-in-time bitemporal memory snapshot (ISO-8601 timestamp)
    AsOf {
        timestamp: String,
        #[arg(long, default_value_t = 50)]
        limit: i32,
        #[arg(long, default_value = "default")]
        namespace: String,
    },
    /// List active CONTRADICTS pairs
    Conflicts {
        #[arg(long, default_value = "default")]
        namespace: String,
    },
    /// Promote recurring turns/chunks from Layer 1 into a durable Layer 2 memory
    Promote {
        #[arg(long = "chunk", required = true)]
        chunk_ids: Vec<Uuid>,
        summary: String,
        #[arg(long, default_value = "semantic")]
        r#type: String,
        #[arg(long)]
        title: Option<String>,
        #[arg(long, default_value_t = 0.70)]
        confidence: f64,
        #[arg(long, default_value = "default")]
        namespace: String,
    },
    /// Initialize or update the mind.* SQL schema on any PostgreSQL database (Supabase, Neon, RDS, local)
    InitDb {
        /// Skip 07_rls.sql role creation (useful on managed Postgres without CREATEROLE)
        #[arg(long)]
        skip_rls_roles: bool,
    },
    /// Run read-only SQL health diagnostics
    Doctor {
        #[arg(long)]
        namespace: Option<String>,
    },
    /// Preview (default) or apply safe, non-destructive repairs
    Repair {
        #[arg(long)]
        apply: bool,
    },
    /// Register or update an owner (agent, user, role, team, service) in mind.owners
    UpsertOwner {
        id: String,
        #[arg(long, default_value = "")]
        name: String,
        #[arg(long, default_value = "agent")]
        kind: String,
        #[arg(long, default_value = "")]
        description: String,
    },
    /// List registered owners in the current tenant
    ListOwners {
        #[arg(long)]
        kind: Option<String>,
        #[arg(long)]
        include_inactive: bool,
    },
    /// Print tenant/namespace statistics
    Stats {
        #[arg(long, default_value = "default")]
        namespace: String,
    },
}

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let cli = Cli::parse();

    // The bundled runtime owns the sidecar. These commands use PGlite unless
    // the caller explicitly chose PostgreSQL.
    let runtime = match &cli.command {
        Commands::Ui => Some(("ui", vec![])),
        Commands::Setup => Some(("setup", vec![])),
        Commands::Mcp => Some(("mcp", vec![])),
        Commands::Http => Some(("http", vec![])),
        Commands::Worker { once } => {
            Some(("worker", if *once { vec!["--once".into()] } else { vec![] }))
        }
        Commands::Ingest { args } => Some(("ingest", args.clone())),
        Commands::Context { args } => Some(("context", args.clone())),
        Commands::Roots { args } => Some(("roots", args.clone())),
        Commands::Profile { args } => Some(("profile", args.clone())),
        Commands::Memory { args } => Some(("memory", args.clone())),
        Commands::Sessions { args } => Some(("sessions", args.clone())),
        Commands::Intent { args } => Some(("intent", args.clone())),
        Commands::ForgetOrigin { args } => Some(("forget-origin", args.clone())),
        Commands::Search { args } => Some(("search", args.clone())),
        _ => None,
    };
    if let Some((name, args)) = runtime {
        let dir = std::env::current_exe()?.canonicalize()?.parent().unwrap().join("quiximind");
        let program = if name == "ui" { "qm-ui" } else { "qm-runtime" };
        let exe = dir.join(format!("{program}{}", std::env::consts::EXE_SUFFIX));
        if !exe.is_file() {
            return Err("Missing QuixiMind runtime. Install the full package with install.sh or install.ps1.".into());
        }
        let mut cmd = std::process::Command::new(exe);
        if name != "ui" {
            cmd.arg(name);
        }
        cmd.args(args)
            .env("QUIXIMIND_TENANT_ID", &cli.tenant);
        if let Some(url) = &cli.database_url {
            cmd.env("DATABASE_URL", url);
        }
        if let Some(owner) = &cli.owner {
            cmd.env("QUIXIMIND_OWNER_ID", owner);
        }
        if let Some(principal) = &cli.principal {
            cmd.env("QUIXIMIND_PRINCIPAL_ID", principal.to_string());
        }
        #[cfg(unix)]
        {
            use std::os::unix::process::CommandExt;
            return Err(cmd.exec().into());
        }
        #[cfg(not(unix))]
        std::process::exit(cmd.status()?.code().unwrap_or(1));
    }
    let client = connect_pg(
        cli.database_url
            .as_deref()
            .unwrap_or("postgres://quiximind_app:quiximind_app@127.0.0.1:5439/quiximind"),
    )
    .await?;

    // Handle init-db before binding mind.set_context (schema may not exist yet)
    if let Commands::InitDb { skip_rls_roles } = cli.command {
        let mut applied = Vec::new();
        for (name, sql_text) in EMBEDDED_SQL {
            if skip_rls_roles && *name == "07_rls.sql" {
                continue;
            }
            client.batch_execute(sql_text).await?;
            applied.push(*name);
        }
        println!(
            "{}",
            serde_json::to_string_pretty(&json!({
                "initialized": true,
                "files_applied": applied,
            }))?
        );
        return Ok(());
    }

    // Bind session tenant + optional principal + optional owner for Postgres RLS & ACL enforcement
    client
        .query_one(
            "SELECT mind.set_context($1, $2, false, $3)",
            &[&cli.tenant, &cli.principal, &cli.owner],
        )
        .await?;

    let result: Value = match cli.command {
        Commands::Remember {
            content,
            r#type,
            title,
            confidence,
            aliases,
            namespace,
        } => {
            let row = client
                .query_one(
                    "SELECT mind.remember(
                        p_content    := $1,
                        p_type       := $2::text::mind.memory_type,
                        p_title      := $3,
                        p_confidence := $4,
                        p_aliases    := $5,
                        p_namespace  := $6,
                        p_actor      := 'qm-cli'
                    )",
                    &[&content, &r#type, &title, &confidence, &aliases, &namespace],
                )
                .await?;
            row.get(0)
        }
        Commands::Recall {
            context,
            no_local_rerank,
            query,
            limit,
            scope,
            namespace,
        } => {
            let opts = json!({ "limit": limit, "namespace": namespace, "scope": scope,
                "context": context, "local_rerank": !no_local_rerank });
            let row = client
                .query_one("SELECT mind.recall($1, NULL, $2)", &[&query, &opts])
                .await?;
            row.get(0)
        }
        Commands::SearchSources {
            context,
            context_tokens,
            no_local_rerank,
            step,
            seen_uri,
            query,
            limit,
            language,
            source_kind,
            scope,
            namespace,
        } => {
            let mut opts = json!({
                "limit": limit,
                "context": context,
                "local_rerank": !no_local_rerank,
                "seen_uris": seen_uri,
                "context_tokens": context_tokens,
                "namespace": namespace,
                "language": language,
                "source_kind": source_kind,
                "scope": scope,
            });
            if !step.is_empty() {
                opts["relation_path"] = json!(step);
            }
            let row = client
                .query_one("SELECT mind.search_sources($1, NULL, $2)", &[&query, &opts])
                .await?;
            row.get(0)
        }
        Commands::FindSymbol {
            symbol,
            language,
            namespace,
        } => {
            let row = client
                .query_one(
                    "SELECT mind.find_symbol($1, $2, $3)",
                    &[&symbol, &language, &namespace],
                )
                .await?;
            row.get(0)
        }
        Commands::Evidence {
            memory_id,
            stance,
            source_ref,
            trust,
        } => {
            let source = json!({ "ref": source_ref, "trust": trust });
            let row = client
                .query_one(
                    "SELECT mind.add_evidence($1, $2, $3, NULL, 'qm-cli')",
                    &[&memory_id, &stance, &source],
                )
                .await?;
            row.get(0)
        }
        Commands::History { memory_id } => {
            let row = client
                .query_one("SELECT mind.belief_history($1)", &[&memory_id])
                .await?;
            row.get(0)
        }
        Commands::Link {
            src_id,
            rel_type,
            dst_id,
            src_type,
            dst_type,
            weight,
            namespace,
        } => {
            let row = client
                .query_one(
                    "SELECT jsonb_build_object('edge_id', mind.link($1, $2, $3, $4, $5, $6, '{}'::jsonb, $7))",
                    &[&src_type, &src_id, &rel_type, &dst_type, &dst_id, &weight, &namespace],
                )
                .await?;
            row.get(0)
        }
        Commands::Supersede {
            old_id,
            new_id,
            reason,
        } => {
            let row = client
                .query_one(
                    "SELECT mind.supersede($1, $2, $3, 'qm-cli')",
                    &[&old_id, &new_id, &reason],
                )
                .await?;
            row.get(0)
        }
        Commands::Subgraph {
            seed_id,
            depth,
            namespace,
        } => {
            let seeds = vec![seed_id];
            let row = client
                .query_one(
                    "SELECT mind.subgraph($1, $2, NULL, 40, $3)",
                    &[&seeds, &depth, &namespace],
                )
                .await?;
            row.get(0)
        }
        Commands::RecordTurn {
            session_id,
            content,
            speaker,
            pin,
            namespace,
        } => {
            let row = client
                .query_one(
                    "SELECT mind.record_turn($1, $2, $3, $4, NULL, $5)",
                    &[&session_id, &content, &speaker, &namespace, &pin],
                )
                .await?;
            row.get(0)
        }
        Commands::DeskList { session_id } => {
            let row = client
                .query_one("SELECT mind.desk_list($1)", &[&session_id])
                .await?;
            row.get(0)
        }
        Commands::DeskClear {
            session_id,
            include_pinned,
        } => {
            let row = client
                .query_one(
                    "SELECT jsonb_build_object('cleared', mind.desk_clear($1, $2))",
                    &[&session_id, &include_pinned],
                )
                .await?;
            row.get(0)
        }
        Commands::Recurring {
            min_similarity,
            min_occurrences,
            namespace,
        } => {
            let row = client
                .query_one(
                    "SELECT mind.find_recurring_turns($1, $2, $3)",
                    &[&min_similarity, &min_occurrences, &namespace],
                )
                .await?;
            row.get(0)
        }
        Commands::MintToken {
            subject,
            role,
            allowed_namespaces,
            denied_prefixes,
            ttl_hours,
            owner_id,
        } => {
            let row = client
                .query_one(
                    "SELECT mind.mint_token($1, $2, $3, $4, ARRAY['read','write'], $5, '', $6)",
                    &[
                        &subject,
                        &role,
                        &allowed_namespaces,
                        &denied_prefixes,
                        &ttl_hours,
                        &owner_id,
                    ],
                )
                .await?;
            row.get(0)
        }
        Commands::Forget { memory_id, reason } => {
            let row = client
                .query_one("SELECT mind.forget($1, $2, 'qm-cli')", &[&memory_id, &reason])
                .await?;
            row.get(0)
        }
        Commands::Restore { memory_id } => {
            let row = client
                .query_one("SELECT mind.restore($1, 'qm-cli')", &[&memory_id])
                .await?;
            row.get(0)
        }
        Commands::Purge { memory_id, confirm } => {
            let row = client
                .query_one("SELECT mind.purge($1, $2, 'qm-cli')", &[&memory_id, &confirm])
                .await?;
            row.get(0)
        }
        Commands::Compress {
            memory_ids,
            summary,
            fidelity,
            namespace,
        } => {
            let row = client
                .query_one(
                    "SELECT mind.compress_memories($1, $2, $3, $4, 'qm-cli')",
                    &[&memory_ids, &summary, &fidelity, &namespace],
                )
                .await?;
            row.get(0)
        }
        Commands::AsOf {
            timestamp,
            limit,
            namespace,
        } => {
            let row = client
                .query_one(
                    "SELECT mind.as_of($1::text::timestamptz, $2, $3)",
                    &[&timestamp, &namespace, &limit],
                )
                .await?;
            row.get(0)
        }
        Commands::Conflicts { namespace } => {
            let row = client
                .query_one("SELECT mind.find_conflicts($1)", &[&namespace])
                .await?;
            row.get(0)
        }
        Commands::Promote {
            chunk_ids,
            summary,
            r#type,
            title,
            confidence,
            namespace,
        } => {
            let row = client
                .query_one(
                    "SELECT mind.promote_chunks($1, $2, $3::text::mind.memory_type, $4, $5, $6, NULL, 'qm-cli')",
                    &[&chunk_ids, &summary, &r#type, &title, &confidence, &namespace],
                )
                .await?;
            row.get(0)
        }
        Commands::InitDb { .. }
        | Commands::Ui
        | Commands::Setup
        | Commands::Mcp
        | Commands::Http
        | Commands::Worker { .. }
        | Commands::Ingest { .. }
        | Commands::Context { .. }
        | Commands::Roots { .. }
        | Commands::Profile { .. }
        | Commands::Memory { .. }
        | Commands::Sessions { .. }
        | Commands::Intent { .. }
        | Commands::ForgetOrigin { .. }
        | Commands::Search { .. } => unreachable!(),
        Commands::Doctor { namespace } => {
            let row = client
                .query_one("SELECT mind.doctor($1)", &[&namespace])
                .await?;
            row.get(0)
        }
        Commands::Repair { apply } => {
            let row = client
                .query_one("SELECT mind.repair($1)", &[&apply])
                .await?;
            row.get(0)
        }
        Commands::UpsertOwner {
            id,
            name,
            kind,
            description,
        } => {
            let row = client
                .query_one(
                    "SELECT mind.upsert_owner($1, $2, $3, $4)",
                    &[&id, &name, &kind, &description],
                )
                .await?;
            row.get(0)
        }
        Commands::ListOwners {
            kind,
            include_inactive,
        } => {
            let active_only = !include_inactive;
            let row = client
                .query_one("SELECT mind.list_owners($1, $2)", &[&kind, &active_only])
                .await?;
            row.get(0)
        }
        Commands::Stats { namespace } => {
            let row = client
                .query_one("SELECT mind.stats($1)", &[&namespace])
                .await?;
            row.get(0)
        }
    };

    println!("{}", serde_json::to_string_pretty(&result)?);
    Ok(())
}
