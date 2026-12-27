defmodule HelyxCLI.CodeBridge do
  @moduledoc """
  Migration bridge between standalone `helyx_cli` (owner of `helyx`) and Helyx
  Code's dedicated launcher `helyx-code-cli` (#933).

  Preserves existing Code invocations (`helyx code`, `helyx --app code`,
  `serve`, `pair`, `-p`, `--list`, `--new`, directory arguments, and bare
  `helyx` when Code is installed) while giving a clear installation hint when
  only `helyx_cli` is installed.
  """

  @code_bin "helyx-code-cli"
  @code_commands MapSet.new(~w(code serve pair mobile))
  @code_flags MapSet.new(~w(--app -p --print --list --all --new --resume --session --model))

  @doc "Locates the `helyx-code-cli` executable if Helyx Code is installed."
  @spec find_code_cli(keyword()) :: Path.t() | nil
  def find_code_cli(opts \\ []) do
    get_env = Keyword.get(opts, :get_env, &System.get_env/1)
    find_exe = Keyword.get(opts, :find_executable, &System.find_executable/1)
    file_regular? = Keyword.get(opts, :file_regular?, &File.regular?/1)

    override = get_env.("HELYX_CODE_CLI")

    cond do
      is_binary(override) and override != "" and file_regular?.(override) ->
        override

      is_binary(exe = find_exe.(@code_bin)) ->
        exe

      true ->
        fallback = Path.expand("~/.local/bin/#{@code_bin}")
        if file_regular?.(fallback), do: fallback, else: nil
    end
  end

  @doc """
  Detects a legacy Helyx Code launcher named `helyx` sitting earlier on `PATH`
  than `helyx_cli` so users upgrading from an older install get a clear warning.
  """
  @spec legacy_launcher_warning(keyword()) :: String.t() | nil
  def legacy_launcher_warning(opts \\ []) do
    get_env = Keyword.get(opts, :get_env, &System.get_env/1)
    read_file = Keyword.get(opts, :read_file, &File.read/1)
    path_env = get_env.("PATH") || ""

    path_env
    |> String.split(":", trim: true)
    |> Enum.find_value(&check_legacy_dir(&1, read_file))
  end

  defp check_legacy_dir(dir, read_file) do
    candidate = Path.join(dir, "helyx")

    with {:ok, content} <- read_file.(candidate),
         true <- String.contains?(content, "CodingAgent.CLI.main") do
      "Warning: legacy Helyx Code launcher found at #{candidate}. " <>
        "Re-run `mix helyx.install` (in apps/coding_agent) or remove #{candidate} so `helyx` resolves to helyx_cli."
    else
      _ -> nil
    end
  end

  @doc "Returns true when `argv` is a Helyx Code command or legacy invocation."
  @spec code_invocation?([String.t()], keyword()) :: boolean()
  def code_invocation?(argv, opts \\ [])

  def code_invocation?([], _opts), do: false

  def code_invocation?([first | _rest], opts) do
    dir? = Keyword.get(opts, :dir?, &File.dir?/1)

    MapSet.member?(@code_commands, first) or
      MapSet.member?(@code_flags, first) or
      Enum.any?(@code_flags, &String.starts_with?(first, &1 <> "=")) or
      dir?.(first)
  end

  @doc "Delegates `argv` to `helyx-code-cli`, preserving stdio and exit status."
  @spec delegate(Path.t(), [String.t()], keyword()) :: non_neg_integer()
  def delegate(executable, argv, opts \\ []) do
    runner = Keyword.get(opts, :run_cmd, &default_run_cmd/2)
    runner.(executable, argv)
  end

  @doc "Helpful message shown when a user runs a Helyx Code command without Code installed."
  @spec install_hint([String.t()]) :: String.t()
  def install_hint(argv) do
    cmd = Enum.join(["helyx" | argv], " ")

    """
    `#{cmd}` requires Helyx Code (`#{@code_bin}`), which is not installed.

    Install Helyx Code from the repository:
      cd apps/coding_agent && mix helyx.install

    Or run `helyx new <app>` to create a standalone Helyx product.
    """
    |> String.trim_trailing()
  end

  defp default_run_cmd(executable, argv) do
    {_output, status} =
      System.cmd(executable, argv,
        into: IO.stream(:stdio, :line),
        stderr_to_stdout: false
      )

    status
  end
end
