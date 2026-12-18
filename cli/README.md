# QuixiMind Native Rust CLI (`qm`)

First-party single-binary Rust CLI (`qm`) speaking directly to QuixiMind over the PostgreSQL port (`quiximind_app`, RLS-enforced) with zero duplicated cognitive logic.

## Build & Run

```bash
cd cli
cargo build --release
export DATABASE_URL="postgres://quiximind_app:quiximind_app@127.0.0.1:5439/quiximind"
export QUIXIMIND_TENANT_ID="default"

./target/release/qm init-db
./target/release/qm doctor
./target/release/qm repair --apply
./target/release/qm stats
./target/release/qm remember "Project Helios launches October 12." --title "Helios Launch" --alias "Sun Room"
./target/release/qm recall "Sun Room"
./target/release/qm search-sources "embeddinggemma"
./target/release/qm find-symbol computeScore --language typescript
./target/release/qm evidence <memory-uuid> supports "email:2026-09-05" --trust 0.95
./target/release/qm history <memory-uuid>
./target/release/qm subgraph <memory-uuid> --depth 2
./target/release/qm record-turn sess_1 "We should standardize on Postgres 16." --pin
./target/release/qm desk-list sess_1
./target/release/qm mint-token alice@acme.com --role reader --deny-prefix "secret/"
```
