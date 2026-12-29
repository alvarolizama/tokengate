# Production seed — the OPTIONAL admin bootstrap.
#
# Evaluated by `Tokengate.Release.seed/0`, which `docker/entrypoint.sh` runs on
# every container boot via `Tokengate.Release.setup/0`. Two consequences:
#
#   1. It MUST stay idempotent (it runs on every deploy, not once).
#   2. It MUST NOT create demo data. Everything else under priv/repo/ is
#      development-only: `seeds.exs` (local demo dataset, `mix ecto.setup`) and
#      `demo_seeds.exs` (`mix ecto.demo`). Both create users whose password is
#      public in this repository.
#
#      The single exception is the SmartRouter catalog at the tail of this file:
#      the singleton config row plus its use-case presets. That is operator
#      configuration, not demo data — the router is created DISABLED and the
#      presets bind no models, so nothing routes and no subject is created.
#
# Setting TOKENGATE_ADMIN_PASSWORD is the opt-in: with it the boot creates the
# admin, so an unattended deploy (or an instance that is already public) is
# claimed from the start. Without it NOTHING is created — the instance boots
# with zero users and `/` sends the owner to `/onboarding`, where the first
# account created becomes the global admin. That is the default on purpose:
# falling back to a password hardcoded in a public repository is exactly how a
# production instance ends up with a known-credential admin.
#
# TOKENGATE_ADMIN_EMAIL defaults to admin@tokengate.local. An existing admin is
# left untouched by the bootstrap above.
#
# Break-glass password override: when BOTH TOKENGATE_RESET_PASSWORD_EMAIL (the
# user's email) and TOKENGATE_RESET_PASSWORD (the new password) are set, that
# user's password is replaced on boot — the way to recover a locked-out account
# from the deploy environment. The new password obeys the same complexity rules
# as the admin forms (12-72 chars, a letter and a digit); an invalid one is
# reported and IGNORED (boot continues with the password untouched) so a wrong
# recovery var can never block a deploy. Idempotent: if the user already
# authenticates with that password nothing is written, so a deploy does not
# revoke live sessions.
# Unset both once the recovery is done.

alias Tokengate.Accounts

# Changeset messages are templates (`should be at least %{count}…`): fill in
# their placeholders so the boot log states the rule instead of the raw tuple.
# Never include the submitted value — these messages end up in the deploy log.
# Accepts both shapes this file sees: `changeset.errors` (`{field, {msg, opts}}`)
# and `Keyword.get_values(changeset.errors, :password)` (`{msg, opts}`).
humanize_errors = fn errors ->
  interpolate = fn message, opts ->
    Regex.replace(~r/%{(\w+)}/, message, fn _, key ->
      opts |> Keyword.get(String.to_existing_atom(key), "") |> to_string()
    end)
  end

  errors
  |> Enum.map(fn
    {field, {message, opts}} when is_atom(field) -> "#{field} #{interpolate.(message, opts)}"
    {message, opts} when is_binary(message) -> interpolate.(message, opts)
  end)
  |> Enum.join(", ")
end

admin_email = System.get_env("TOKENGATE_ADMIN_EMAIL") || "admin@tokengate.local"
admin_password = System.get_env("TOKENGATE_ADMIN_PASSWORD")

cond do
  admin_password in [nil, ""] ->
    IO.puts("""
    [seeds_prod] TOKENGATE_ADMIN_PASSWORD is not set — no admin created.

      The instance keeps whatever users it has (a fresh one boots with none)
      and `/` sends the visitor to /onboarding, where the first account
      becomes the global admin. Set TOKENGATE_ADMIN_PASSWORD (and optionally
      TOKENGATE_ADMIN_EMAIL) to bootstrap the admin from here instead.
    """)

  existing = Accounts.get_user_by_email(admin_email) ->
    IO.puts("[seeds_prod] admin user #{existing.email} already exists — left untouched")

  true ->
    case Accounts.admin_create_user(%{
           email: admin_email,
           name: "Admin",
           password: admin_password,
           global_role: "admin",
           status: "active"
         }) do
      {:ok, user} ->
        IO.puts("[seeds_prod] seeded admin user: #{user.email}")

      # Bootstrap only: an invalid value is reported and IGNORED so the deploy
      # still lands (the owner can sign in through /onboarding instead).
      {:error, changeset} ->
        IO.puts(
          "[seeds_prod] admin NOT created — TOKENGATE_ADMIN_PASSWORD/TOKENGATE_ADMIN_EMAIL " <>
            "rejected: #{humanize_errors.(changeset.errors)}. Boot continues; fix the vars " <>
            "(a password is 12-72 characters with at least one letter and one digit) " <>
            "or leave TOKENGATE_ADMIN_PASSWORD unset to onboard from /onboarding."
        )
    end
end

# ---------------------------------------------------------------------------
# Break-glass password override
# ---------------------------------------------------------------------------
# TOKENGATE_RESET_PASSWORD_EMAIL names the account; TOKENGATE_RESET_PASSWORD
# carries the replacement. Both are required: either one alone is a no-op.
case Tokengate.Release.reset_password_from_env() do
  {:ok, :skipped} ->
    :ok

  {:ok, {:unchanged, email}} ->
    IO.puts(
      "[seeds_prod] password for #{email} already matches TOKENGATE_RESET_PASSWORD — left untouched"
    )

  {:ok, {:reset, email}} ->
    IO.puts("[seeds_prod] password reset for #{email}")

  {:error, {:user_not_found, email}} ->
    IO.puts(
      "[seeds_prod] TOKENGATE_RESET_PASSWORD_EMAIL=#{email} matches no user — nothing reset"
    )

  {:error, {:invalid_password, email, errors, length}} ->
    # Break-glass only: an invalid value is reported and IGNORED — it must never
    # take the boot down (a deploy has to land even when this recovery var is
    # wrong). The received length (never the value) tells a short typo apart
    # from a value the deploy platform mangled (`$` expansion, newline).
    IO.puts(
      "[seeds_prod] TOKENGATE_RESET_PASSWORD for #{email} ignored — " <>
        "#{humanize_errors.(errors)} (the container received #{length} character(s)); " <>
        "password NOT changed, boot continues. A password is 12-72 characters with at " <>
        "least one letter and one digit. Fix the var in the deploy environment or unset " <>
        "TOKENGATE_RESET_PASSWORD_EMAIL and TOKENGATE_RESET_PASSWORD."
    )
end

# ---------------------------------------------------------------------------
# SmartRouter — singleton config + shipped use-case presets
# ---------------------------------------------------------------------------
# Runs AFTER `migrate/0` (`Release.setup/0` order: create → migrate → seed), and
# both calls are idempotent by design: the config row is pinned to one id
# (`ON CONFLICT DO NOTHING`) and a preset whose key already exists is never
# overwritten, so operator edits survive every deploy. The router is created
# DISABLED and the presets bind no models: nothing routes and no subject is
# created.
_config = Tokengate.SmartRouter.Config.ensure!()
%{inserted: presets_inserted} = Tokengate.SmartRouter.Presets.ensure_all!()

if presets_inserted > 0 do
  IO.puts("[seeds_prod] seeded #{presets_inserted} SmartRouter use-case presets")
end
