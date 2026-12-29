defmodule Foresight.Repo.Migrations.CreateUsageLog do
  use Ecto.Migration

  # The durable usage log: one row per chargeable call (LLM call, remote
  # embedding), written by Foresight.Usage.Log outside the caller's transaction.
  # A tenant table, like audit_log: a Mode C tenant's banks log into that tenant's
  # schema, everything else into the default one. `entry` keeps the full normalized
  # usage entry so fields added later are not lost before they get a column. Raw
  # DDL is schema-qualified with prefix() so the provisioner lands it in each
  # tenant schema.
  def up do
    schema = ~s("#{prefix() || "public"}")

    execute("""
    CREATE TABLE IF NOT EXISTS #{schema}.usage_log (
      id uuid PRIMARY KEY,
      occurred_at timestamptz NOT NULL,
      bank_id text,
      tenant_id text,
      operation text,
      origin text,
      job text,
      mode text,
      kind text,
      role text,
      provider text,
      model text,
      input_tokens bigint NOT NULL DEFAULT 0,
      output_tokens bigint NOT NULL DEFAULT 0,
      total_tokens bigint NOT NULL DEFAULT 0,
      key_source text,
      request_id text,
      status text,
      entry jsonb
    )
    """)

    execute(
      "CREATE INDEX IF NOT EXISTS usage_log_bank_occurred_idx ON #{schema}.usage_log (bank_id, occurred_at)"
    )

    execute(
      "CREATE INDEX IF NOT EXISTS usage_log_occurred_idx ON #{schema}.usage_log (occurred_at)"
    )
  end

  def down do
    schema = ~s("#{prefix() || "public"}")
    execute("DROP TABLE IF EXISTS #{schema}.usage_log")
  end
end
