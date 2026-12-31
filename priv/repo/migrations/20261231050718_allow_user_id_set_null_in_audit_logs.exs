defmodule Tokengate.Repo.Migrations.AllowUserIdSetNullInAuditLogs do
  @moduledoc """
  Lets `audit_logs_user_id_fkey` (`ON DELETE SET NULL`) do its job when a user
  is deleted without weakening append-only for anything else.

  Before this, `Accounts.delete_user/1` on any user with audit rows (anyone who
  ever logged in) failed with `P0001 audit_logs is append-only (op: UPDATE)`:
  the FK action issues an `UPDATE` to NULL `user_id` and the trigger rejected
  every `UPDATE`.  The function now allows ONLY that exact transition (`user_id`
  non-NULL → NULL, every other column byte-identical) coming from a nested
  trigger (`pg_trigger_depth() > 1`, i.e. the FK's `ON DELETE SET NULL` action
  inside its own trigger — a direct SQL `UPDATE` runs at depth 1 and is still
  rejected). All other updates and every `DELETE` still raise.
  """

  use Ecto.Migration

  def up do
    execute """
    CREATE OR REPLACE FUNCTION audit_logs_append_only() RETURNS trigger AS $$
    BEGIN
      IF TG_OP = 'UPDATE'
         AND pg_trigger_depth() > 1
         AND OLD.user_id IS NOT NULL
         AND NEW.user_id IS NULL
         AND (to_jsonb(NEW) - 'user_id') = (to_jsonb(OLD) - 'user_id') THEN
        RETURN NEW;
      END IF;
      RAISE EXCEPTION 'audit_logs is append-only (op: %)', TG_OP;
    END;
    $$ LANGUAGE plpgsql
    """
  end

  def down do
    execute """
    CREATE OR REPLACE FUNCTION audit_logs_append_only() RETURNS trigger AS $$
    BEGIN
      RAISE EXCEPTION 'audit_logs is append-only (op: %)', TG_OP;
    END;
    $$ LANGUAGE plpgsql
    """
  end
end
