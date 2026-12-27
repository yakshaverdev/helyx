defmodule HelyxCLI.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/yakshaverdev/helyx"

  def project do
    [
      app: :helyx_cli,
      version: @version,
      elixir: ">= 1.20.5 and < 2.0.0",
      description: "Standalone CLI for creating and managing Helyx products.",
      package: package(),
      escript: escript(),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      dialyzer: [
        plt_add_apps: [:mix, :ex_unit],
        plt_core_path: Path.join(Mix.Utils.mix_home(), "dialyxir/helyx_cli")
      ]
    ]
  end

  def application do
    [extra_applications: [:logger, :crypto, :inets, :public_key, :ssl]]
  end

  defp escript do
    [main_module: HelyxCLI.CLI, name: :helyx]
  end

  defp package do
    [
      files: ~w(lib mix.exs README.md),
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url}
    ]
  end

  defp deps do
    [
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false}
    ]
  end
end
