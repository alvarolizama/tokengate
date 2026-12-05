defmodule Tokengate.Proxy.DecisionsTest do
  # Pure wire selection: no DB, no upstream.
  use ExUnit.Case, async: true

  alias Tokengate.Proxy.Decisions

  # The oMLX case: a local OpenAI-compatible host that serves its decision
  # model at /v1/systemone (TypeSafe System One), declared as a CUSTOM row.
  @omlx %{
    "key" => "omlx",
    "dialect" => "openai",
    "base_url" => "http://127.0.0.1:8000/v1",
    "capabilities" => ["llm", "decision"]
  }

  describe "systemone?/1" do
    test "a catalog key decides the wire: code, not row data" do
      assert Decisions.systemone?(%{"key" => "typesafe"})
      assert Decisions.systemone?(%{"key" => "openrouter"})
      # Alibaba Token Plan serves its decision model in compatible-mode,
      # protocol TypeSafe System One.
      assert Decisions.systemone?(%{"key" => "alibaba-token-plan"})
      assert Decisions.systemone?(%{"key" => "alibaba-token-plan-cn"})

      refute Decisions.systemone?(%{"key" => "openai"})
      refute Decisions.systemone?(%{"key" => "vercel"})

      # Fireworks also serves /systemone, but in the OpenAI shape: its code
      # entry wins over the path, so the request still passes through verbatim.
      refute Decisions.systemone?(%{
               "key" => "fireworks-ai",
               "path_overrides" => %{"decisions" => "/systemone"}
             })
    end

    test "a custom host declares the System One wire with its decisions path" do
      # No override: the generic /decisions passthrough.
      refute Decisions.systemone?(@omlx)

      # The operator points the decisions path at /systemone: translate.
      assert Decisions.systemone?(put_in(@omlx["path_overrides"], %{"decisions" => "/systemone"}))

      # A path on another host declares the same wire.
      assert Decisions.systemone?(
               put_in(@omlx["path_overrides"], %{
                 "decisions" => "http://127.0.0.1:8000/v1/systemone"
               })
             )

      # Any other path stays the OpenAI passthrough.
      refute Decisions.systemone?(
               put_in(@omlx["path_overrides"], %{"decisions" => "/v1/decisions"})
             )
    end

    test "a Provider struct (atom keys) reads the same as a routing-cache map" do
      provider =
        Map.new(@omlx, fn {key, value} -> {String.to_existing_atom(key), value} end)
        |> Map.put(:path_overrides, %{"decisions" => "/systemone"})

      assert Decisions.systemone?(provider)
    end

    # ------------------------------------------------------------------
    # The explicit row value wins over code and path alike.
    # ------------------------------------------------------------------

    test "row > code: an explicit row value overrides the catalog shape" do
      # codes :openai (openai, vercel, fireworks-ai): the row flips to System One
      for key <- ["openai", "vercel", "fireworks-ai"] do
        assert Decisions.systemone?(%{
                 "key" => key,
                 "decisions_shape" => "systemone"
               })
      end

      # codes :systemone: the row flips back to the OpenAI passthrough
      for key <- ["typesafe", "openrouter", "alibaba-token-plan", "alibaba-token-plan-cn"] do
        refute Decisions.systemone?(%{
                 "key" => key,
                 "decisions_shape" => "openai"
               })
      end
    end

    test "row > path: a custom host declares the wire without typing a /systemone path" do
      # The oMLX host with no override: the row IS the wire now.
      assert Decisions.systemone?(Map.put(@omlx, "decisions_shape", "systemone"))

      # ...and it can force the OpenAI passthrough even with a /systemone path:
      refute Decisions.systemone?(
               Map.merge(@omlx, %{
                 "path_overrides" => %{"decisions" => "/systemone"},
                 "decisions_shape" => "openai"
               })
             )
    end

    test "row > code AND > path together" do
      # Code says System One (typesafe) and the path agrees — the row still wins.
      refute Decisions.systemone?(%{
               "key" => "typesafe",
               "decisions_shape" => "openai",
               "path_overrides" => %{"decisions" => "/systemone"}
             })

      # Code says :openai AND the path would infer System One — the row wins both.
      assert Decisions.systemone?(
               Map.merge(@omlx, %{
                 "path_overrides" => %{"decisions" => "/systemone"},
                 "decisions_shape" => "systemone"
               })
             )
    end

    test "nil (absent) row value inherits: code, then path, as always" do
      refute Decisions.systemone?(Map.put(@omlx, "decisions_shape", nil))
      assert Decisions.systemone?(Map.put(%{"key" => "typesafe"}, "decisions_shape", nil))

      # Atom-keyed nil (a Provider struct before the operator picks) too.
      refute Decisions.systemone?(%{
               key: nil,
               decisions_shape: nil,
               base_url: "https://x.example.com/v1"
             })
    end

    test "an unknown row value does not trip the wire" do
      refute Decisions.systemone?(Map.put(@omlx, "decisions_shape", "jev"))
    end
  end
end
