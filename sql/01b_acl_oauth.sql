-- ============================================================================
-- QuixiMind — 01b: Team Principals, Per-Member ACLs & OAuth Bearer Tokens
-- ============================================================================
-- Every table carries `tenant_id` and is protected by forced RLS (sql/07_rls.sql).
-- When `mind.current_principal()` is NULL (local single-user / tenant-owner mode),
-- `mind.can_access_*` returns TRUE so local workflows remain zero-friction.
-- When a principal IS bound via `mind.set_context(tenant, principal)` or OAuth,
-- namespace and URI-prefix ACLs are strictly enforced inside SQL.
-- ============================================================================

CREATE TABLE IF NOT EXISTS mind.principals (
    id                  UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    tenant_id           TEXT NOT NULL DEFAULT mind.current_tenant(),
    subject             TEXT NOT NULL,
    role                TEXT NOT NULL DEFAULT 'writer'
                        CHECK (role IN ('admin', 'writer', 'reader')),
    allowed_namespaces  TEXT[] NOT NULL DEFAULT ARRAY['*'],
    denied_uri_prefixes TEXT[] NOT NULL DEFAULT '{}',
    active              BOOLEAN NOT NULL DEFAULT TRUE,
    metadata            JSONB NOT NULL DEFAULT '{}'::jsonb,
    created_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (tenant_id, id),
    UNIQUE (tenant_id, subject)
);

CREATE TABLE IF NOT EXISTS mind.oauth_tokens (
    id            UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    tenant_id     TEXT NOT NULL DEFAULT mind.current_tenant(),
    principal_id  UUID NOT NULL,
    token_hash    TEXT NOT NULL UNIQUE CHECK (token_hash ~ '^[0-9a-f]{64}$'),
    label         TEXT NOT NULL DEFAULT '',
    scopes        TEXT[] NOT NULL DEFAULT ARRAY['read', 'write'],
    expires_at    TIMESTAMPTZ,
    revoked_at    TIMESTAMPTZ,
    last_used_at  TIMESTAMPTZ,
    created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
    FOREIGN KEY (tenant_id, principal_id) REFERENCES mind.principals(tenant_id, id) ON DELETE CASCADE
);

CREATE INDEX IF NOT EXISTS idx_principals_tenant_subject
    ON mind.principals (tenant_id, subject);
CREATE INDEX IF NOT EXISTS idx_oauth_tokens_tenant_principal
    ON mind.oauth_tokens (tenant_id, principal_id);
CREATE INDEX IF NOT EXISTS idx_oauth_tokens_hash_active
    ON mind.oauth_tokens (token_hash) WHERE revoked_at IS NULL;

-- Check if the bound principal can access a given namespace
CREATE OR REPLACE FUNCTION mind.can_access_namespace(p_namespace TEXT)
RETURNS BOOLEAN LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_pid UUID := mind.current_principal();
    v_p   mind.principals%ROWTYPE;
BEGIN
    IF v_pid IS NULL THEN
        RETURN TRUE; -- local / tenant-owner mode
    END IF;

    SELECT * INTO v_p
    FROM mind.principals
    WHERE tenant_id = mind.current_tenant()
      AND id = v_pid
      AND active = TRUE;

    IF NOT FOUND THEN
        RETURN FALSE; -- fail closed if principal is inactive or missing
    END IF;

    IF v_p.role = 'admin' OR '*' = ANY(v_p.allowed_namespaces) THEN
        RETURN TRUE;
    END IF;

    RETURN COALESCE(p_namespace, 'default') = ANY(v_p.allowed_namespaces);
END;
$$;

-- Check if the bound principal can access a given source URI
CREATE OR REPLACE FUNCTION mind.can_access_uri(p_uri TEXT)
RETURNS BOOLEAN LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_pid    UUID := mind.current_principal();
    v_denied TEXT[];
    v_role   TEXT;
    v_prefix TEXT;
BEGIN
    IF v_pid IS NULL THEN
        RETURN TRUE;
    END IF;

    SELECT role, denied_uri_prefixes INTO v_role, v_denied
    FROM mind.principals
    WHERE tenant_id = mind.current_tenant()
      AND id = v_pid
      AND active = TRUE;

    IF NOT FOUND THEN
        RETURN FALSE;
    END IF;

    IF v_role = 'admin' THEN
        RETURN TRUE;
    END IF;

    FOREACH v_prefix IN ARRAY COALESCE(v_denied, '{}') LOOP
        IF v_prefix <> '' AND left(COALESCE(p_uri, ''), length(v_prefix)) = v_prefix THEN
            RETURN FALSE;
        END IF;
    END LOOP;

    RETURN TRUE;
END;
$$;

-- Mint a principal (upsert) and a bearer token, returning the raw token ONCE.
-- Only the SHA-256 hash is stored in mind.oauth_tokens.
CREATE OR REPLACE FUNCTION mind.mint_token(
    p_subject             TEXT,
    p_role                TEXT DEFAULT 'writer',
    p_allowed_namespaces  TEXT[] DEFAULT ARRAY['*'],
    p_denied_uri_prefixes TEXT[] DEFAULT '{}',
    p_scopes              TEXT[] DEFAULT ARRAY['read', 'write'],
    p_ttl_hours           INT DEFAULT 720,
    p_label               TEXT DEFAULT ''
) RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE
    v_tenant       TEXT := mind.current_tenant();
    v_principal_id UUID;
    v_raw_token    TEXT;
    v_token_hash   TEXT;
    v_token_id     UUID;
    v_expires_at   TIMESTAMPTZ;
