defmodule HelyxCLI.MixProject do
  use Mix.Project

  @version "0.1.3"
  @source_url "https://github.com/yakshaverdev/helyx"

  def project do
    burrito? = burrito_enabled?()

    [
      app: :helyx_cli,
      version: @version,
      elixir: ">= 1.20.5 and < 2.0.0",
      description: "Standalone CLI for creating and managing Helyx products.",
      package: package(),
      escript: escript(),
      start_permanent: Mix.env() == :prod,
      lockfile: if(burrito?, do: "mix.burrito.lock", else: "mix.lock"),
      deps_path: if(burrito?, do: "deps_burrito", else: "deps"),
      build_path: if(burrito?, do: "_build_burrito", else: "_build"),
      releases: if(burrito?, do: releases(), else: []),
      deps: deps(burrito?),
      dialyzer: [
        plt_add_apps: [:mix, :ex_unit],
        plt_core_path: Path.join(Mix.Utils.mix_home(), "dialyxir/helyx_cli")
      ]
    ]
  end

  def application do
    [
      extra_applications: [:logger, :crypto, :inets, :public_key, :ssl],
      mod: {HelyxCLI.Application, []}
    ]
  end

  defp escript do
    [main_module: HelyxCLI.CLI, name: :helyx, emu_args: "+Bd"]
  end

  defp releases do
    [
      helyx: [
        steps: [:assemble, &Burrito.wrap/1],
        rel_templates_path: "rel",
        quiet: true,
        burrito: [
          targets: [
            macos_arm64: [os: :darwin, cpu: :aarch64],
            macos_x86_64: [os: :darwin, cpu: :x86_64],
            linux_x86_64: [os: :linux, cpu: :x86_64],
            linux_arm64: [os: :linux, cpu: :aarch64]
          ]
        ]
      ]
    ]
  end

  defp package do
    [
      files: ~w(lib priv rel mix.exs README.md),
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url}
    ]
  end

  defp deps(false) do
    [
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false}
    ]
  end

  defp deps(true) do
    [
      # Pinned to 1.5.0: uses execve() directly on Unix so TTY detection, raw mode,
      # and POSIX signals work natively (1.6.0 pipes stdout; burrito-elixir/burrito#234).
      {:burrito, "== 1.5.0", only: :prod, runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false}
    ]
  end

  defp burrito_enabled? do
    System.get_env("HELYX_BURRITO") in ["1", "true"]
  end
end
