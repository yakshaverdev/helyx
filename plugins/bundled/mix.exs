defmodule Helyx.Plugins.MixProject do
  use Mix.Project

  @source_url "https://github.com/yakshaverdev/helyx"

  def project do
    [
      app: :helyx_plugins,
      version: "0.1.0",
      elixir: "~> 1.19",
      description: "Bundled plugins, Hub, and WebSocket transport/client for Helyx.",
      package: package(),
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      # The test helpers in test/support call ExUnit.Assertions; :ex_unit is
      # not in the default PLT.
      dialyzer: [plt_add_apps: [:ex_unit]] ++ dialyzer_paths(:helyx_plugins)
    ]
  end

  defp package do
    [
      files: ~w(lib priv mix.exs),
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
    [extra_applications: [:logger]]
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
      {:bandit, "~> 1.12.5"},
      {:websock, "~> 0.5.3"},
      {:mint_web_socket, "~> 1.0"},
      # A dependency of Bandit, pinned below 1.6.0, which was two days old
      # when #660 added Bandit.
      {:thousand_island, "~> 1.5.0"},
      {:plug, "~> 1.16"},
      # The attempt events of a provider, and `Helyx.Telemetry.Recorder`
      # (docs/features/provider-telemetry.md). It is in the lock already, as
      # a dependency of Req and Bandit.
      {:telemetry, "~> 1.0"},
      # The SQLite store of Helyx.Hub (docs/features/hub.md, decision 9).
      {:exqlite, "~> 0.42"},
      {:yaml_elixir, "~> 2.12"},
      # The IANA time zones of local wall-clock schedules (Helyx.Hub.Schedules).
      {:tz, "~> 0.28"},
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
