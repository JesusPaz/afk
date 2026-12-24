CREATE TABLE IF NOT EXISTS push_tokens (
    client_id text PRIMARY KEY REFERENCES clients(id) ON DELETE CASCADE,
    token text NOT NULL UNIQUE,
    sandbox boolean NOT NULL,
    updated_at timestamptz NOT NULL DEFAULT now()
);
