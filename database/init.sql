-- AI Email Assistant - Database Initialization (Harmonized with SQLAlchemy & Alembic)

CREATE EXTENSION IF NOT EXISTS "pg_trgm";

-- ============================================================
-- Lookup Tables
-- ============================================================
CREATE TABLE IF NOT EXISTS sentiment_options (
    id         SMALLSERIAL PRIMARY KEY,
    value      VARCHAR(20) NOT NULL UNIQUE,
    label      VARCHAR(50) NOT NULL,
    color      VARCHAR(30),
    sort_order SMALLINT DEFAULT 0
);

CREATE TABLE IF NOT EXISTS priority_options (
    id         SMALLSERIAL PRIMARY KEY,
    value      VARCHAR(20) NOT NULL UNIQUE,
    label      VARCHAR(50) NOT NULL,
    color      VARCHAR(30),
    score      SMALLINT,
    sort_order SMALLINT DEFAULT 0
);

CREATE TABLE IF NOT EXISTS category_options (
    id          SMALLSERIAL PRIMARY KEY,
    value       VARCHAR(50) NOT NULL UNIQUE,
    label       VARCHAR(50) NOT NULL,
    description TEXT,
    sort_order  SMALLINT DEFAULT 0
);

CREATE TABLE IF NOT EXISTS allowed_domains (
    id         SERIAL PRIMARY KEY,
    domain     VARCHAR(255) NOT NULL UNIQUE,
    is_active  BOOLEAN NOT NULL DEFAULT TRUE,
    notes      VARCHAR(500),
    created_at TIMESTAMPTZ DEFAULT NOW()
);

