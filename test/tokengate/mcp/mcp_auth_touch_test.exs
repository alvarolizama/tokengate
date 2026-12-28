defmodule Tokengate.MCP.AuthTouchTest do
  @moduledoc """
  A9 — the `last_used_at` throttle of `Tokengate.MCP.Auth`.

  The throttle decides against the struct the cache returned, so a write that
  does not RE-STAMP the cached entry turns "one row per minute" into one
  `UPDATE mcp_api_keys` per request: the cached struct keeps the stamp it had
  at load time (nil on the very first read) and every following hit re-pays the
  write. These tests pin the write COUNT, not the timing.
  """

  use Tokengate.DataCase, async: false

  alias Tokengate.Accounts
  alias Tokengate.MCP
  alias Tokengate.MCP.ApiKey
  alias Tokengate.MCP.Auth

  @key_cache_ms 60_000

  setup do
    # The throttle only regresses on a cache HIT: pin the key TTL so the test
    # cannot silently degrade into a per-request DB reload.
    previous = Application.get_env(:tokengate, :mcp_key_cache_ms)
    Application.put_env(:tokengate, :mcp_key_cache_ms, @key_cache_ms)
    Tokengate.Cache.invalidate_all()

    on_exit(fn ->
      if previous do
        Application.put_env(:tokengate, :mcp_key_cache_ms, previous)
      else
        Application.delete_env(:tokengate, :mcp_key_cache_ms)
      end

      Tokengate.Cache.invalidate_all()
    end)

    {:ok, user} =
      Accounts.register_user(%{
        "email" => "mcp-touch-#{System.unique_integer([:positive])}@example.com",
        "name" => "MCP Touch User",
        "password" => "ValidPassword123"
      })

    {:ok, key, token} =
      MCP.create_api_key(
        %{
          "name" => "touch-#{System.unique_integer([:positive])}",
          "scopes" => ["read"]
        },
        user
      )

    %{user: user, key: key, token: token}
  end

  describe "the last_used_at throttle" do
    test "resolving the same token three times inside the grace pays ONE update",
         %{token: token, key: key} do
      {first, first_writes} = capture_updates(fn -> Auth.resolve(token) end)
      assert {:ok, subject} = first
      assert subject.key_id == key.id

      # Fresh key: the first resolution stamps the row once.
      assert first_writes == 1

      # The cached entry must carry the stamp that was just written, or these
      # two hits re-pay the UPDATE the throttle exists to avoid.
      {second, second_writes} = capture_updates(fn -> Auth.resolve(token) end)
      assert {:ok, _} = second
      assert second_writes == 0

      {third, third_writes} = capture_updates(fn -> Auth.resolve(token) end)
      assert {:ok, _} = third
      assert third_writes == 0

      assert %ApiKey{last_used_at: %DateTime{}} = Repo.get!(ApiKey, key.id)
    end

    test "an invalidation (revocation) is never resurrected by the stamp update",
         %{token: token, key: key, user: user} do
      assert {:ok, _} = Auth.resolve(token)

      {:ok, _} = MCP.revoke_api_key(key, user)

      # The entry died with the revocation: resolving now must read the row and
      # answer invalid, and the stamp update must not have re-inserted anything.
      {result, writes} = capture_updates(fn -> Auth.resolve(token) end)

      assert result == :error
      assert writes == 0
    end
  end

  ## Helpers ---------------------------------------------------------------

  # Runs `fun` counting the `UPDATE mcp_api_keys` statements it issued. The
  # telemetry handler runs in the process that executes the query, so every
  # statement lands in this mailbox before `fun` returns.
  defp capture_updates(fun) do
    parent = self()
    ref = make_ref()
    handler_id = {__MODULE__, ref}

    :telemetry.attach(
      handler_id,
      [:tokengate, :repo, :query],
      fn _event, _measurements, meta, _config ->
        if update_of_mcp_api_keys?(meta) do
          send(parent, {:mcp_key_update, ref})
        end
      end,
      nil
    )

    result =
      try do
        fun.()
      after
        :telemetry.detach(handler_id)
      end

    {result, drain_updates(ref, 0)}
  end

  defp update_of_mcp_api_keys?(meta) do
    meta[:source] == "mcp_api_keys" and is_binary(meta[:query]) and
      String.starts_with?(String.upcase(meta[:query]), "UPDATE")
  end

  defp drain_updates(ref, acc) do
    receive do
      {:mcp_key_update, ^ref} -> drain_updates(ref, acc + 1)
    after
      0 -> acc
    end
  end
end
