defmodule Tokengate.ProdSeedTest do
  @moduledoc """
  El seed de producción (`priv/repo/seeds_prod.exs`) es lo que
  `Tokengate.Release.setup/0` evalúa en cada arranque de contenedor
  (`docker/entrypoint.sh`). Tiene que crear el admin y NADA más.

  Regresión que esto fija: `Release.seed/0` apuntaba a `priv/repo/seeds.exs`, el
  dataset de desarrollo, así que cada deploy sembraba en prod
  `dev@tokengate.local` / `tester@tokengate.local` (contraseña pública en este
  repo), el grupo `devs`/`qa`, el servicio `ci-bot`, modelos, API keys de
  proveedor placeholder, ofertas y rutas.
  """

  use Tokengate.DataCase, async: false

  alias Tokengate.Accounts.{ApiKey, Group, GroupMember, Service, User}
  alias Tokengate.Credits.Topup
  alias Tokengate.Providers.{Model, ProviderApiKey, ProviderModel}
  alias Tokengate.Repo

  @admin_email "prod-admin@example.com"
  @admin_password "s3cr3t-de-prod-123456"
  @override_password "override-secreto-98765"

  # Todo lo que crea el seed de desarrollo. Nada de esto puede aparecer acá.
  @demo_emails ~w(dev@tokengate.local tester@tokengate.local)
  @demo_groups ~w(devs qa)
  @demo_services ~w(ci-bot)
  @demo_models ~w(gpt-5-nano glm-5.2 text-embedding qwen3-tts)

  setup do
    previous = %{
      "TOKENGATE_ADMIN_EMAIL" => System.get_env("TOKENGATE_ADMIN_EMAIL"),
      "TOKENGATE_ADMIN_PASSWORD" => System.get_env("TOKENGATE_ADMIN_PASSWORD"),
      "TOKENGATE_RESET_PASSWORD_EMAIL" => System.get_env("TOKENGATE_RESET_PASSWORD_EMAIL"),
      "TOKENGATE_RESET_PASSWORD" => System.get_env("TOKENGATE_RESET_PASSWORD")
    }

    System.put_env("TOKENGATE_ADMIN_EMAIL", @admin_email)
    System.put_env("TOKENGATE_ADMIN_PASSWORD", @admin_password)
    System.delete_env("TOKENGATE_RESET_PASSWORD_EMAIL")
    System.delete_env("TOKENGATE_RESET_PASSWORD")

    on_exit(fn ->
      for {var, value} <- previous do
        if value, do: System.put_env(var, value), else: System.delete_env(var)
      end
    end)

    :ok
  end

  defp eval_prod_seed, do: Code.eval_file(Tokengate.Release.seeds_file())

  test "Release.seed/0 evalúa el seed de producción, no el dataset de desarrollo" do
    path = Tokengate.Release.seeds_file()

    assert Path.basename(path) == "seeds_prod.exs"
    assert File.exists?(path)
  end

  test "crea el admin y nada más" do
    # The catalog sync materializes the code-level offers (Token Plan's
    # `decision-model`) on boot, outside the seed: the seed must add none.
    provider_models_before = Repo.aggregate(ProviderModel, :count)

    eval_prod_seed()

    admin = Repo.get_by(User, email: @admin_email)
    assert admin.global_role == "admin"
    assert Repo.aggregate(User, :count) == 1

    for email <- @demo_emails, do: assert(Repo.get_by(User, email: email) == nil)
    for name <- @demo_groups, do: assert(Repo.get_by(Group, name: name) == nil)
    for name <- @demo_services, do: assert(Repo.get_by(Service, name: name) == nil)
    for name <- @demo_models, do: assert(Repo.get_by(Model, name: name) == nil)

    refute Repo.exists?(GroupMember)
    assert Repo.aggregate(ApiKey, :count) == 0
    assert Repo.aggregate(ProviderApiKey, :count) == 0
    assert Repo.aggregate(ProviderModel, :count) == provider_models_before
    assert Repo.aggregate(Topup, :count) == 0
  end

  test "es idempotente: correrlo dos veces no duplica el admin" do
    eval_prod_seed()
    eval_prod_seed()

    assert Repo.aggregate(User, :count) == 1
  end

  test "sin TOKENGATE_ADMIN_PASSWORD no crea ningún usuario" do
    System.delete_env("TOKENGATE_ADMIN_PASSWORD")

    eval_prod_seed()

    assert Repo.aggregate(User, :count) == 0
  end

  describe "override de contraseña por entorno" do
    test "cambia la contraseña del usuario indicado y corta sus sesiones" do
      eval_prod_seed()
      admin = Repo.get_by(User, email: @admin_email)

      System.put_env("TOKENGATE_RESET_PASSWORD_EMAIL", @admin_email)
      System.put_env("TOKENGATE_RESET_PASSWORD", @override_password)

      eval_prod_seed()

      assert {:ok, updated} =
               Tokengate.Accounts.authenticate_user(@admin_email, @override_password)

      assert updated.id == admin.id
      assert updated.session_version == admin.session_version + 1

      assert {:error, :unauthorized} =
               Tokengate.Accounts.authenticate_user(@admin_email, @admin_password)
    end

    test "es idempotente: si la contraseña ya coincide no toca el usuario" do
      System.put_env("TOKENGATE_RESET_PASSWORD_EMAIL", @admin_email)
      System.put_env("TOKENGATE_RESET_PASSWORD", @admin_password)

      eval_prod_seed()
      before = Repo.get_by(User, email: @admin_email)

      eval_prod_seed()

      after_run = Repo.get_by(User, email: @admin_email)
      assert after_run.password_hash == before.password_hash
      assert after_run.session_version == before.session_version
    end

    test "con una sola de las dos variables no hace nada" do
      System.put_env("TOKENGATE_RESET_PASSWORD_EMAIL", @admin_email)

      eval_prod_seed()
      admin = Repo.get_by(User, email: @admin_email)

      assert {:ok, _} = Tokengate.Accounts.authenticate_user(@admin_email, @admin_password)
      assert admin.session_version == 0
    end

    test "un email sin usuario no falla ni crea cuentas" do
      System.put_env("TOKENGATE_RESET_PASSWORD_EMAIL", "nadie@example.com")
      System.put_env("TOKENGATE_RESET_PASSWORD", @override_password)

      eval_prod_seed()

      assert Repo.aggregate(User, :count) == 1
    end

    test "una contraseña inválida se reporta y se ignora: el boot sigue y no filtra el valor" do
      eval_prod_seed()
      before = Repo.get_by(User, email: @admin_email)

      System.put_env("TOKENGATE_RESET_PASSWORD_EMAIL", @admin_email)
      System.put_env("TOKENGATE_RESET_PASSWORD", "corta")

      output =
        ExUnit.CaptureIO.capture_io(fn -> eval_prod_seed() end)

      assert output =~ "TOKENGATE_RESET_PASSWORD for #{@admin_email} ignored"
      assert output =~ "should be at least 12 character(s)"
      assert output =~ "received 5 character(s)"
      assert output =~ "password NOT changed"
      refute output =~ "corta"
      refute output =~ "%{count}"

      after_run = Repo.get_by(User, email: @admin_email)
      assert after_run.password_hash == before.password_hash
      assert {:ok, _} = Tokengate.Accounts.authenticate_user(@admin_email, @admin_password)
    end
  end

  test "un TOKENGATE_ADMIN_PASSWORD inválido se reporta y se ignora: no crea usuario ni tumba el boot" do
    long_email = "admin-corto@example.com"
    System.put_env("TOKENGATE_ADMIN_EMAIL", long_email)
    System.put_env("TOKENGATE_ADMIN_PASSWORD", "corta")

    output =
      ExUnit.CaptureIO.capture_io(fn -> eval_prod_seed() end)

    assert output =~ "admin NOT created"
    assert output =~ "should be at least 12 character(s)"
    refute output =~ "corta"
    assert Repo.get_by(User, email: long_email) == nil
  end

  test "rerank is served by /v1/rerank and is not a legacy oMLX builtin" do
    alias Tokengate.Providers.Catalog

    refute "omlx" in Catalog.code_provider_keys()
    assert "rerank" in Catalog.served_capabilities()
  end
end
