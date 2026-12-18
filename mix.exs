defmodule CodexPooler.MixProject do
  use Mix.Project

  def project do
    [
      app: :codex_pooler,
      # x-release-please-start-version
      version: "0.17.18",
      # x-release-please-end
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      test_coverage: [tool: Six, minimum_coverage: 85.0, threshold: 85],
      aliases: aliases(),
      deps: deps(),
      dialyzer: [plt_add_apps: [:ex_unit, :mix], ignore_warnings: "dialyzer_ignore.exs", list_unused_filters: true],
      compilers: [:phoenix_live_view] ++ Mix.compilers(),
      listeners: [Phoenix.CodeReloader]
    ]
  end

  # Configuration for the OTP application.
  #
  # Type `mix help compile.app` for more information.
  def application do
    [
      mod: {CodexPooler.Application, []},
      extra_applications: [:logger, :runtime_tools, :xmerl]
    ]
  end

  def cli do
    [
      preferred_envs: [
        "test.partition_weights": :test,
        "test.product": :test,
        "test.tooling": :test,
        "test.unix": :test,
        coverage: :test,
        precommit: :test,
        quality: :test,
        "quality.credo": :test,
        "quality.dialyzer": :test,
        "quality.security": :test,
        "quality.xref": :test,
        "quality.i18n": :test,
        "codex_pooler.i18n.extract": :test,
        "codex_pooler.i18n.check": :test,
        "codex_pooler.i18n.tolgee": :test,
        "codex_pooler.i18n.scan": :test,
        six: :test,
        "six.detail": :test,
        "six.html": :test
      ]
    ]
  end

  # Specifies which paths to compile per environment.
  defp elixirc_paths(:dev), do: ["lib", "dev_support"]
  defp elixirc_paths(:test), do: ["lib", "dev_support", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Specifies your project dependencies.
  #
  # Type `mix help deps` for examples and options.
  defp deps do
    [
      {:argon2_elixir, "== 5.0.0"},
      {:phoenix, "== 1.8.19"},
      {:phoenix_ecto, "== 4.7.1"},
      {:ecto_sql, "== 3.15.0"},
      {:postgrex, "== 0.23.1"},
      {:phoenix_html, "== 4.4.0"},
      {:phoenix_live_reload, "== 1.7.0", only: :dev},
      {:phoenix_live_view, "== 1.2.18"},
      {:lazy_html, "== 0.1.17", only: :test},
      {:oban, "== 2.24.3"},
      {:phoenix_live_dashboard, "== 0.9.1", only: :dev},
      {:esbuild, "== 0.10.1", runtime: Mix.env() == :dev},
      {:tailwind, "== 0.5.2", runtime: Mix.env() == :dev},
      {:heroicons, github: "tailwindlabs/heroicons", tag: "v2.2.0", sparse: "optimized", app: false, compile: false, depth: 1},
      {:swoosh, "== 1.31.1"},
      {:gen_smtp, "== 1.3.0"},
      {:req, "== 0.7.5"},
      # Finch 0.24 closes an HTTP/1 connection after a request or response error before pooling it.
      # Mint 1.11 no longer closes one after a receive timeout, so an older Finch would pool it with the
      # abandoned response still pending and write the next request behind it. Keep Finch >= 0.24 with Mint >= 1.11.
      {:finch, "== 0.25.0"},
      {:mint, "== 1.12.1"},
      {:mint_web_socket, "== 1.0.6"},
      {:telemetry_metrics, "== 1.2.0"},
      {:telemetry_metrics_prometheus_core, "== 1.2.1"},
      {:telemetry_poller, "== 1.3.0"},
      {:zoneinfo, "== 0.1.9"},
      {:tz, "== 0.28.4"},
      {:credo, "== 1.7.19", only: [:dev, :test], runtime: false},
      {:dialyxir, "== 1.4.9", only: [:dev, :test], runtime: false},
      {:sobelow, "== 0.20.0", only: [:dev, :test], runtime: false},
      {:six, "== 0.4.3", only: :test},
      {:gettext, "== 1.1.0"},
      {:dns_cluster, "== 0.3.1"},
      {:websock, "== 0.5.4"},
      {:websock_adapter, "== 0.7.2"},
      {:bandit, "== 1.16.0"}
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
      dev: ["cmd npm install --prefix assets", "phx.server"],
      "ecto.setup": [
        "ecto.create",
        "ecto.migrate",
        "pricing.import_openai"
      ],
      "ecto.reset": ["ecto.drop", "ecto.setup"],
      test: ["codex_pooler.test"],
      "assets.setup": [
        "cmd npm ci --prefix assets",
        "tailwind.install --if-missing",
        "esbuild.install --if-missing"
      ],
      "assets.build": ["compile", "tailwind codex_pooler", "esbuild codex_pooler"],
      "assets.deploy": [
        "tailwind codex_pooler --minify",
        "esbuild codex_pooler --minify",
        "phx.digest"
      ],
      # Checked, never rewritten: a gate must not mutate the tree it judges.
      # Drone runs this as its own step and a green local `mix quality` used to
      # say nothing about it, so an unformatted line reached CI and failed the
      # build after the whole suite had already passed locally.
      "quality.format": ["format --check-formatted"],
      "quality.test_cleanup": ["cmd elixir dev_support/check_test_listener_cleanup.exs"],
      "quality.xref": [
        "compile --warnings-as-errors",
        "xref graph --format plain --label compile-connected --fail-above 0 --no-compile"
      ],
      "quality.credo": ["credo --strict"],
      "quality.dialyzer": ["compile --warnings-as-errors", "dialyzer --no-compile"],
      # Sobelow 0.20 applies the display and exit thresholds independently.
      "quality.security": ["sobelow --exit medium --threshold medium --skip"],
      "quality.i18n": ["gettext.extract --check-up-to-date", "codex_pooler.i18n.check", "codex_pooler.i18n.scan --check"],
      quality: [
        "quality.test_cleanup",
        "quality.format",
        "quality.xref",
        "quality.credo",
        "quality.dialyzer",
        "quality.security",
        "cmd mix quality.i18n"
      ],
      coverage: ["test --cover"],
      precommit: ["compile --warnings-as-errors", "deps.unlock --unused", "format", "test"]
    ]
  end
end
