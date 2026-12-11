defmodule Tokengate.LogsTest do
  use Tokengate.DataCase, async: true
  alias Tokengate.Logs
  alias Tokengate.Accounts
  alias Tokengate.Observability

  # ---------------------------------------------------------------------------
  # Fixtures — create FK parents via the REAL Accounts/Providers contexts.
  # ---------------------------------------------------------------------------

  defp valid_group_attrs(attrs) do
    Map.merge(
      %{
        "name" => "Platform Group",
        "monthly_budget_per_user_usd" => "100.00",
        "default_concurrency_limit" => 10,
        "default_rpm_limit" => 120
      },
      attrs
    )
  end

  defp group_fixture(attrs \\ %{}) do
    {:ok, group} = Accounts.create_group(valid_group_attrs(attrs))
    group
  end

  defp user_fixture(attrs \\ %{}) do
    {:ok, user} =
      Accounts.register_user(
        Map.merge(
          %{
            "email" => "user#{System.unique_integer([:positive])}@example.com",
            "name" => "Test User",
            "password" => "ValidPassword123"
          },
          attrs
        )
      )

    user
  end

  defp group_member_fixture(attrs \\ %{}) do
    group = group_fixture()
    user = user_fixture()

    {:ok, group_member} =
      Accounts.create_group_member(
        Map.merge(
          %{
            "user_id" => user.id,
            "group_id" => group.id
          },
          attrs
        )
      )

    {group_member, group}
  end

  defp service_fixture(attrs \\ %{}) do
    {:ok, group} =
      Accounts.create_group(%{name: "SVC Group #{System.unique_integer([:positive])}"})

    {:ok, service} =
      Accounts.create_service(
        Map.merge(
          %{"name" => "Service #{System.unique_integer([:positive])}", "group_id" => group.id},
          attrs
        )
      )

    service
  end

  # Fixed-at-load timestamp so all inserts share the same exact value.
  # Re-evaluating DateTime.utc_now() on each access would introduce microsecond drift.
  @timestamp DateTime.utc_now() |> DateTime.add(-1, :hour) |> DateTime.truncate(:second)

  # Keys de servicio con material real: el `api_key_prefix` del log es el que
  # etiqueta a las huérfanas cuando la key ya no existe.
  defp service_api_key_fixture(service, attrs \\ %{}) do
    {_token, key_hash, key_prefix} = Accounts.generate_api_key_material()

    {:ok, api_key} =
      Accounts.create_api_key(
        Map.merge(
          %{
            subject_type: "service",
            service_id: service.id,
            key_hash: key_hash,
            key_prefix: key_prefix,
            label: "Key #{System.unique_integer([:positive])}"
          },
          attrs
        )
      )

    api_key
  end

  # Log de servicio (sin group_member_id: el sujeto es el servicio).
  defp service_log_fixture(service, attrs) do
    default_attrs = %{
      subject_type: "service",
      service_id: service.id,
      model_requested: "gpt-4",
      status_code: 200,
      inserted_at: @timestamp
    }

    {:ok, log} = Logs.log_request(Map.merge(default_attrs, attrs))
    log
  end

  defp log_fixture(attrs \\ %{}) do
    {group_member, _group} = group_member_fixture()

    default_attrs = %{
      group_member_id: group_member.id,
      model_requested: "gpt-4",
      model_responded: "gpt-4-turbo",
      agent_type: "api",
      status_code: 200,
      prompt_tokens: 100,
      completion_tokens: 50,
      provider_cost_usd: Decimal.new("1.000000"),
      latency_ms: 500,
      streaming: false,
      inserted_at: @timestamp
    }

    attrs = Map.merge(default_attrs, attrs)
    {:ok, log} = Logs.log_request(attrs)
    {log, group_member}
  end

  # ---------------------------------------------------------------------------
  # log_request/1
  # ---------------------------------------------------------------------------

  describe "log_request/1" do
    test "inserts a request log and returns it" do
      {log, _group_member} = log_fixture()

      assert log.id
      assert log.group_member_id
      assert log.model_requested == "gpt-4"
      assert log.model_responded == "gpt-4-turbo"
      assert log.agent_type == "api"
      assert log.status_code == 200
      assert log.prompt_tokens == 100
      assert log.completion_tokens == 50
      assert log.streaming == false
      assert DateTime.truncate(log.inserted_at, :second) == DateTime.truncate(@timestamp, :second)
    end

    test "lands in a real partition and is queryable" do
      {log, _group_member} = log_fixture(%{inserted_at: ~U[2026-07-26 15:30:00Z]})

      # Query directly via Repo — should find the row
      result = Logs.list_logs(%{group_member_id: log.group_member_id})
      assert length(result) == 1
      assert hd(result).id == log.id
    end

    test "generates id and inserted_at when not provided" do
      {group_member, _group} = group_member_fixture()

      before = DateTime.utc_now() |> DateTime.truncate(:second)

      {:ok, log} =
        Logs.log_request(%{
          group_member_id: group_member.id,
          model_requested: "claude-3"
        })

      after_insert = DateTime.utc_now() |> DateTime.truncate(:second)

      assert log.id
      # inserted_at should be between before and after
      assert DateTime.compare(log.inserted_at, before) in [:gt, :eq]
      assert DateTime.compare(log.inserted_at, after_insert) in [:lt, :eq]
    end

    test "applies defaults for agent_type, tokens, and streaming" do
      {group_member, _group} = group_member_fixture()

      {:ok, log} =
        Logs.log_request(%{
          group_member_id: group_member.id,
          model_requested: "test-model"
        })

      assert log.agent_type == "unknown"
      assert log.prompt_tokens == 0
      assert log.completion_tokens == 0
      assert log.streaming == false
    end

    test "requires group_member_id and model_requested" do
      {:error, changeset} = Logs.log_request(%{})

      assert errors_on(changeset).group_member_id
      assert errors_on(changeset).model_requested
    end

    test "inserts a service log with service_id and null group_member_id" do
      service = service_fixture()

      {:ok, log} =
        Logs.log_request(%{
          subject_type: "service",
          service_id: service.id,
          model_requested: "gpt-4",
          inserted_at: @timestamp
        })

      assert log.subject_type == "service"
      assert log.service_id == service.id
      assert log.group_member_id == nil
    end

    test "requires service_id when subject_type is service" do
      {:error, changeset} =
        Logs.log_request(%{subject_type: "service", model_requested: "gpt-4"})

      assert errors_on(changeset).service_id
    end

    test "requires group_member_id when subject_type is user" do
      {:error, changeset} =
        Logs.log_request(%{subject_type: "user", model_requested: "gpt-4"})

      assert errors_on(changeset).group_member_id
    end

    test "never stores prompt or completion content — metadata only" do
      {log, _group_member} = log_fixture()

      # The struct should not have any content fields
      refute Map.has_key?(log, :prompt)
      refute Map.has_key?(log, :completion)
      refute Map.has_key?(log, :request_body)
      refute Map.has_key?(log, :response_body)
      refute Map.has_key?(log, :content)
    end
  end

  # ---------------------------------------------------------------------------
  # WriteWorker.perform/1 — regression: cache tokens must survive the Oban
  # round-trip. The worker rebuilds the attrs map from job args; an earlier
  # version dropped cache_read_tokens / cache_creation_tokens, so the columns
  # silently defaulted to 0 and the dashboard showed "—" even when the provider
  # reported a cache hit.
  # ---------------------------------------------------------------------------

  describe "WriteWorker.perform/1" do
    test "persists cache_read_tokens and cache_creation_tokens from args" do
      {group_member, _group} = group_member_fixture()

      args = %{
        "group_member_id" => group_member.id,
        "model_requested" => "deepseek-chat",
        "prompt_tokens" => 2350,
        "completion_tokens" => 1,
        "cache_read_tokens" => 2304,
        "cache_creation_tokens" => 0
      }

      assert :ok = Tokengate.Logs.WriteWorker.perform(%Oban.Job{args: args})

      [log] = Logs.list_logs(%{group_member_id: group_member.id})
      assert log.cache_read_tokens == 2304
      assert log.cache_creation_tokens == 0
    end

    # F44: the broadcast used to serialize five preloaded structs (each one
    # dragging its own NotLoaded associations) for every subscriber. The feeds
    # only pattern match on association FIELDS, so the event carries exactly
    # those shapes — one message per request, with the identity the table
    # renders.
    test "broadcasts one lean payload with the association fields the feed reads" do
      {group_member, group} = group_member_fixture()

      {:ok, provider} =
        Tokengate.Providers.create_provider(%{
          name: "Prov broadcast",
          base_url: "http://localhost:1"
        })

      args = %{
        "group_member_id" => group_member.id,
        "provider_id" => provider.id,
        "model_requested" => "deepseek-chat",
        "prompt_tokens" => 1,
        "completion_tokens" => 1,
        "inserted_at" => "2026-11-08T12:00:00Z"
      }

      Phoenix.PubSub.subscribe(Tokengate.PubSub, "logs:new")

      assert :ok = Tokengate.Logs.WriteWorker.perform(%Oban.Job{id: 7777, args: args})

      assert_receive {:new_log, log}

      assert log.id
      assert log.provider == %{name: "Prov broadcast", logo_url: nil}
      assert log.service == nil
      assert %{user: %{email: email}, group: %{name: group_name, id: group_id}} = log.group_member
      assert is_binary(email) and String.contains?(email, "@")
      assert group_name == group.name
      assert group_id == group.id

      # One event per request on this topic.
      refute_receive {:new_log, _}, 20
    end

    test "retried job: one row, and the fan-out is re-run (dispatch idempotent, broadcast tolerated)" do
      {group_member, _group} = group_member_fixture()

      {:ok, _destination} =
        Observability.create_destination(%{
          "name" => "Dedupe Probe",
          "type" => "otlp_webhook",
          "url" => "https://example.test/otlp"
        })

      # `inserted_at` pinned in args (as the enqueue sites now do) so every
      # attempt carries the same (oban_job_id, inserted_at) pair.
      args = %{
        "group_member_id" => group_member.id,
        "model_requested" => "deepseek-chat",
        "prompt_tokens" => 10,
        "completion_tokens" => 5,
        "inserted_at" => "2026-11-08T12:00:00Z"
      }

      # Performed directly, NOT via perform_job/3: Oban.Testing.build_job
      # discards the :id option and would mint a different id per attempt,
      # making the dedupe untestable.
      job = %Oban.Job{id: 4242, args: args}

      Phoenix.PubSub.subscribe(Tokengate.PubSub, "logs:new")

      assert :ok = Tokengate.Logs.WriteWorker.perform(job)
      assert_receive {:new_log, _log}

      webhook_jobs = fn ->
        Repo.one(from(j in Oban.Job, where: j.queue == "webhooks", select: count(j.id)))
      end

      assert webhook_jobs.() == 1

      # Segundo intento del MISMO job (auditoría Alto 2): el INSERT sigue
      # siendo idempotente (una sola fila) y el fan-out se RE-EJECUTA — ya no
      # hay atajo `request_log_seen?` que se lo salte, porque si el primer
      # intento murió entre el insert y el dispatch el webhook se perdía para
      # siempre. El dispatch es idempotente por (destination_id, log) vía el
      # `unique` de Oban: no aparece un segundo job de webhook.
      assert :ok = Tokengate.Logs.WriteWorker.perform(job)
      assert webhook_jobs.() == 1

      # El broadcast sí se repite en ese reintento y es inocuo: los feeds usan
      # `stream_insert/4`, llaveado por el id del log (actualiza, no duplica).
      assert_receive {:new_log, rebroadcast}

      assert [log] = Logs.list_logs(%{group_member_id: group_member.id})
      assert log.oban_job_id == 4242

      # El reintento NO puede fanoutear el id "fantasma" que Ecto devuelve en
      # `insert(on_conflict: :nothing)` (genera una PK nueva aunque no inserte):
      # el broadcast y el webhook deben llevar el id REAL de la fila.
      assert rebroadcast.id == log.id

      assert [%{args: %{"request_log_ids" => [webhook_log_id]}}] =
               Repo.all(from(j in Oban.Job, where: j.queue == "webhooks"))

      assert webhook_log_id == to_string(log.id)

      # The pinned inserted_at survived the round-trip — same partition, same
      # dedupe pair across attempts.
      assert log.inserted_at == ~U[2026-11-08 12:00:00Z]
    end

    test "legacy job without inserted_at in args does not raise (Alto 3)" do
      {group_member, _group} = group_member_fixture()

      # Jobs encolados antes de que el proxy fijara `inserted_at`: el args no
      # trae el timestamp, así que el pre-check de partición recibía nil.
      args = %{
        "group_member_id" => group_member.id,
        "model_requested" => "deepseek-chat",
        "prompt_tokens" => 1,
        "completion_tokens" => 1
      }

      job = %Oban.Job{id: 4343, args: args}

      assert :ok = Tokengate.Logs.WriteWorker.perform(job)

      assert [log] = Logs.list_logs(%{group_member_id: group_member.id})
      assert log.oban_job_id == 4343
    end
  end

  describe "request_log_seen?/2 — jobs legacy (Alto 3)" do
    test "un job sin inserted_at responde false en vez de lanzar FunctionClauseError" do
      refute Logs.request_log_seen?(123, nil)
      refute Logs.request_log_seen?(nil, nil)
    end

    test "con inserted_at sí consulta la partición" do
      {group_member, _group} = group_member_fixture()
      inserted_at = ~U[2026-11-08 12:00:00Z]

      {:ok, _log} =
        Logs.log_request(%{
          group_member_id: group_member.id,
          model_requested: "deepseek-chat",
          inserted_at: inserted_at,
          oban_job_id: 5555
        })

      assert Logs.request_log_seen?(5555, inserted_at)
      refute Logs.request_log_seen?(5555, ~U[2026-11-09 12:00:00Z])
    end
  end

  # ---------------------------------------------------------------------------
  # list_logs/1
  # ---------------------------------------------------------------------------

  describe "list_logs/1" do
    test "returns logs ordered by inserted_at DESC" do
      {group_member, _group} = group_member_fixture()

      {:ok, log1} =
        Logs.log_request(%{
          group_member_id: group_member.id,
          model_requested: "gpt-4",
          inserted_at: ~U[2026-07-26 10:00:00Z]
        })

      {:ok, log2} =
        Logs.log_request(%{
          group_member_id: group_member.id,
          model_requested: "gpt-4",
          inserted_at: ~U[2026-07-26 12:00:00Z]
        })

      {:ok, log3} =
        Logs.log_request(%{
          group_member_id: group_member.id,
          model_requested: "gpt-4",
          inserted_at: ~U[2026-07-26 11:00:00Z]
        })

      # Scope to our own group_member so concurrent test inserts don't interfere
      logs = Logs.list_logs(%{group_member_id: group_member.id})
      ids = Enum.map(logs, & &1.id)

      # Most recent first
      assert ids == [log2.id, log3.id, log1.id]
    end

    test "filters by group_member_id" do
      {log1, _} = log_fixture()
      {log2, group_member2} = log_fixture(%{model_requested: "claude-3"})

      logs = Logs.list_logs(%{group_member_id: group_member2.id})

      assert length(logs) == 1
      assert hd(logs).id == log2.id
      refute Enum.any?(logs, &(&1.id == log1.id))
    end

    test "pages by {inserted_at, id} cursor without losing same-second rows" do
      {group_member, _group} = group_member_fixture()
      ts = ~U[2026-07-26 10:00:00Z]

      # Three rows sharing the same second: a timestamp-only cursor either
      # repeats or drops the boundary rows.
      ids =
        for i <- 1..3 do
          {:ok, log} =
            Logs.log_request(%{
              group_member_id: group_member.id,
              model_requested: "gpt-#{i}",
              inserted_at: ts
            })

          log.id
        end

      first_page = Logs.list_logs(%{group_member_id: group_member.id, limit: 2})
      assert length(first_page) == 2

      oldest = List.last(first_page)

      next_page =
        Logs.list_logs(%{
          group_member_id: group_member.id,
          limit: 2,
          before: {oldest.inserted_at, oldest.id}
        })

      # No row seen twice, no row skipped: the two pages cover all three ids.
      seen = Enum.map(first_page ++ next_page, & &1.id)
      assert length(seen) == 3
      assert MapSet.new(seen) == MapSet.new(ids)
    end

    test "filters by agent_type" do
      {_log1, _} = log_fixture(%{agent_type: "api"})
      {_log2, _} = log_fixture(%{agent_type: "sdk"})

      logs = Logs.list_logs(%{agent_type: "sdk"})
      assert length(logs) == 1
      assert hd(logs).agent_type == "sdk"
    end

    test "filters by status_code" do
      {_log1, _} = log_fixture(%{status_code: 200})
      {_log2, _} = log_fixture(%{status_code: 500})

      logs = Logs.list_logs(%{status_code: 500})
      assert length(logs) == 1
      assert hd(logs).status_code == 500
    end

    test "filters by streaming" do
      {_log1, _} = log_fixture(%{streaming: false})
      {_log2, _} = log_fixture(%{streaming: true})

      logs = Logs.list_logs(%{streaming: true})
      assert length(logs) == 1
      assert hd(logs).streaming == true
    end

    test "filters by subject_type" do
      service = service_fixture()
      {_user_log, _} = log_fixture()

      {:ok, _service_log} =
        Logs.log_request(%{
          subject_type: "service",
          service_id: service.id,
          model_requested: "gpt-4",
          inserted_at: @timestamp
        })

      logs = Logs.list_logs(%{subject_type: "service"})
      assert length(logs) == 1
      assert hd(logs).subject_type == "service"
      assert hd(logs).service_id == service.id
    end

    test "filters by service_id" do
      service = service_fixture()
      {_user_log, _} = log_fixture()

      {:ok, _service_log} =
        Logs.log_request(%{
          subject_type: "service",
          service_id: service.id,
          model_requested: "gpt-4",
          inserted_at: @timestamp
        })

      logs = Logs.list_logs(%{service_id: service.id})
      assert length(logs) == 1
      assert hd(logs).service_id == service.id
    end

    test "filters by subject_id (matches member or service)" do
      service = service_fixture()
      {member_log, _} = log_fixture()

      {:ok, service_log} =
        Logs.log_request(%{
          subject_type: "service",
          service_id: service.id,
          model_requested: "gpt-4",
          inserted_at: @timestamp
        })

      member_rows = Logs.list_logs(%{subject_id: member_log.group_member_id})
      assert Enum.any?(member_rows, &(&1.id == member_log.id))

      service_rows = Logs.list_logs(%{subject_id: service.id})
      assert Enum.any?(service_rows, &(&1.id == service_log.id))
    end

    test "filters by from/to inserted_at range" do
      {_log1, _} = log_fixture(%{inserted_at: ~U[2026-07-26 10:00:00Z]})
      {log2, _} = log_fixture(%{inserted_at: ~U[2026-07-26 12:00:00Z]})
      {_log3, _} = log_fixture(%{inserted_at: ~U[2026-07-26 14:00:00Z]})

      logs =
        Logs.list_logs(%{
          from: ~U[2026-07-26 11:00:00Z],
          to: ~U[2026-07-26 13:00:00Z]
        })

      assert length(logs) == 1
      assert hd(logs).id == log2.id
    end

    test "respects limit (default 50)" do
      {tm, _} = group_member_fixture()

      for i <- 1..10 do
        Logs.log_request(%{
          group_member_id: tm.id,
          model_requested: "model-#{i}",
          inserted_at: ~U[2026-07-26 12:00:00Z]
        })
      end

      # Default limit returns all 10 (under 50)
      assert length(Logs.list_logs(%{group_member_id: tm.id})) == 10

      # Explicit limit of 3
      assert length(Logs.list_logs(%{group_member_id: tm.id, limit: 3})) == 3
    end

    test "clamps limit to max 500" do
      {tm, _} = group_member_fixture()

      {:ok, _} =
        Logs.log_request(%{
          group_member_id: tm.id,
          model_requested: "model-1",
          inserted_at: ~U[2026-07-26 12:00:00Z]
        })

      # Requesting more than 500 should not raise — clamps to 500
      logs = Logs.list_logs(%{group_member_id: tm.id, limit: 1000})
      assert length(logs) == 1
    end

    # F17/P15: the date bounds arrive as HTTP strings. A raw string handed to
    # Ecto raised `Ecto.Query.CastError` and killed the LiveView; now the bound
    # is cast when it can be and IGNORED when it cannot.
    test "tolerates ISO date strings as bounds" do
      {group_member, _} = group_member_fixture()

      {:ok, inside} =
        Logs.log_request(%{
          group_member_id: group_member.id,
          model_requested: "gpt-4",
          inserted_at: ~U[2026-07-26 12:00:00Z]
        })

      {:ok, _outside} =
        Logs.log_request(%{
          group_member_id: group_member.id,
          model_requested: "gpt-4",
          inserted_at: ~U[2026-07-20 12:00:00Z]
        })

      # A bare date covers its whole UTC day.
      logs =
        Logs.list_logs(%{
          group_member_id: group_member.id,
          from: "2026-07-26",
          to: "2026-07-26"
        })

      assert Enum.map(logs, & &1.id) == [inside.id]

      # A full ISO-8601 timestamp works too, string-keyed map included.
      logs =
        Logs.list_logs(%{
          "group_member_id" => group_member.id,
          "from" => "2026-07-26T00:00:00Z",
          "to" => "2026-07-26T23:59:59Z"
        })

      assert Enum.map(logs, & &1.id) == [inside.id]

      # Garbage is dropped, never raised: both rows come back.
      logs = Logs.list_logs(%{group_member_id: group_member.id, from: "no-es-fecha"})
      assert length(logs) == 2
    end

    test "tolerates Date structs and NaiveDateTime bounds" do
      {group_member, _} = group_member_fixture()

      {:ok, log} =
        Logs.log_request(%{
          group_member_id: group_member.id,
          model_requested: "gpt-4",
          inserted_at: ~U[2026-07-26 12:00:00Z]
        })

      assert [%{id: id}] =
               Logs.list_logs(%{
                 group_member_id: group_member.id,
                 from: ~D[2026-07-26],
                 to: ~D[2026-07-26]
               })

      assert id == log.id

      assert [%{id: ^id}] =
               Logs.list_logs(%{
                 group_member_id: group_member.id,
                 from: ~N[2026-07-26 00:00:00]
               })
    end
  end

  # ---------------------------------------------------------------------------
  # get_log/2 — partition-pinned lookup (F49)
  # ---------------------------------------------------------------------------

  describe "get_log/2" do
    test "pins the partition with the row's inserted_at" do
      {log, _} = log_fixture()

      assert %{id: id} = Logs.get_log(log.id, log.inserted_at)
      assert id == log.id

      # Same id, wrong day: the lookup is pinned to that partition, so the row
      # is not there — no ~90-partition probe needed to prove it.
      other_day = DateTime.add(log.inserted_at, -3 * 86_400, :second)
      assert Logs.get_log(log.id, other_day) == nil

      # The ISO string the LiveView carries works too, and a forged one is
      # ignored instead of raising.
      assert %{id: ^id} = Logs.get_log(log.id, DateTime.to_iso8601(log.inserted_at))
      assert %{id: ^id} = Logs.get_log(log.id, "not-a-date")

      # Non-UUID ids stay a miss (no CastError).
      assert Logs.get_log("not-a-uuid") == nil
    end
  end

  # ---------------------------------------------------------------------------
  # list_feed/1 — the real-time feed's default window (F39)
  # ---------------------------------------------------------------------------

  describe "list_feed/1" do
    test "bounds the window by default and honors an explicit from" do
      {group_member, _} = group_member_fixture()
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      old = DateTime.add(now, -5 * 86_400, :second)

      {:ok, recent} =
        Logs.log_request(%{
          group_member_id: group_member.id,
          model_requested: "gpt-4",
          inserted_at: now
        })

      {:ok, old_log} =
        Logs.log_request(%{
          group_member_id: group_member.id,
          model_requested: "gpt-4",
          inserted_at: old
        })

      # No window asked for → the feed's look-back (~2 days) applies: the
      # 5-day-old row is not even probed.
      assert Enum.map(Logs.list_feed(%{group_member_id: group_member.id}), & &1.id) == [
               recent.id
             ]

      # An explicit window always wins.
      feed =
        Logs.list_feed(%{
          group_member_id: group_member.id,
          from: DateTime.add(now, -10 * 86_400, :second)
        })

      assert Enum.sort(Enum.map(feed, & &1.id)) == Enum.sort([recent.id, old_log.id])
    end

    test "pages inside the window with the keyset cursor" do
      {group_member, _} = group_member_fixture()
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      ids =
        for i <- 1..3 do
          {:ok, log} =
            Logs.log_request(%{
              group_member_id: group_member.id,
              model_requested: "gpt-#{i}",
              inserted_at: DateTime.add(now, -i, :second)
            })

          log.id
        end

      first = Logs.list_feed(%{group_member_id: group_member.id, limit: 2})
      oldest = List.last(first)

      second =
        Logs.list_feed(%{
          group_member_id: group_member.id,
          limit: 2,
          before: {oldest.inserted_at, oldest.id}
        })

      assert Enum.sort(Enum.map(first ++ second, & &1.id)) == Enum.sort(ids)
    end
  end

  # ---------------------------------------------------------------------------
  # total_spend_by_service/1 — explicit window (F38)
  # ---------------------------------------------------------------------------

  describe "total_spend_by_service/1" do
    test "sums per service and honors an explicit window" do
      service = service_fixture()
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      old = DateTime.add(now, -10 * 86_400, :second)

      service_log_fixture(service, %{provider_cost_usd: "0.500000", inserted_at: now})
      service_log_fixture(service, %{provider_cost_usd: "0.250000", inserted_at: old})

      lifetime = Logs.total_spend_by_service()
      assert Decimal.equal?(Map.fetch!(lifetime, service.id), Decimal.new("0.750000"))

      # The bounded read only touches the window's partitions.
      windowed =
        Logs.total_spend_by_service(from: DateTime.add(now, -86_400, :second))

      assert Decimal.equal?(Map.fetch!(windowed, service.id), Decimal.new("0.500000"))

      assert Logs.total_spend_by_service(from: "no-es-fecha")[service.id] ==
               Map.fetch!(lifetime, service.id)
    end

    test ":only_ids acota el agregado a los sujetos de la página" do
      page = service_fixture()
      other = service_fixture()
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      service_log_fixture(page, %{provider_cost_usd: "0.400000", inserted_at: now})
      service_log_fixture(other, %{provider_cost_usd: "0.900000", inserted_at: now})

      lifetime = Logs.total_spend_by_service()
      scoped = Logs.total_spend_by_service(only_ids: [page.id])

      # El número pedido es el mismo; lo que no pertenece a la página no viaja.
      assert Map.keys(scoped) == [page.id]
      assert Decimal.equal?(Map.fetch!(scoped, page.id), Map.fetch!(lifetime, page.id))

      # La ventana explícita (camino crudo) filtra igual.
      from = DateTime.add(now, -3600, :second)

      assert Map.keys(Logs.total_spend_by_service(from: from, only_ids: [page.id])) == [
               page.id
             ]

      # Página vacía: ni sujetos ni query.
      assert Logs.total_spend_by_service(only_ids: []) == %{}
    end
  end

  # ---------------------------------------------------------------------------
  # stream_logs_for_export/1 — flat rows for the streaming CSV (F40)
  # ---------------------------------------------------------------------------

  describe "stream_logs_for_export/1" do
    test "returns flat rows with the joined identity and no preloads" do
      {log, group_member} = log_fixture()

      rows =
        Tokengate.Repo.transaction(fn ->
          Logs.stream_logs_for_export(%{group_member_id: group_member.id})
          |> Tokengate.Repo.stream()
          |> Enum.to_list()
        end)
        |> elem(1)

      assert [row] = rows
      assert row.inserted_at == log.inserted_at
      assert row.status_code == 200
      assert row.model_requested == "gpt-4"
      assert is_binary(row.user_email) and String.contains?(row.user_email, "@")
      # No provider_id on the fixture: the LEFT JOIN keeps the row and leaves
      # the cell empty instead of dropping it.
      assert row.provider_name == nil
      assert row.provider_cost_usd |> Decimal.equal?(Decimal.new("1.000000"))
    end
  end

  # ---------------------------------------------------------------------------
  # list_logs_for_group/2
  # ---------------------------------------------------------------------------

  describe "list_logs_for_group/2" do
    test "returns logs entries for members of the specified group" do
      group1 = group_fixture()
      group2 = group_fixture(%{"name" => "Other Group"})

      user1 = user_fixture()
      user2 = user_fixture()

      {:ok, tm1} = Accounts.create_group_member(%{"user_id" => user1.id, "group_id" => group1.id})
      {:ok, tm2} = Accounts.create_group_member(%{"user_id" => user2.id, "group_id" => group2.id})

      {:ok, _log1} =
        Logs.log_request(%{
          group_member_id: tm1.id,
          model_requested: "gpt-4",
          inserted_at: @timestamp
        })

      {:ok, _log2} =
        Logs.log_request(%{
          group_member_id: tm2.id,
          model_requested: "claude-3",
          inserted_at: @timestamp
        })

      # group1 should only see tm1's logs
      logs = Logs.list_logs_for_group(group1.id)
      assert length(logs) == 1
      assert hd(logs).group_member_id == tm1.id

      # group2 should only see tm2's logs
      logs = Logs.list_logs_for_group(group2.id)
      assert length(logs) == 1
      assert hd(logs).group_member_id == tm2.id
    end

    test "accepts additional filters" do
      group = group_fixture()
      user = user_fixture()

      {:ok, tm} = Accounts.create_group_member(%{"user_id" => user.id, "group_id" => group.id})

      {:ok, _} =
        Logs.log_request(%{
          group_member_id: tm.id,
          model_requested: "gpt-4",
          agent_type: "api",
          status_code: 200,
          inserted_at: @timestamp
        })

      {:ok, _} =
        Logs.log_request(%{
          group_member_id: tm.id,
          model_requested: "gpt-4",
          agent_type: "sdk",
          status_code: 500,
          inserted_at: @timestamp
        })

      # Filter by status_code
      logs = Logs.list_logs_for_group(group.id, %{status_code: 500})
      assert length(logs) == 1
      assert hd(logs).status_code == 500
    end
  end

  # ---------------------------------------------------------------------------
  # cost_summary/1
  # ---------------------------------------------------------------------------

  describe "cost_summary/1" do
    test "aggregates costs and tokens across matching logs" do
      {tm, _} = group_member_fixture()

      Logs.log_request(%{
        group_member_id: tm.id,
        model_requested: "gpt-4",
        prompt_tokens: 100,
        completion_tokens: 50,
        cost_usd: Decimal.new("2.000000"),
        inserted_at: @timestamp
      })

      Logs.log_request(%{
        group_member_id: tm.id,
        model_requested: "gpt-4",
        prompt_tokens: 200,
        completion_tokens: 100,
        cost_usd: Decimal.new("2.000000"),
        inserted_at: @timestamp
      })

      summary = Logs.cost_summary(%{group_member_id: tm.id})

      assert Decimal.equal?(summary.total_cost_usd, Decimal.new("4.000000"))
      assert summary.total_prompt_tokens == 300
      assert summary.total_completion_tokens == 150
      assert summary.request_count == 2
    end

    test "handles nil cost fields with Decimal-safe sums" do
      {tm, _} = group_member_fixture()

      Logs.log_request(%{
        group_member_id: tm.id,
        model_requested: "gpt-4",
        prompt_tokens: 100,
        completion_tokens: 50,
        provider_cost_usd: nil,
        inserted_at: @timestamp
      })

      summary = Logs.cost_summary(%{group_member_id: tm.id})

      assert Decimal.equal?(summary.total_cost_usd, Decimal.new("0"))
      assert summary.total_prompt_tokens == 100
      assert summary.total_completion_tokens == 50
      assert summary.request_count == 1
    end

    test "returns zero counts when no logs match" do
      {tm, _} = group_member_fixture()

      summary = Logs.cost_summary(%{group_member_id: tm.id})

      assert Decimal.equal?(summary.total_cost_usd, Decimal.new("0"))
      assert summary.total_prompt_tokens == 0
      assert summary.total_completion_tokens == 0
      assert summary.request_count == 0
    end

    test "avg_ttft_ms averages only streaming rows (NULLs skipped)" do
      {tm, _} = group_member_fixture()

      Logs.log_request(%{
        group_member_id: tm.id,
        model_requested: "gpt-4",
        latency_ms: 2000,
        ttft_ms: 300,
        streaming: true,
        inserted_at: @timestamp
      })

      Logs.log_request(%{
        group_member_id: tm.id,
        model_requested: "gpt-4",
        latency_ms: 4000,
        ttft_ms: 500,
        streaming: true,
        inserted_at: @timestamp
      })

      # Non-streaming row: no ttft — must not affect the average.
      Logs.log_request(%{
        group_member_id: tm.id,
        model_requested: "gpt-4",
        latency_ms: 9000,
        streaming: false,
        inserted_at: @timestamp
      })

      summary = Logs.cost_summary(%{group_member_id: tm.id})

      assert summary.avg_ttft_ms == 400.0
      assert summary.avg_latency_ms == 5000.0
    end

    test "avg_ttft_ms is nil when no streaming samples exist" do
      {tm, _} = group_member_fixture()

      Logs.log_request(%{
        group_member_id: tm.id,
        model_requested: "gpt-4",
        latency_ms: 1000,
        streaming: false,
        inserted_at: @timestamp
      })

      summary = Logs.cost_summary(%{group_member_id: tm.id})

      assert summary.avg_ttft_ms == nil
    end

    # Dos lanes del MISMO modelo (dos `model_provider_id` distintos) y dos
    # credenciales: el resumen debe poder aislarse por lane y por lane+key.
    # Los tres ids son UUIDs sin FK (request_logs los guarda sueltos).
    test "filters by model_provider_id (lane) and credential_id" do
      model_id = Ecto.UUID.generate()
      lane_a = Ecto.UUID.generate()
      lane_b = Ecto.UUID.generate()
      cred_1 = Ecto.UUID.generate()
      cred_2 = Ecto.UUID.generate()

      # lane A, cred 1 — $1.00
      {_, _} =
        log_fixture(%{
          model_id: model_id,
          model_provider_id: lane_a,
          credential_id: cred_1,
          provider_cost_usd: Decimal.new("1.000000")
        })

      # lane A, cred 2 — $2.00
      {_, _} =
        log_fixture(%{
          model_id: model_id,
          model_provider_id: lane_a,
          credential_id: cred_2,
          provider_cost_usd: Decimal.new("2.000000")
        })

      # lane B, cred 1 — $4.00
      {_, _} =
        log_fixture(%{
          model_id: model_id,
          model_provider_id: lane_b,
          credential_id: cred_1,
          provider_cost_usd: Decimal.new("4.000000")
        })

      # (a) Un lane devuelve solo SU costo y SU conteo.
      lane_a_summary = Logs.cost_summary(%{model_id: model_id, model_provider_id: lane_a})

      assert Decimal.equal?(lane_a_summary.total_cost_usd, Decimal.new("3.000000"))
      assert lane_a_summary.request_count == 2

      lane_b_summary = Logs.cost_summary(%{model_id: model_id, model_provider_id: lane_b})

      assert Decimal.equal?(lane_b_summary.total_cost_usd, Decimal.new("4.000000"))
      assert lane_b_summary.request_count == 1

      # (b) Lane + credencial reduce a esa key exacta.
      key_summary =
        Logs.cost_summary(%{
          model_id: model_id,
          model_provider_id: lane_a,
          credential_id: cred_1
        })

      assert Decimal.equal?(key_summary.total_cost_usd, Decimal.new("1.000000"))
      assert key_summary.request_count == 1
    end

    # La OFERTA upstream (`provider_model_id`) es la dimension nueva: dos keys
    # del mismo proveedor pueden compartir oferta, y una oferta puede servir
    # varias rutas. El filtro aísla por oferta sin mirar la ruta.
    test "filters by provider_model_id (upstream offer)" do
      model_id = Ecto.UUID.generate()
      offer_a = Ecto.UUID.generate()
      offer_b = Ecto.UUID.generate()

      {_, _} =
        log_fixture(%{
          model_id: model_id,
          model_provider_id: Ecto.UUID.generate(),
          provider_model_id: offer_a,
          provider_cost_usd: Decimal.new("1.000000")
        })

      {_, _} =
        log_fixture(%{
          model_id: model_id,
          model_provider_id: Ecto.UUID.generate(),
          provider_model_id: offer_a,
          provider_cost_usd: Decimal.new("2.500000")
        })

      {_, _} =
        log_fixture(%{
          model_id: model_id,
          model_provider_id: Ecto.UUID.generate(),
          provider_model_id: offer_b,
          provider_cost_usd: Decimal.new("4.000000")
        })

      offer_a_summary = Logs.cost_summary(%{model_id: model_id, provider_model_id: offer_a})

      assert Decimal.equal?(offer_a_summary.total_cost_usd, Decimal.new("3.500000"))
      assert offer_a_summary.request_count == 2

      logs = Logs.list_logs(%{model_id: model_id, provider_model_id: offer_b})
      assert length(logs) == 1
      assert hd(logs).provider_model_id == offer_b
    end
  end

  describe "log_request/1 with ttft_ms" do
    test "persists ttft_ms for streaming requests" do
      {tm, _} = group_member_fixture()

      assert {:ok, log} =
               Logs.log_request(%{
                 group_member_id: tm.id,
                 model_requested: "gpt-4",
                 latency_ms: 1500,
                 ttft_ms: 250,
                 streaming: true,
                 inserted_at: @timestamp
               })

      assert log.ttft_ms == 250
    end
  end

  describe "realtime_summary/2" do
    defp recent(seconds_ago) do
      DateTime.utc_now()
      |> DateTime.add(-seconds_ago, :second)
      |> DateTime.truncate(:second)
    end

    test "counts only logs inside the rolling window" do
      {log1, tm} = log_fixture(%{inserted_at: recent(30), latency_ms: 400})
      {_log2, _} = log_fixture(%{inserted_at: recent(60), latency_ms: 600})
      # 1 hour ago — outside the default 5-minute window
      {_old, _} = log_fixture(%{inserted_at: recent(3600), latency_ms: 999})

      summary = Logs.realtime_summary(%{group_member_id: tm.id})

      assert summary.request_count == 1
      assert summary.avg_latency_ms == 400.0

      # unfiltered: 2 logs in window, 5 min window → 0.4 req/min
      unfiltered = Logs.realtime_summary()
      assert unfiltered.request_count >= 2
      assert_in_delta unfiltered.req_per_min, unfiltered.request_count / 5, 0.01
      assert log1.id
    end

    test "counts errors (status >= 400) and computes error rate" do
      {_ok, tm} = log_fixture(%{inserted_at: recent(10), status_code: 200})

      {_err, _} =
        log_fixture(%{inserted_at: recent(20), status_code: 500, group_member_id: tm.id})

      summary = Logs.realtime_summary(%{group_member_id: tm.id})

      assert summary.request_count == 2
      assert summary.error_count == 1
      assert summary.error_rate == 50.0
    end

    test "empty window returns zeros and nil latency" do
      summary = Logs.realtime_summary(%{group_member_id: Ecto.UUID.generate()})

      assert summary.request_count == 0
      assert summary.req_per_min == 0.0
      assert summary.error_count == 0
      assert summary.error_rate == 0.0
      assert summary.avg_latency_ms == nil
    end

    test "respects filters like status_class" do
      {_ok, tm} = log_fixture(%{inserted_at: recent(10), status_code: 200})

      {_err, _} =
        log_fixture(%{inserted_at: recent(20), status_code: 500, group_member_id: tm.id})

      summary = Logs.realtime_summary(%{group_member_id: tm.id, status_class: "2xx"})

      assert summary.request_count == 1
      assert summary.error_count == 0
    end

    test "accepts a custom window in seconds" do
      {_log, tm} = log_fixture(%{inserted_at: recent(600)})

      assert Logs.realtime_summary(%{group_member_id: tm.id}, 300).request_count == 0
      assert Logs.realtime_summary(%{group_member_id: tm.id}, 900).request_count == 1
    end
  end

  # ---------------------------------------------------------------------------
  # service_key_stats/2
  # ---------------------------------------------------------------------------

  describe "service_key_stats/2" do
    test "la suma de las filas cuadra con service_stats/2 en el mismo rango" do
      service = service_fixture()
      active_key = service_api_key_fixture(service, %{label: "Producción"})
      revoked_key = service_api_key_fixture(service, %{label: "Rotada"})
      {:ok, _revoked} = Accounts.revoke_api_key(revoked_key)

      # Un solo `from` explícito para ambos lados: dos `days_ago` independientes
      # mueven el borde entre llamadas y la invariante se vuelve flaky.
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      from = DateTime.add(now, -3600, :second)
      recent = DateTime.add(now, -1800, :second)

      service_log_fixture(service, %{
        api_key_id: active_key.id,
        api_key_prefix: active_key.key_prefix,
        provider_cost_usd: Decimal.new("1.250000"),
        prompt_tokens: 100,
        completion_tokens: 40,
        inserted_at: recent
      })

      service_log_fixture(service, %{
        api_key_id: active_key.id,
        api_key_prefix: active_key.key_prefix,
        provider_cost_usd: Decimal.new("0.750000"),
        prompt_tokens: 10,
        completion_tokens: 5,
        inserted_at: recent
      })

      service_log_fixture(service, %{
        api_key_id: revoked_key.id,
        api_key_prefix: revoked_key.key_prefix,
        provider_cost_usd: Decimal.new("2.000000"),
        prompt_tokens: 300,
        completion_tokens: 60,
        cache_read_tokens: 7,
        cache_creation_tokens: 3,
        inserted_at: recent
      })

      # Dos logs históricos sin api_key_id: grupo NULL.
      service_log_fixture(service, %{
        provider_cost_usd: Decimal.new("0.100000"),
        inserted_at: recent
      })

      service_log_fixture(service, %{
        provider_cost_usd: Decimal.new("0.100000"),
        inserted_at: recent
      })

      rows = Logs.service_key_stats(service.id, from: from)
      summary = Logs.service_stats(service.id, from: from)

      assert summary.request_count == 5
      assert Enum.sum(Enum.map(rows, & &1.request_count)) == summary.request_count

      total_cost =
        rows
        |> Enum.map(& &1.total_cost_usd)
        |> Enum.reduce(Decimal.new(0), &Decimal.add/2)

      assert Decimal.eq?(total_cost, summary.total_cost_usd)
      assert Decimal.eq?(summary.total_cost_usd, Decimal.new("4.200000"))

      by_key = Map.new(rows, &{&1.api_key_id, &1})

      assert by_key[active_key.id].request_count == 2
      assert Decimal.eq?(by_key[active_key.id].total_cost_usd, Decimal.new("2.000000"))
      assert by_key[active_key.id].total_prompt_tokens == 110

      assert by_key[revoked_key.id].request_count == 1
      assert by_key[revoked_key.id].total_completion_tokens == 60
      assert by_key[revoked_key.id].total_cache_read_tokens == 7
      assert by_key[revoked_key.id].total_cache_creation_tokens == 3

      assert by_key[nil].request_count == 2
      assert by_key[nil].total_prompt_tokens == 0
    end

    test "un id huérfano (key borrada) vuelve con su api_key_prefix" do
      service = service_fixture()
      orphan_id = Ecto.UUID.generate()

      service_log_fixture(service, %{
        api_key_id: orphan_id,
        api_key_prefix: "tg-huerfa",
        provider_cost_usd: Decimal.new("0.500000")
      })

      service_log_fixture(service, %{
        api_key_id: orphan_id,
        api_key_prefix: "tg-huerfa",
        provider_cost_usd: Decimal.new("0.500000")
      })

      assert [row] = Logs.service_key_stats(service.id)
      assert row.api_key_id == orphan_id
      assert row.api_key_prefix == "tg-huerfa"
      assert row.request_count == 2
      assert Decimal.eq?(row.total_cost_usd, Decimal.new("1.000000"))
      # No hay fila en api_keys: el id no lo puede resolver el preload.
      assert Accounts.list_api_keys_for_service_all(service.id) == []
    end

    test "el grupo NULL aparece sólo cuando hay tráfico sin api_key_id" do
      service = service_fixture()
      key = service_api_key_fixture(service)

      service_log_fixture(service, %{api_key_id: key.id, api_key_prefix: key.key_prefix})

      rows = Logs.service_key_stats(service.id)
      assert Enum.map(rows, & &1.api_key_id) == [key.id]
      refute Enum.any?(rows, &is_nil(&1.api_key_id))

      service_log_fixture(service, %{api_key_prefix: "tg-vieja"})

      rows = Logs.service_key_stats(service.id)
      nil_row = Enum.find(rows, &is_nil(&1.api_key_id))
      assert nil_row
      assert nil_row.request_count == 1
      assert nil_row.api_key_prefix == "tg-vieja"
    end

    test "un log insertado antes del from no aparece" do
      service = service_fixture()
      key = service_api_key_fixture(service)

      now = DateTime.utc_now() |> DateTime.truncate(:second)
      from = DateTime.add(now, -3600, :second)
      inside = DateTime.add(now, -1800, :second)

      service_log_fixture(service, %{api_key_id: key.id, inserted_at: inside})

      service_log_fixture(service, %{
        api_key_id: key.id,
        inserted_at: DateTime.add(from, -1, :second)
      })

      assert [row] = Logs.service_key_stats(service.id, from: from)
      assert row.request_count == 1
      assert DateTime.compare(row.last_request_at, inside) == :eq
    end
  end

  describe "user_stats/2 con rango abierto (sólo :from)" do
    test "el from acota status_breakdown, top_models y last_request_at" do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      from = DateTime.add(now, -3600, :second)

      {_inside, member} =
        log_fixture(%{inserted_at: now, status_code: 500, model_requested: "inside-model"})

      # Fuera de la ventana: antes se colaba en el desglose y en los top models
      # porque `apply_member_stats_range/2` sólo matcheaba el mapa CON :to.
      {_outside, _} =
        log_fixture(%{
          group_member_id: member.id,
          inserted_at: DateTime.add(from, -3600, :second),
          status_code: 200,
          model_requested: "outside-model"
        })

      stats = Logs.user_stats(member.user_id, from: from)

      assert stats.request_count == 1
      assert stats.status_breakdown["5xx"] == 1
      assert stats.status_breakdown["2xx"] == 0
      assert Enum.map(stats.top_models, & &1.model_requested) == ["inside-model"]
      assert DateTime.compare(stats.last_request_at, now) == :eq
    end
  end

  describe "service_stats/2 con opt :api_key_id" do
    test "scopea summary, desglose, top models y último request a una key" do
      service = service_fixture()
      key_a = service_api_key_fixture(service, %{label: "A"})
      key_b = service_api_key_fixture(service, %{label: "B"})

      now = DateTime.utc_now() |> DateTime.truncate(:second)
      from = DateTime.add(now, -3600, :second)

      service_log_fixture(service, %{
        api_key_id: key_a.id,
        api_key_prefix: key_a.key_prefix,
        model_requested: "gpt-4o-svc",
        status_code: 500,
        prompt_tokens: 10,
        provider_cost_usd: Decimal.new("0.100000"),
        inserted_at: now
      })

      service_log_fixture(service, %{
        api_key_id: key_b.id,
        api_key_prefix: key_b.key_prefix,
        model_requested: "claude-svc",
        status_code: 200,
        prompt_tokens: 20,
        provider_cost_usd: Decimal.new("0.200000"),
        inserted_at: now
      })

      scoped = Logs.service_stats(service.id, from: from, api_key_id: key_a.id)

      assert scoped.request_count == 1
      assert Decimal.eq?(scoped.total_cost_usd, Decimal.new("0.100000"))
      assert scoped.status_breakdown["5xx"] == 1
      assert scoped.status_breakdown["2xx"] == 0
      assert [%{model_requested: "gpt-4o-svc", count: 1}] = scoped.top_models
      assert scoped.last_request_at
      # El realtime también queda scopeado a la key.
      assert scoped.realtime_5min.request_count == 1
      assert scoped.realtime_5min.error_count == 1

      # Sin el opt, el agregado del servicio entero queda intacto (compat).
      full = Logs.service_stats(service.id, from: from)
      assert full.request_count == 2
      assert full.status_breakdown["5xx"] == 1
      assert full.status_breakdown["2xx"] == 1
      assert length(full.top_models) == 2
    end
  end

  # service_model_key_stats/2
  # ---------------------------------------------------------------------------

  describe "service_model_key_stats/2" do
    test "una fila por (api_key_id, model_requested) con costo y tokens" do
      service = service_fixture()
      key_a = service_api_key_fixture(service, %{label: "A"})
      key_b = service_api_key_fixture(service, %{label: "B"})

      service_log_fixture(service, %{
        api_key_id: key_a.id,
        model_requested: "gpt-4o-svc",
        provider_cost_usd: Decimal.new("0.100000"),
        prompt_tokens: 10,
        completion_tokens: 5
      })

      service_log_fixture(service, %{
        api_key_id: key_a.id,
        model_requested: "gpt-4o-svc",
        provider_cost_usd: Decimal.new("0.150000"),
        prompt_tokens: 20,
        completion_tokens: 8
      })

      service_log_fixture(service, %{
        api_key_id: key_b.id,
        model_requested: "gpt-4o-svc",
        provider_cost_usd: Decimal.new("0.300000"),
        prompt_tokens: 30,
        completion_tokens: 10
      })

      service_log_fixture(service, %{
        api_key_id: key_b.id,
        model_requested: "claude-svc",
        provider_cost_usd: Decimal.new("0.200000"),
        prompt_tokens: 40,
        completion_tokens: 12
      })

      # Log sin api_key_id: el grupo NULL del histórico.
      service_log_fixture(service, %{
        model_requested: "gpt-4o-svc",
        provider_cost_usd: Decimal.new("0.050000")
      })

      rows = Logs.service_model_key_stats(service.id)
      by_cell = Map.new(rows, &{{&1.api_key_id, &1.model_requested}, &1})

      assert map_size(by_cell) == 4

      cell_a = by_cell[{key_a.id, "gpt-4o-svc"}]
      assert cell_a.request_count == 2
      assert Decimal.eq?(cell_a.total_cost_usd, Decimal.new("0.250000"))
      assert cell_a.total_prompt_tokens == 30
      assert cell_a.total_completion_tokens == 13

      assert Decimal.eq?(
               by_cell[{key_b.id, "claude-svc"}].total_cost_usd,
               Decimal.new("0.200000")
             )

      assert Decimal.eq?(by_cell[{nil, "gpt-4o-svc"}].total_cost_usd, Decimal.new("0.050000"))

      # La suma de las celdas cuadra con el agregado del servicio.
      total =
        rows
        |> Enum.map(& &1.total_cost_usd)
        |> Enum.reduce(Decimal.new(0), &Decimal.add/2)

      # El agregado del servicio exige ventana explícita (`ensure_window!/2`):
      # sin `:from` devolvería "lo que sobrevivió a la retención" como total.
      # 7 días cubren los fixtures de este test.
      summary =
        Logs.service_stats(service.id,
          from: DateTime.add(DateTime.utc_now(), -7 * 86_400, :second)
        )

      assert Decimal.eq?(total, summary.total_cost_usd)
    end

    test "respeta la ventana :from" do
      service = service_fixture()
      key = service_api_key_fixture(service)

      now = DateTime.utc_now() |> DateTime.truncate(:second)
      from = DateTime.add(now, -3600, :second)

      service_log_fixture(service, %{
        api_key_id: key.id,
        model_requested: "m2",
        inserted_at: DateTime.add(from, -1, :second)
      })

      service_log_fixture(service, %{api_key_id: key.id, model_requested: "m1", inserted_at: now})

      rows = Logs.service_model_key_stats(service.id, from: from)
      assert Enum.map(rows, & &1.model_requested) == ["m1"]
    end
  end

  # `request_logs.error_message` es varchar(255) mientras el adapter recorta el
  # mensaje del vendor a 500: sin recorte el INSERT falla entero (Postgrex 22001
  # string_data_right_truncation) y la fila del rechazo se pierde.
  describe "error_message clamp" do
    test "un mensaje del vendor más largo que la columna se recorta y la fila se inserta" do
      long = String.duplicate("x", 400)

      {log, _tm} = log_fixture(%{error_message: long, status_code: 400})

      assert log.id
      assert log.error_message != long
      assert byte_size(log.error_message) <= 255
      assert String.ends_with?(log.error_message, "…")
    end

    test "el recorte no parte un carácter multibyte" do
      long = String.duplicate("á", 300)

      {log, _tm} = log_fixture(%{error_message: long, status_code: 400})

      assert byte_size(log.error_message) <= 255
      assert String.valid?(log.error_message)
      assert String.ends_with?(log.error_message, "…")
    end

    test "un mensaje que cabe en la columna viaja intacto" do
      {log, _tm} = log_fixture(%{error_message: "provider exploded", status_code: 500})
      assert log.error_message == "provider exploded"
    end
  end
end
