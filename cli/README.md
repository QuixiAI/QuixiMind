# QuixiMind Native Rust CLI (`quiximind`)

First-party single-binary Rust CLI speaking directly to QuixiMind over the PostgreSQL port (`quiximind_app`, RLS-enforced) with zero duplicated cognitive logic.

## Build & Run

```bash
cd cli
cargo build --release
export DATABASE_URL="postgres://quiximind_app:quiximind_app@127.0.0.1:5439/quiximind"
export QUIXIMIND_TENANT_ID="default"

./target/release/quiximind doctor
./target/release/quiximind repair --apply
./target/release/quiximind stats
./target/release/quiximind remember "Project Helios launches October 12." --title "Helios Launch" --alias "Sun Room"
./target/release/quiximind recall "Sun Room"
./target/release/quiximind search-sources "embeddinggemma"
./target/release/quiximind find-symbol computeScore --language typescript
./target/release/quiximind evidence <memory-uuid> supports "email:2026-09-05" --trust 0.95
./target/release/quiximind history <memory-uuid>
./target/release/quiximind subgraph <memory-uuid> --depth 2
./target/release/quiximind record-turn sess_1 "We should standardize on Postgres 16." --pin
./target/release/quiximind desk-list sess_1
./target/release/quiximind mint-token alice@acme.com --role reader --deny-prefix "secret/"
```
