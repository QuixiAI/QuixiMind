# Prebuilt QuixiMind PostgreSQL + pgvector image with the mind.* cognitive ABI
# baked into /docker-entrypoint-initdb.d/ for zero-clone deployment:
#   docker run -d --name quiximind -p 127.0.0.1:5439:5432 \
#     -e POSTGRES_PASSWORD=quiximind \
#     -v quiximind-data:/var/lib/postgresql/data ghcr.io/quixiai/quiximind:latest
FROM pgvector/pgvector:pg16

LABEL org.opencontainers.image.source="https://github.com/QuixiAI/QuixiMind"
LABEL org.opencontainers.image.description="QuixiMind — pure-SQL cognitive memory kernel on PostgreSQL + pgvector"
LABEL org.opencontainers.image.licenses="MIT"

ENV POSTGRES_USER=quiximind \
    POSTGRES_DB=quiximind

COPY sql/*.sql /docker-entrypoint-initdb.d/
