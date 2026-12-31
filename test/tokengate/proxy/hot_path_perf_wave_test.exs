defmodule Tokengate.Proxy.HotPathPerfWaveTest do
  @moduledoc """
  Regression tests for the WS3 hot-path performance wave (P1/P2/P3, PM-1,
  PM-3): byte-based token estimates, fast truncation, pre-encoded bodies,
  route-independent prompt pre-flight, snapshot-resolved classifier lane and
  direct-ETS StickyTracker clears.
  """

  use Tokengate.DataCase, async: false

  alias Tokengate.Proxy.{
    OpenAIAdapter,
    PromptOptimizer,
    RequestPayload,
    ResponseCache,
    TokenEstimator
  }

  alias Tokengate.Routing.StickyTracker
  alias Tokengate.SmartRouter.Classifier
  alias Tokengate.SmartRouterFixtures, as: F

  describe "P1 — TokenEstimator uses byte_size (O(1))" do
    test "estimate_text is ceil(bytes / 4) and never under-estimates UTF-8" do
      assert TokenEstimator.estimate_text("") == 0
      assert TokenEstimator.estimate_text("abcd") == 1
      assert TokenEstimator.estimate_text("abcde") == 2
      # 10 UTF-8 bytes vs 5 graphemes: conservative byte-based estimate.
      assert TokenEstimator.estimate_text("áéíóú") == 3
      assert TokenEstimator.estimate_text("áéíóú") >= ceil(String.length("áéíóú") / 4)
    end

    test "truncate fast path does not cut multibyte content that fits the grapheme budget" do
      # 40 emojis = 160 bytes but only 40 graphemes; max_tool_content is a
      # grapheme budget, so the fast path must NOT truncate just because bytes
      # exceed it.
      content = String.duplicate("🙂", 40)

      assert [%{"content" => ^content}] =
               PromptOptimizer.lazy_cleanup([%{"role" => "tool", "content" => content}],
                 max_tool_content: 100
               )
    end

    test "truncate still cuts when graphemes exceed the budget" do
      content = String.duplicate("🙂", 101)

      assert [%{"content" => trimmed}] =
               PromptOptimizer.lazy_cleanup([%{"role" => "tool", "content" => content}],
                 max_tool_content: 100
               )

      assert trimmed =~ "chars omitted"
      assert String.valid?(trimmed)
    end
  end

  describe "P2 — pre-encoded bodies and cache-key parity" do
    test "encode_body/1 and build_stream_body/1 match the legacy encoding byte-for-byte" do
      payload = %{
        "model" => "gpt-4o",
        "messages" => [%{"role" => "user", "content" => "hola"}],
        "temperature" => nil,
        "stream" => false,
        "stream_options" => %{"include_usage" => true}
      }

      assert OpenAIAdapter.encode_body(payload) ==
               payload |> RequestPayload.strip_nulls() |> Jason.encode!()

      legacy_stream =
        payload
        |> Map.put("stream", true)
        |> RequestPayload.strip_nulls()
        |> Jason.encode!()

      assert OpenAIAdapter.build_stream_body(payload) == legacy_stream
    end

    test "cache_key is stable for the same inputs (only the call site moved)" do
      payload = %{"model" => "m", "messages" => [%{"role" => "user", "content" => "hi"}]}

      first = ResponseCache.cache_key("k", "m", payload)
      second = ResponseCache.cache_key("k", "m", payload)
      assert first == second
      assert first != nil
    end
  end

  describe "P3 — route-independent pre-flight" do
    test "base is computed once and reused for three guard-rail variants" do
      messages = [
        %{"role" => "user", "content" => "hola"},
        %{"role" => "assistant", "content" => "q", "reasoning_content" => "r"},
        %{"role" => "tool", "tool_call_id" => "c1", "content" => "  out \n\n\n\n"}
      ]

      base = PromptOptimizer.preflight_base(messages)

      for guard_rails <- [nil, "Guard A", "Guard B"] do
        {msgs, _saved} = PromptOptimizer.preflight_messages(base, guard_rails, nil)
        # The cleaned non-system block is the same terms for every route.
        assert Enum.drop_while(msgs, &(&1["role"] == "system")) == base.rest
      end
    end
  end

  describe "PM-1 — classifier uses the snapshot lane without a DB query" do
    test "lane_for with a pre-resolved lane emits zero SQL queries" do
      handler_id = "pm1-lane-queries-#{System.unique_integer([:positive])}"
      parent = self()

      :telemetry.attach(
        handler_id,
        [:tokengate, :repo, :query],
        fn _event, _meas, _meta, _cfg -> send(parent, :sql_query) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      decision_model =
        F.decision_model(%{
          lane: %{
            provider: %{key: "openai"},
            credential: %{id: "cred-decider"},
            provider_model: "decider-upstream"
          }
        })

      analysis = Tokengate.SmartRouter.RequestAnalyzer.analyze(F.payload("hola"))

      use_cases = [F.use_case("fast", %{key: "fast"}), F.use_case("writing", %{key: "writing"})]

      post = fn _p, _c, _request, _o ->
        {:ok, %{"answers" => [%{"name" => "use_case", "choice" => "fast"}]}, 1, []}
      end

      assert {:ok, %{use_case_key: "fast"}} =
               Classifier.classify(decision_model, analysis, use_cases,
                 post_fun: post,
                 lane_fun: fn _id -> raise "snapshot lane must be used" end
               )

      refute_received :sql_query
    end
  end

  describe "PM-3 — StickyTracker clears run on direct ETS (no GenServer.call)" do
    test "clears complete while the GenServer is suspended" do
      pid = Process.whereis(StickyTracker)
      assert is_pid(pid)

      StickyTracker.put("hash-a", "model-1", "route-1")
      StickyTracker.put("hash-b", "model-1", "route-2")

      :ok = :sys.suspend(pid)

      try do
        assert StickyTracker.clear("hash-a", "model-1") == :ok
        assert StickyTracker.clear_all_for_provider(["route-2"]) == :ok
        assert StickyTracker.get("hash-a", "model-1") == nil
        assert StickyTracker.get("hash-b", "model-1") == nil
      after
        :ok = :sys.resume(pid)
      end
    end
  end
end
