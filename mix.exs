defmodule SootGhost.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/soot-iot/soot_ghost"

  def project do
    [
      app: :soot_ghost,
      version: @version,
      elixir: "~> 1.19",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      name: "SootGhost",
      description:
        "An autonomous on-device LLM agent for Soot devices: told what happens on the " <>
          "device, acts through the device's Soot actions from sandboxed Lua, and reports " <>
          "everything it does to the backend. Runs on a Hailo-10H or any req_llm provider.",
      source_url: @source_url,
      package: package(),
      docs: [
        main: "readme",
        source_ref: "v#{@version}",
        extras: ["README.md", "MODELS.md", "CHANGELOG.md"]
      ],
      aliases: aliases(),
      dialyzer: [
        plt_add_apps: [:mix, :ex_unit],
        plt_core_path: "priv/plts",
        plt_local_path: "priv/plts",
        ignore_warnings: ".dialyzer_ignore.exs",
        list_unused_filters?: true
      ]
    ]
  end

  def cli do
    [preferred_envs: [check: :test, precommit: :test]]
  end

  # `credo`, `sobelow` and `format` are as in the other soot repositories and
  # what CI runs step by step. `check` is the nstandard set in one command.
  defp aliases do
    [
      format: "format --migrate",
      credo: "credo --strict",
      sobelow: "sobelow --config",
      check: [
        "hex.audit",
        "deps.audit",
        "compile --warnings-as-errors --force",
        "format --check-formatted",
        "credo --strict",
        "sobelow --config",
        "deps.unlock --check-unused",
        "spellweaver.check",
        "dialyzer"
      ],
      precommit: ["check", "test"]
    ]
  end

  defp package do
    [
      licenses: ["MIT"],
      files: ~w(lib .formatter.exs mix.exs README* MODELS* LICENSE* CHANGELOG*),
      links: %{"GitHub" => @source_url}
    ]
  end

  def application do
    [extra_applications: [:logger]]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  defp deps do
    [
      # The agent harness: loop, session, Lua sandbox. soot_ghost needs the
      # `Epix.Lua.Api` extension point (branch `lua-extension-apis`) to install
      # its `soot` and `ghost` tables into the sandbox.
      sibling(:epix, "../../epix", github: "lawik/epix", branch: "lua-extension-apis"),
      {:jason, "~> 1.4"},
      {:telemetry, "~> 1.0"},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.40", only: [:dev], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false},
      {:sobelow, "~> 0.19", only: [:dev, :test], runtime: false},
      {:spellweaver, "~> 0.1.8", only: [:dev, :test], runtime: false},

      # For the end-to-end test only: a real Soot device against the in-process
      # backend that soot_device_protocol ships for tests.
      sibling(:soot_device, "../soot_device",
        github: "soot-iot/soot_device",
        branch: "main",
        only: :test
      )

      # Not dependencies of this library, on purpose. The firmware adds what
      # it uses, and soot_ghost calls them only when they are loaded:
      #
      #   {:soot_device, github: "soot-iot/soot_device"}   # SootGhost.Device.Soot
      #   {:bodge_hailo, github: "lawik/bodge_hailo"}      # SootGhost.Hailo.Engine.Bodge
      #
      # bodge_hailo is a NIF that compiles against a HailoRT SDK, which a host
      # build does not have.
    ]
  end

  # A checkout next to this one wins over the git dependency, so the soot and
  # epix repositories can be worked on together.
  defp sibling(app, path, git_opts) do
    if File.dir?(Path.expand(path, __DIR__)),
      do: {app, [path: path] ++ Keyword.take(git_opts, [:only, :optional])},
      else: {app, git_opts}
  end
end
