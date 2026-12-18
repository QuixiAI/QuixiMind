use clap::{Parser, Subcommand};
use serde_json::{json, Value};
use tokio_postgres::NoTls;
use uuid::Uuid;

const EMBEDDED_SQL: &[(&str, &str)] = &[
    ("00_extensions_and_schema.sql", include_str!("../../sql/00_extensions_and_schema.sql")),
    ("01_tables.sql", include_str!("../../sql/01_tables.sql")),
    ("01b_acl_oauth.sql", include_str!("../../sql/01b_acl_oauth.sql")),
    ("02_indexes.sql", include_str!("../../sql/02_indexes.sql")),
    ("03_functions_write.sql", include_str!("../../sql/03_functions_write.sql")),
    ("03b_functions_recmem_desk.sql", include_str!("../../sql/03b_functions_recmem_desk.sql")),
    ("04_functions_read.sql", include_str!("../../sql/04_functions_read.sql")),
    ("05_functions_queues.sql", include_str!("../../sql/05_functions_queues.sql")),
    ("05b_functions_doctor.sql", include_str!("../../sql/05b_functions_doctor.sql")),
    ("06_views.sql", include_str!("../../sql/06_views.sql")),
    ("07_rls.sql", include_str!("../../sql/07_rls.sql")),
];

#[derive(Parser)]
#[command(
    name = "qm",
    version,
    about = "Native Rust CLI (qm) for QuixiMind's pure PostgreSQL cognitive ABI"
)]
struct Cli {
    #[arg(
        long,
        env = "DATABASE_URL",
        default_value = "postgres://quiximind_app:quiximind_app@127.0.0.1:5439/quiximind"
    )]
    database_url: String,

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

    let (client, connection) = tokio_postgres::connect(&cli.database_url, NoTls).await?;
    tokio::spawn(async move {
        if let Err(e) = connection.await {
            eprintln!("postgres connection error: {e}");
        }
    });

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
            query,
            limit,
            scope,
            namespace,
        } => {
            let opts = json!({ "limit": limit, "namespace": namespace, "scope": scope });
            let row = client
                .query_one("SELECT mind.recall($1, NULL, $2)", &[&query, &opts])
                .await?;
            row.get(0)
        }
        Commands::SearchSources {
            query,
            limit,
            language,
            source_kind,
            scope,
            namespace,
        } => {
            let opts = json!({
                "limit": limit,
                "namespace": namespace,
                "language": language,
                "source_kind": source_kind,
                "scope": scope,
            });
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
        } => {
            let row = client
                .query_one(
                    "SELECT mind.mint_token($1, $2, $3, $4, ARRAY['read','write'], $5)",
                    &[
                        &subject,
                        &role,
                        &allowed_namespaces,
                        &denied_prefixes,
                        &ttl_hours,
                    ],
                )
                .await?;
            row.get(0)
        }
        Commands::InitDb { .. } => unreachable!(),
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