-- ============================================================
-- Users & Security
-- ============================================================
CREATE TABLE IF NOT EXISTS users (
    id                 SERIAL PRIMARY KEY,
    email              VARCHAR(255) NOT NULL UNIQUE,
    username           VARCHAR(100) NOT NULL UNIQUE,
    full_name          VARCHAR(255),
    hashed_password    VARCHAR(255) NOT NULL,
    role               VARCHAR(20) NOT NULL DEFAULT 'employee',
    is_active          BOOLEAN DEFAULT TRUE,
    last_login_at      TIMESTAMPTZ,
    failed_login_count INTEGER DEFAULT 0,
    locked_until       TIMESTAMPTZ,
    created_at         TIMESTAMPTZ DEFAULT NOW(),
    updated_at         TIMESTAMPTZ DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_users_email ON users (email);
CREATE INDEX IF NOT EXISTS idx_users_username ON users (username);

CREATE TABLE IF NOT EXISTS user_sessions (
    id            SERIAL PRIMARY KEY,
    user_id       INTEGER NOT NULL UNIQUE REFERENCES users(id) ON DELETE CASCADE,
    refresh_token VARCHAR(512) NOT NULL UNIQUE,
    ip_address    VARCHAR(45),
    user_agent    VARCHAR(512),
    is_active     BOOLEAN DEFAULT TRUE,
    expires_at    TIMESTAMPTZ NOT NULL,
    last_used_at  TIMESTAMPTZ,
    revoked_at    TIMESTAMPTZ,
    created_at    TIMESTAMPTZ DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_user_sessions_user_id ON user_sessions (user_id);
CREATE INDEX IF NOT EXISTS idx_user_sessions_token ON user_sessions (refresh_token);

CREATE TABLE IF NOT EXISTS audit_logs (
    id            SERIAL PRIMARY KEY,
    user_id       INTEGER REFERENCES users(id) ON DELETE SET NULL,
    action        VARCHAR(100) NOT NULL,
    resource_type VARCHAR(50),
    resource_id   INTEGER,
    ip_address    VARCHAR(45),
    user_agent    VARCHAR(512),
    status        VARCHAR(20) DEFAULT 'success',
    details       JSONB,
    created_at    TIMESTAMPTZ DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_audit_logs_action ON audit_logs (action);
CREATE INDEX IF NOT EXISTS idx_audit_logs_created_at ON audit_logs (created_at);

CREATE TABLE IF NOT EXISTS api_request_logs (
    id               SERIAL PRIMARY KEY,
    user_id          INTEGER REFERENCES users(id) ON DELETE SET NULL,
    method           VARCHAR(10),
    path             VARCHAR(512),
    query_params     TEXT,
    status_code      INTEGER,
    response_time_ms INTEGER,
    ip_address       VARCHAR(45),
    user_agent       VARCHAR(512),
    error_detail     TEXT,
    created_at       TIMESTAMPTZ DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_api_request_logs_path ON api_request_logs (path);
CREATE INDEX IF NOT EXISTS idx_api_request_logs_status ON api_request_logs (status_code);
CREATE INDEX IF NOT EXISTS idx_api_request_logs_created_at ON api_request_logs (created_at);

-- ============================================================
-- Email Integrations (OAuth tokens for Gmail / Outlook)
-- ============================================================
CREATE TABLE IF NOT EXISTS email_integrations (
    id            SERIAL PRIMARY KEY,
    provider      VARCHAR(20) NOT NULL CHECK (provider IN ('gmail', 'outlook')),
    email_address VARCHAR(255) NOT NULL UNIQUE,
    access_token  TEXT,
    refresh_token TEXT,
    token_expiry  TIMESTAMPTZ,
    is_active     BOOLEAN DEFAULT TRUE,
    created_at    TIMESTAMPTZ DEFAULT NOW(),
    updated_at    TIMESTAMPTZ DEFAULT NOW()
);

-- ============================================================
-- Emails
-- ============================================================
CREATE TABLE IF NOT EXISTS emails (
    id              SERIAL PRIMARY KEY,
    message_id      VARCHAR(512) UNIQUE NOT NULL,
    integration_id  INTEGER REFERENCES email_integrations(id) ON DELETE SET NULL,
    subject         TEXT NOT NULL DEFAULT '(no subject)',
    sender_name     VARCHAR(255),
    sender_email    VARCHAR(255) NOT NULL,
    recipient_email VARCHAR(255),
    body_plain      TEXT,
    body_html       TEXT,
    body_clean      TEXT,
    received_at     TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    processed_at    TIMESTAMPTZ,
    is_read         BOOLEAN DEFAULT FALSE,
    is_archived     BOOLEAN DEFAULT FALSE,
    thread_id       VARCHAR(512),
    created_at      TIMESTAMPTZ DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_emails_received_at  ON emails (received_at DESC);
CREATE INDEX IF NOT EXISTS idx_emails_sender       ON emails (sender_email);
CREATE INDEX IF NOT EXISTS idx_emails_is_read      ON emails (is_read);
CREATE INDEX IF NOT EXISTS idx_emails_body_trgm    ON emails USING gin (body_clean gin_trgm_ops);

-- ============================================================
-- Email Analyses (AI Results)
-- ============================================================
CREATE TABLE IF NOT EXISTS email_analyses (
    id                  SERIAL PRIMARY KEY,
    email_id            INTEGER NOT NULL REFERENCES emails(id) ON DELETE CASCADE UNIQUE,
    sentiment           VARCHAR(20),
    sentiment_score     NUMERIC(5,4),
    primary_emotion     VARCHAR(50),
    emotions_json       JSONB DEFAULT '[]',
    category            VARCHAR(50),
    category_confidence NUMERIC(4,3),
    priority            VARCHAR(20),
    priority_score      SMALLINT,
    ai_summary          TEXT,
    suggested_reply     TEXT,
    routed_to           VARCHAR(100),
    routing_reason      TEXT,
    model_version       VARCHAR(50),
    processing_time_ms  INTEGER,
    created_at          TIMESTAMPTZ DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_analyses_sentiment ON email_analyses (sentiment);
CREATE INDEX IF NOT EXISTS idx_analyses_priority  ON email_analyses (priority);
CREATE INDEX IF NOT EXISTS idx_analyses_category  ON email_analyses (category);

-- ============================================================
-- Notifications
-- ============================================================
CREATE TABLE IF NOT EXISTS notifications (
    id          SERIAL PRIMARY KEY,
    email_id    INTEGER REFERENCES emails(id) ON DELETE CASCADE,
    type        VARCHAR(50) NOT NULL,
    title       VARCHAR(255) NOT NULL,
    message     TEXT,
    is_read     BOOLEAN DEFAULT FALSE,
    created_at  TIMESTAMPTZ DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_notifications_is_read ON notifications (is_read);

-- ============================================================
-- Email Replies
-- ============================================================
CREATE TABLE IF NOT EXISTS email_replies (
    id               SERIAL PRIMARY KEY,
    email_id         INTEGER NOT NULL REFERENCES emails(id) ON DELETE CASCADE,
    subject          TEXT,
    body             TEXT NOT NULL,
    attachments_json JSONB DEFAULT '[]',
    is_draft         BOOLEAN DEFAULT TRUE,
    sent_at          TIMESTAMPTZ,
    created_at       TIMESTAMPTZ DEFAULT NOW()
);

-- ============================================================
-- Response Tracker (SLA)
-- ============================================================
CREATE TABLE IF NOT EXISTS email_response_tracker (
    id                     SERIAL PRIMARY KEY,
    email_id               INTEGER NOT NULL UNIQUE REFERENCES emails(id) ON DELETE CASCADE,
    reply_id               INTEGER REFERENCES email_replies(id) ON DELETE SET NULL,
    responded_by_user_id   INTEGER,
    status                 VARCHAR(20) DEFAULT 'pending',
    first_response_minutes INTEGER,
    escalated_to           VARCHAR(100),
    sla_breach             BOOLEAN DEFAULT FALSE,
    notes                  TEXT,
    created_at             TIMESTAMPTZ DEFAULT NOW(),
    updated_at             TIMESTAMPTZ DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_tracker_status ON email_response_tracker (status);
