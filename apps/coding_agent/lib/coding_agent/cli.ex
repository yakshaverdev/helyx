defmodule CodingAgent.CLI do
  @default_model "claude-code/sonnet"

  @usage """
  helyx code [directory] | helyx --app code [directory]
  helyx -p prompt [directory] [--model provider/model | --resume]
  helyx -p prompt --session id
  helyx --list [--all] [directory]
  helyx serve [--host ip] [--port n] [--public host:port] [--model provider/model]
  helyx pair --client name
  helyx mobile publish --version ver --runtime-version rt --platform ios|android|all (--bundle file | --export-dir dir)
  helyx --version | --help
  """

  @moduledoc """
  The command line of the coding agent, for the `helyx` release and for
  `mix helyx`:

  #{String.replace(@usage, ~r/^/m, "    ")}
  `directory` is the session's working directory and defaults to the current
  one. `--model` names the model of a new session, and a new session with no
  `--model` takes the default model of the server, `#{@default_model}` unless a
  `helyx serve` sets another; `fake/echo` runs without a key. `--resume` and
  `--session` keep the saved model, so they do not combine with `--model`.
  `-p` (`--print`) runs one prompt over the wire against the server of the data
  folder (starting `helyx serve` in the background when installed, or in this VM
  under `mix helyx`). `--list` reads saved sessions directly from `helyx.db`.
  `serve` runs the headless server, `pair` mints a one-time pairing link, and
  `code` (or `--app code`) opens Helyx Code, the desktop app, on the server of
  the data folder (`CodingAgent.AppLauncher`). The design is in
  `docs/features/local-release.md`, `docs/features/session-list.md`,
  `docs/features/print-mode.md`, `docs/features/serve.md`, and
  `docs/features/pairing.md`.
  """

  alias CodingAgent.AppLauncher
  alias CodingAgent.CLI.Mobile
  alias CodingAgent.CLI.Pair
  alias CodingAgent.Lease
  alias CodingAgent.Print
  alias CodingAgent.SessionList
  alias Helyx.Tool.Bash

  @switches [
    model: {:string, "--model provider/model", "the model, default #{@default_model}"},
    resume:
      {:boolean, "--resume",
       "with -p, continue the newest session of the directory with a message"},
    session:
      {:string, "--session id", "with -p, continue the session with this id, in its folder"},
    list: {:boolean, "--list", "print the sessions of the directory, newest first"},
    all: {:boolean, "--all", "with --list, the sessions of every folder"},
    print: {:string, "-p prompt", "run one prompt and print the answer (--print)"},
    host: {:string, "--host ip", "with serve, the address to listen on, default 127.0.0.1"},
    port: {:integer, "--port n", "with serve, the port, 0 to 65535; default 0, a free port"},
    public:
      {:string, "--public host:port",
       "with serve, a second listener of the wire with TLS, the address a link carries"},
    client:
      {:string, "--client name",
       "with pair, the name of a client app, 1 to 64 bytes of a-z, 0-9, and _"},
    app: {:string, "--app name", "open a desktop app on the server; code is Helyx Code"},
    version: {:boolean, "--version", "print the version"},
    help: {:boolean, "--help", "print this help (-h)"}
  ]

  @types for {name, {type, _form, _text}} <- @switches, do: {name, type}
  @forms for {_name, {_type, form, _text}} <- @switches, do: form
  @options "the options are #{Enum.join(Enum.drop(@forms, -1), ", ")}, and #{List.last(@forms)}"

  @help """
  usage: #{String.replace(@usage, "\nhelyx", "\n       helyx")}
  options:
  #{for {_name, {_type, form, text}} <- @switches, into: "", do: "  #{String.pad_trailing(form, 24)}#{text}\n"}
  exit status: 0 on success, 1 on an error, and 2 for an unknown --app. With -p, 0 when the
  turn ends normally, 1 when it fails, is aborted, or stops at the output limit, 143 on
  SIGTERM, and 129 on SIGHUP.
  serve runs until SIGTERM (or, through the launcher, any signal that ends a process but a
  fault signal) and then exits 0; 1 when it does not start, when a server holds the data
  folder or runs in the VM, or when the server stops by a failure or a closed output.
  """

  @no_tui_error "the terminal UI was removed; use `helyx code [directory]` for the desktop app, " <>
                  "`helyx -p prompt [directory]` for print mode, or `helyx --help`"

  @conflicts [
    {:model, :resume, "; a resumed session keeps its saved model"},
    {:model, :session, "; a resumed session keeps its saved model"},
    {:directory, :session, "; the session runs in the folder of its header"},
    {:resume, :session, ""},
    {:list, :model, ""},
    {:list, :resume, ""},
    {:list, :session, ""},
    {:print, :list, ""},
    {:directory, :all, ""}
  ]

  @needs [
    all: :list,
    model: :print,
    resume: :print,
    session: :print,
    host: :serve,
    port: :serve,
    public: :serve,
    client: :pair
  ]

  @doc """
  Runs the CLI with `argv` and returns the exit status. A bad argument prints
  one line on stderr and returns 1. `--version`, `--help`, bare `helyx`, and
  `--list` return 0 on success. `-p` runs print mode (`CodingAgent.Print.main/2`)
  and halts the VM. Tests pass their own `halt`.
  """
  @spec main([String.t()], Print.halt()) :: term()
  def main(argv, halt \\ &:erlang.halt(&1, flush: false)) do
    release_version = System.get_env("RELEASE_VSN")
    launcher = System.get_env("HELYX_LAUNCHER")
    server_log = System.get_env("HELYX_SERVER_LOG")

    case Lease.acquire(System.get_env()) do
      {:ok, lease} ->
        System.put_env(command_env(System.get_env()))
        # Release before halting because print mode halts the VM directly, bypassing `after`.
        halt = fn status ->
          Lease.release(lease)
          halt.(status)
        end

        try do
          result(start(argv, release_version, launcher, server_log, halt))
        after
          Lease.release(lease)
        end

      {:error, text} ->
        result({:error, text})
    end
  end

  defp result(:ok), do: 0
  defp result(status) when is_integer(status), do: status

  defp result({:error, text}) do
    # Redact pairing links in case a user passed one in the wrong argument position.
    IO.puts(:stderr, "helyx: " <> hide_pair_links(text))
    1
  end

  defp hide_pair_links(text),
    do: String.replace(text, ~r/helyx-pair:[^\s"']{16,}/, "helyx-pair:...")

  @doc false
  # Strip Elixir release variables so child commands see the user's shell environment.
  @spec command_env(%{String.t() => String.t()}) :: [{String.t(), String.t() | nil}]
  def command_env(env) do
    deleted =
      for {name, _value} <- env,
          String.starts_with?(name, "RELEASE_") or
            name in ~w(ROOTDIR BINDIR EMU PROGNAME HELYX_LAUNCHER HELYX_SERVER_LOG),
          do: {name, nil}

    [{"PATH", command_path(env)} | deleted]
  end

  defp command_path(%{"PATH" => path, "RELEASE_ROOT" => root}) do
    path
    |> String.split(":")
    |> Enum.drop_while(&(&1 == root or String.starts_with?(&1, root <> "/")))
    |> case do
      [] -> nil
      rest -> Enum.join(rest, ":")
    end
  end

  defp command_path(env), do: env["PATH"]

  defp start(["mobile" | rest], _release_version, _launcher, _server_log, _halt),
    do: Mobile.run(rest, sessions_dir())

  defp start(argv, release_version, launcher, server_log, halt) do
    {command, argv} = split_command(argv)

    with {:ok, opts, args} <- parse(argv) do
      dispatch(command, opts, args, release_version, launcher, server_log, halt)
    end
  end

  defp split_command([command | rest]) when command in ["serve", "pair", "code"],
    do: {command, rest}

  defp split_command(argv), do: {nil, argv}

  defp dispatch(command, opts, args, release_version, launcher, server_log, halt) do
    cond do
      opts[:help] -> IO.write(@help)
      opts[:version] -> IO.puts("helyx " <> version(release_version))
      true -> run_command(command, opts, args, launcher, server_log, halt)
    end
  end

  defp run_command("serve", opts, args, _launcher, server_log, _halt),
    do: serve(opts, args, server_log)

  defp run_command("pair", opts, args, _launcher, _server_log, _halt),
    do: Pair.run(opts, args, sessions_dir())

  defp run_command(command, opts, args, launcher, _server_log, halt) do
    if command == "code" or opts[:app],
      do: app(opts[:app] || "code", opts, args, launcher),
      else: run_default(opts, args, launcher, halt)
  end

  defp version(nil), do: "#{Application.spec(:coding_agent, :vsn)} (source)"
  defp version(release_version), do: release_version

  defp run_default([], [], _launcher, _halt), do: IO.write(@help)

  defp run_default(opts, args, launcher, halt) do
    with :ok <- check_combination(opts, args), do: dispatch_default(opts, args, launcher, halt)
  end

  defp dispatch_default(opts, args, launcher, halt) do
    cond do
      opts[:list] -> list(opts[:all] == true, args)
      opts[:print] -> Print.main(fn -> print(opts, args, launcher) end, halt)
      true -> {:error, @no_tui_error}
    end
  end

  defp check_combination(opts, args) do
    given = for {name, value} <- opts, value, do: name
    given = if args == [], do: given, else: [:directory | given]

    with nil <- Enum.find(@conflicts, fn {a, b, _reason} -> a in given and b in given end),
         nil <- Enum.find(@needs, fn {a, b} -> a in given and b not in given end) do
      :ok
    else
      {a, b, reason} -> {:error, "#{switch(a)} does not combine with #{switch(b)}#{reason}"}
      {a, b} -> {:error, "#{switch(a)} needs #{switch(b)}"}
    end
  end

  defp serve(opts, [], server_log) do
    with :ok <- serve_switches(opts),
         {:ok, ip} <- ip(Keyword.get(opts, :host, "127.0.0.1")),
         {:ok, port} <- port(Keyword.get(opts, :port, 0)),
         {:ok, public} <- Pair.public_option(opts[:public]),
         {:ok, _apps} <- Application.ensure_all_started(:coding_agent) do
      run = fn ->
        CodingAgent.Serve.run(
          sessions_dir: sessions_dir(),
          model: Keyword.get(opts, :model, @default_model),
          ip: ip,
          port: port,
          public: public
        )
      end

      result =
        if server_log,
          do: CodingAgent.LogFile.run(server_log, fn _held -> run.() end),
          else: run.()

      with {:error, text} <- result, do: {:error, CodingAgent.clean_line(text)}
    end
  end

  defp serve(_opts, args, _server_log),
    do: {:error, "serve takes no directory argument, got: #{inspect(args)}"}

  defp serve_switches(opts) do
    case Enum.find(Keyword.keys(opts), &(&1 not in [:host, :port, :model, :public])) do
      nil -> :ok
      name -> {:error, "#{switch(name)} does not combine with serve"}
    end
  end

  defp app(name, opts, args, launcher) do
    with :ok <- app_switches(opts),
         {:ok, cwd} <- cwd(args) do
      dir = sessions_dir()
      # Without a launcher the server lives in this VM, so the app runs in the foreground.
      AppLauncher.run(name, dir, cwd, &start_app_server(dir, launcher, &1), wait: launcher == nil)
    end
  end

  defp start_app_server(dir, launcher, fun) do
    with {:ok, _apps} <- Application.ensure_all_started(:coding_agent),
         do: with_server([sessions_dir: dir], launcher, &server_ready(&1, fun))
  end

  defp app_switches(opts) do
    case Enum.find(Keyword.keys(opts), &(&1 != :app)) do
      nil -> :ok
      name -> {:error, "#{switch(name)} does not combine with --app"}
    end
  end

  defp server_ready({:ok, client}, fun) do
    :ok = CodingAgent.Wire.close(client)
    fun.(:ok)
  end

  defp server_ready({:error, text}, _fun), do: {:error, text}

  defp ip(host) do
    with {:error, _} <- :inet.parse_address(String.to_charlist(host)),
         do: {:error, "--host takes an IP address, got: #{inspect(host)}"}
  end

  defp port(port) when port in 0..65_535, do: {:ok, port}
  defp port(port), do: {:error, "--port takes 0 to 65535, got: #{port}"}

  defp switch(:directory), do: "a directory argument"
  defp switch(:serve), do: "serve"
  defp switch(:pair), do: "pair"
  defp switch(name), do: "--#{name}"

  defp run_opts(opts, args) do
    if opts[:session],
      do: {:ok, []},
      else: with({:ok, cwd} <- cwd(args), do: {:ok, [cwd: cwd]})
  end

  defp cwd([]), do: check_dir(File.cwd!())
  defp cwd([directory]), do: check_dir(Path.expand(directory))
  defp cwd(args), do: {:error, "expected at most one directory argument, got: #{inspect(args)}"}

  defp check_dir(cwd) do
    if File.dir?(cwd), do: {:ok, cwd}, else: {:error, "not a directory: #{inspect(cwd)}"}
  end

  defp list(all?, args) do
    with {:ok, scope} <- list_scope(all?, args) do
      case read_saved(sessions_dir(), scope) do
        {:ok, items} -> Enum.each(items, &IO.puts(SessionList.line(&1, all?)))
        {:error, reason} -> {:error, CodingAgent.error_text({:list, reason})}
      end
    end
  end

  defp list_scope(true, _args), do: {:ok, :all}
  defp list_scope(false, args), do: cwd(args)

  defp read_saved(dir, scope) do
    case Helyx.Store.with_db(dir, &list_with_schema(&1, scope)) do
      {:ok, {:ok, items, _next}} -> {:ok, items}
      {:ok, {:error, reason}} -> {:error, reason}
      {:error, :not_found} -> {:ok, []}
      {:error, reason} -> {:error, reason}
    end
  end

  defp list_with_schema(db, scope) do
    case Helyx.Store.Sqlite.check_schema(db) do
      {:ok, :ready} -> Helyx.Store.list_saved(db, scope, 256)
      {:ok, :init} -> {:ok, [], nil}
      {:error, _reason} = error -> error
    end
  end

  defp sessions_dir,
    do: Application.get_env(:coding_agent, :sessions_dir) || Path.expand("~/.helyx/sessions")

  defp print(opts, args, launcher) do
    with {:ok, run} <- run_opts(opts, args),
         {:ok, prompt} <- Print.prompt(opts[:print]),
         do: launch(opts, [prompt: prompt] ++ run, launcher)
  end

  defp launch(opts, extra, launcher) do
    run = [resume: opts[:session] || Keyword.get(opts, :resume, false)] ++ extra

    result =
      with {:ok, _apps} <- Application.ensure_all_started(:coding_agent),
           do:
             with_server([sessions_dir: sessions_dir()] ++ run, launcher, &answer(opts, run, &1))

    case result do
      {:error, reason} -> {:error, error_text(reason, opts[:session])}
      result -> result
    end
  end

  defp answer(opts, run, {:ok, client}),
    do: CodingAgent.print(client, Keyword.take(opts, [:model]) ++ run)

  defp answer(_opts, _run, {:error, text}), do: {:error, {:attach, text}}

  defp with_server(run, launcher, fun) do
    dir = run[:sessions_dir]

    case connect(dir) do
      {:error, text} ->
        fun.({:error, text})

      found ->
        with :ok <- check_tools(found), do: server(found, dir, launcher, fun)
    end
  end

  defp connect(dir), do: CodingAgent.Attach.connect(dir)

  defp server({:ok, client}, _dir, _launcher, fun), do: fun.({:ok, client})
  defp server(:none, dir, nil, fun), do: CodingAgent.Attach.serve(dir, @default_model, fun)
  defp server(:none, dir, launcher, fun), do: fun.(CodingAgent.Attach.start(dir, launcher))

  # Only check tools and lock before launching a new server; a running server already checked.
  defp check_tools(:none) do
    with :ok <- available(), do: lock_available()
  end

  defp check_tools(_found), do: :ok

  defp available do
    with {:error, reason} <- Bash.check(),
         do: {:error, {:tool_unavailable, Bash.name(), reason}}
  end

  defp lock_available do
    case CodingAgent.Lock.check() do
      :ok ->
        :ok

      {:error, {:lock_failed, reason}} ->
        {:error, {:attach, "could not test the lock of the data folder: " <> reason}}
    end
  end

  defp error_text(:not_found, id) when is_binary(id),
    do: CodingAgent.clean_line("no session #{inspect(id)}")

  defp error_text(reason, _id), do: CodingAgent.error_text(reason)

  # Validate UTF-8 first because OptionParser raises UnicodeConversionError on non-UTF-8 switches.
  defp parse(argv) do
    if bad = Enum.find(argv, &(not String.valid?(&1))) do
      {:error, "an argument is not UTF-8: #{inspect(bad, binaries: :as_strings)}"}
    else
      case OptionParser.parse(join_values(argv), strict: @types, aliases: [p: :print, h: :help]) do
        {opts, args, []} ->
          {:ok, opts, args}

        {_, _, invalid} ->
          {:error,
           "unknown option or bad value: #{Enum.map_join(invalid, ", ", &option_text/1)}; " <>
             @options}
      end
    end
  rescue
    # OptionParser also raises on malformed UTF-8 switches such as "-=".
    ArgumentError -> {:error, "bad option in #{inspect(argv)}; #{@options}"}
  end

  # Join `--session` and `-p`/`--print` values with `=` so leading "-" values aren't parsed as switches.
  defp join_values(["--" | _] = rest), do: rest
  defp join_values(["--session", id | rest]), do: ["--session=" <> id | join_values(rest)]

  defp join_values([switch, text | rest]) when switch in ["-p", "--print"],
    do: ["--print=" <> text | join_values(rest)]

  defp join_values([arg | rest]), do: [arg | join_values(rest)]
  defp join_values([]), do: []

  defp option_text({name, nil}), do: inspect(name)
  defp option_text({name, value}), do: "#{inspect(name)}=#{inspect(value)}"
end
