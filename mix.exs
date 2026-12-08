defmodule Tokengate.MixProject do
  use Mix.Project

  def project do
    [
      app: :tokengate,
      version: "0.1.0",
      elixir: "~> 1.15",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps(),
      compilers: [:phoenix_live_view] ++ Mix.compilers(),
      listeners: [Phoenix.CodeReloader]
    ]
  end

  # Configuration for the OTP application.
  #
  # Type `mix help compile.app` for more information.
  def application do
    [
      mod: {Tokengate.Application, []},
      extra_applications: [:logger, :runtime_tools]
    ]
  end

  def cli do
    [
      preferred_envs: [precommit: :test]
    ]
  end

  # Specifies which paths to compile per environment.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Specifies your project dependencies.
  #
  # Type `mix help deps` for examples and options.
  defp deps do
    [
      {:phoenix, "~> 1.8.8"},
      {:phoenix_ecto, "~> 4.5"},
      {:ecto_sql, "~> 3.13"},
      {:postgrex, ">= 0.0.0"},
      {:phoenix_html, "~> 4.1"},
      {:phoenix_live_reload, "~> 1.2", only: :dev},
      {:phoenix_live_view, "~> 1.2.0"},
      {:lazy_html, ">= 0.1.0", only: :test},
      {:phoenix_live_dashboard, "~> 0.8.3"},
      {:esbuild, "~> 0.10", runtime: Mix.env() == :dev},
      {:tailwind, "~> 0.3", runtime: Mix.env() == :dev},
      {:heroicons,
       github: "tailwindlabs/heroicons",
       tag: "v2.2.0",
       sparse: "optimized",
       app: false,
       compile: false,
       depth: 1},
      {:swoosh, "~> 1.16"},
      {:req, "~> 0.5"},
      {:oban, "~> 2.19"},
      {:finch, "~> 0.19"},
      {:bcrypt_elixir, "~> 3.0"},
      {:anubis_mcp, "~> 2.2"},
      {:telemetry_metrics, "~> 1.0"},
      {:telemetry_poller, "~> 1.0"},
      {:gettext, "~> 1.0"},
      {:jason, "~> 1.2"},
      {:dns_cluster, "~> 0.2.0"},
      {:bandit, "~> 1.5"},
      {:tz, "~> 0.28"},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false}
    ]
  end

  # Aliases are shortcuts or tasks specific to the current project.
  # For example, to install project dependencies and perform other setup tasks, run:
  #
  #     $ mix setup
  #
  # See the documentation for `Mix` for more info on aliases.
  defp aliases do
    [
      setup: ["deps.get", "ecto.setup", "assets.setup", "assets.build"],
      "ecto.setup": ["ecto.create", "ecto.migrate", "run priv/repo/seeds.exs"],
      "ecto.demo": ["run priv/repo/demo_seeds.exs"],
      "ecto.reset": ["ecto.drop", "ecto.setup"],
      test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"],
      # Parallel suite across OS-process partitions (own VM + own DB each):
      # `mix test.parallel` == scripts/test-parallel.sh; pass -n/-p/-m through.
      "test.parallel": ["cmd scripts/test-parallel.sh"],
      "assets.setup": ["tailwind.install --if-missing", "esbuild.install --if-missing"],
      "assets.build": ["compile", "tailwind tokengate", "esbuild tokengate"],
      "assets.deploy": [
        "tailwind tokengate --minify",
        "esbuild tokengate --minify",
        "phx.digest"
      ],
      precommit: [
        "compile --warnings-as-errors",
        "deps.unlock --unused",
        # DOS audits, porque no ven lo mismo: `deps.audit` (mix_audit) consulta
        # la base de hex.pm y puede decir "No vulnerabilities found" mientras
        # `hex.audit` (EEF, sobre osv.dev) lista decenas. El gate de advisories
        # necesita los dos (hallazgo Crítico 2 de la auditoría 2026-11-08).
        #
        # `hex.audit` va con `cmd` (proceso Mix aparte) porque es una tarea del
        # ARCHIVO de Hex: después de `compile` dentro del mismo alias deja de
        # resolverse ("the task hex.audit could not be found").
        "deps.audit",
        "cmd mix hex.audit",
        "format",
        "gettext.extract --check-up-to-date",
        "test"
      ]
    ]
  end
end