BEGIN
    IF v_tenant IS NULL THEN
        RAISE EXCEPTION 'mind.tenant_id must be set before minting tokens';
    END IF;

    INSERT INTO mind.principals (tenant_id, subject, role, allowed_namespaces, denied_uri_prefixes, active)
    VALUES (v_tenant, p_subject, p_role, COALESCE(p_allowed_namespaces, ARRAY['*']), COALESCE(p_denied_uri_prefixes, '{}'), TRUE)
    ON CONFLICT (tenant_id, subject) DO UPDATE SET
        role                = EXCLUDED.role,
        allowed_namespaces  = EXCLUDED.allowed_namespaces,
        denied_uri_prefixes = EXCLUDED.denied_uri_prefixes,
        active              = TRUE,
        updated_at          = now()
    RETURNING id INTO v_principal_id;

    -- High-entropy bearer token built from two v4 UUIDs + clock entropy, SHA-256 hashed
    v_raw_token := 'qm_' || mind._sha256_hex(
        gen_random_uuid()::text || ':' || gen_random_uuid()::text || ':' || clock_timestamp()::text
    );
    v_token_hash := mind._sha256_hex(v_raw_token);
    v_expires_at := CASE WHEN p_ttl_hours IS NOT NULL AND p_ttl_hours > 0
                         THEN now() + make_interval(hours => p_ttl_hours)
                         ELSE NULL END;

    INSERT INTO mind.oauth_tokens (tenant_id, principal_id, token_hash, label, scopes, expires_at)
    VALUES (v_tenant, v_principal_id, v_token_hash, COALESCE(p_label, ''), COALESCE(p_scopes, ARRAY['read', 'write']), v_expires_at)
    RETURNING id INTO v_token_id;

    RETURN jsonb_build_object(
        'token', v_raw_token,
        'token_id', v_token_id,
        'tenant_id', v_tenant,
        'principal_id', v_principal_id,
        'subject', p_subject,
        'role', p_role,
        'scopes', p_scopes,
        'expires_at', v_expires_at
    );
END;
$$;

CREATE OR REPLACE FUNCTION mind.revoke_token(p_token_id UUID)
RETURNS BOOLEAN LANGUAGE plpgsql AS $$
DECLARE
    v_rows INT;
BEGIN
    UPDATE mind.oauth_tokens
    SET revoked_at = now()
    WHERE id = p_token_id AND revoked_at IS NULL;
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    RETURN v_rows > 0;
END;
$$;

-- Authenticate a raw Bearer token across tenants (SECURITY DEFINER so the HTTP
-- gateway can resolve tenant_id + principal_id before binding `mind.set_context`).
CREATE OR REPLACE FUNCTION mind.authenticate_token(p_raw_token TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = mind, pg_catalog, public AS $$
DECLARE
    v_hash TEXT;
    v_rec  RECORD;
BEGIN
    IF NULLIF(btrim(COALESCE(p_raw_token, '')), '') IS NULL THEN
        RETURN jsonb_build_object('authenticated', FALSE, 'reason', 'missing_token');
    END IF;

    v_hash := mind._sha256_hex(btrim(p_raw_token));

    SELECT
        t.id AS token_id,
        t.tenant_id,
        t.principal_id,
        t.scopes,
        t.expires_at,
        t.revoked_at,
        p.subject,
        p.role,
        p.allowed_namespaces,
        p.denied_uri_prefixes,
        p.active
    INTO v_rec
    FROM mind.oauth_tokens t
    JOIN mind.principals p ON p.tenant_id = t.tenant_id AND p.id = t.principal_id
    WHERE t.token_hash = v_hash;

    IF NOT FOUND THEN
        RETURN jsonb_build_object('authenticated', FALSE, 'reason', 'invalid_token');
    END IF;
    IF v_rec.revoked_at IS NOT NULL THEN
        RETURN jsonb_build_object('authenticated', FALSE, 'reason', 'revoked');
    END IF;
    IF v_rec.expires_at IS NOT NULL AND v_rec.expires_at <= now() THEN
        RETURN jsonb_build_object('authenticated', FALSE, 'reason', 'expired');
    END IF;
    IF NOT v_rec.active THEN
        RETURN jsonb_build_object('authenticated', FALSE, 'reason', 'principal_inactive');
    END IF;

    UPDATE mind.oauth_tokens SET last_used_at = now() WHERE id = v_rec.token_id;

    RETURN jsonb_build_object(
        'authenticated', TRUE,
        'tenant_id', v_rec.tenant_id,
        'principal_id', v_rec.principal_id,
        'subject', v_rec.subject,
        'role', v_rec.role,
        'scopes', v_rec.scopes,
        'allowed_namespaces', v_rec.allowed_namespaces,
        'denied_uri_prefixes', v_rec.denied_uri_prefixes
    );
END;
$$;
