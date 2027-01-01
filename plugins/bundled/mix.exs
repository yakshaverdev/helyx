defmodule Helyx.Plugins.MixProject do
  use Mix.Project

  @source_url "https://github.com/yakshaverdev/helyx"

  def project do
    [
      app: :helyx_plugins,
      version: "0.1.3",
      elixir: ">= 1.20.5 and < 2.0.0",
      description: "Bundled plugins, Hub, and WebSocket transport/client for Helyx.",
      package: package(),
      elixirc_paths: elixirc_paths(Mix.env()),
      compilers: Mix.compilers() ++ [:helyx_watchdog],
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      # Test helpers in test/support call ExUnit.Assertions, and root beams
      # analyzed here include a Mix task; neither :ex_unit nor :mix is in the default PLT.
      dialyzer: [plt_add_apps: [:mix, :ex_unit]] ++ dialyzer_paths(:helyx_plugins)
    ]
  end

  defp package do
    [
      files:
        ~w(lib c_src priv/desktop_types priv/guides priv/models_dev.json priv/ui priv/wire mix.exs LICENSE),
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url}
    ]
  end

  # A change to a path dependency never triggers a PLT check, so the path
  # dependencies stay out of the PLT and their beams are analyzed on each
  # run. The projects run Dialyzer in parallel, and Dialyxir writes a core
  # PLT with no lock, so each project has its own core PLT folder.
  defp dialyzer_paths(app) do
    path_deps = for {dep, opts} <- deps(), is_list(opts), opts[:path], do: dep

    [
      plt_core_path: Path.join(Mix.Utils.mix_home(), "dialyxir/#{app}"),
      plt_ignore_apps: path_deps,
      paths: for(a <- [app | path_deps], do: "_build/#{Mix.env()}/lib/#{a}/ebin")
    ]
  end

  def application do
    [
      mod: {Helyx.Plugins.Application, []},
      extra_applications: [:logger],
      included_applications: [:esbuild]
    ]
  end

  # The root's test helpers that need only Core are shared, so that each has
  # one copy.
  defp elixirc_paths(:test),
    do: [
      "lib",
      "test/support",
      Path.expand("../../test/support/shared", __DIR__)
    ]

  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      helyx_dep(),
      {:req, "~> 0.5"},
      {:mint, "~> 1.6"},
      {:bandit, "~> 1.16.0"},
      {:websock, "~> 0.5.3"},
      {:thousand_island, "~> 1.6.0"},
      {:plug, "~> 1.16"},
      # Provider attempt events.
      {:telemetry, "~> 1.0"},
      # The SQLite store of Helyx.Hub.
      {:exqlite, "~> 0.42"},
      {:yaml_elixir, "~> 2.12"},
      # The IANA time zones of local wall-clock schedules (Helyx.Hub.Schedules).
      {:tz, "~> 0.28"},
      # Zero-Node native esbuild binary for bundling product Desktop UI screens.
      {:esbuild, "~> 0.10"},
      {:stream_data, "~> 1.2", only: :test},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false}
    ]
  end

  defp helyx_dep do
    if hex_package_build?() or not File.dir?(Path.expand("../../lib/helyx", __DIR__)) do
      {:helyx, "~> 0.1.0"}
    else
      {:helyx, path: "../.."}
    end
  end

  defp hex_package_build? do
    System.get_env("HEX_BUILD") == "1" or
      Enum.any?(System.argv(), &(&1 in ["hex.build", "hex.publish"]))
  end
end
