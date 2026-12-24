defmodule Helyx.TUI.MixProject do
  use Mix.Project

  @source_url "https://github.com/yakshaverdev/helyx"

  def project do
    [
      app: :helyx_tui,
      version: "0.1.0",
      elixir: ">= 1.20.5 and < 2.0.0",
      description: "Optional terminal user interface client for Helyx.",
      package: package(),
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      # The test helpers in test/support call ExUnit.Assertions, and the
      # beams of the root that Dialyzer analyzes here hold a Mix task;
      # neither :ex_unit nor :mix is in the default PLT.
      dialyzer: [plt_add_apps: [:mix, :ex_unit]] ++ dialyzer_paths(:helyx_tui)
    ]
  end

  defp package do
    [
      files: ~w(lib mix.exs),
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

  defp elixirc_paths(:test) do
    [
      "lib",
      "test/support",
      Path.expand("../../test/support/shared", __DIR__),
      Path.expand("../bundled/test/support/wire_client.ex", __DIR__),
      Path.expand("../bundled/test/support/wire_fixtures.ex", __DIR__)
    ]
  end

  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      helyx_dep(),
      helyx_plugins_dep(),
      {:ex_ratatui, "~> 0.14"},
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

  defp helyx_plugins_dep do
    if hex_package_build?() or not File.dir?(Path.expand("../bundled/lib/helyx", __DIR__)) do
      {:helyx_plugins, "~> 0.1.0"}
    else
      {:helyx_plugins, path: "../bundled"}
    end
  end

  defp hex_package_build? do
    System.get_env("HEX_BUILD") == "1" or
      Enum.any?(System.argv(), &(&1 in ["hex.build", "hex.publish"]))
  end
end
