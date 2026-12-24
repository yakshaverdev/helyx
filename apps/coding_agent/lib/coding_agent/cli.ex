defmodule CodingAgent.CLI do
  @default_model "claude-code/sonnet"

  @usage """
  helyx [directory] [--model provider/model] [--new | --resume]
  helyx [directory] [--model provider/model | --resume] -p prompt
  helyx --session id [-p prompt]
  helyx --list [--all] [directory]
  helyx serve [--host ip] [--port n] [--public host:port] [--model provider/model]
  helyx pair --client name
  helyx --app code [directory] | helyx code [directory]
  helyx new name [--dir path] [--platforms list] [--plugins list]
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
  Every command is a client of the server of the data folder. Without `-p`,
  `helyx` runs the TUI over the wire when a server runs, and reattaches to
  the newest session of the directory, as `--resume` picks it
  (`CodingAgent.attach/3`); `--new` and `--model` start one. With no server,
  the `helyx` of the release starts `helyx serve` in the background and
  attaches to it; `mix helyx` runs the server in its own VM. `-p`
  (`--print`) runs one prompt over the wire with no TUI, and `serve` runs the
  headless server. `--app code` (or `code`) opens Helyx Code, the desktop
  app, on the server of the data folder, which it starts when none runs
  (`CodingAgent.AppLauncher`). `new` creates a product repo in `--dir`,
  default `./name`, with `Helyx.Product.Scaffold` (ADR 0015, §2); a folder
  named `new` is `./new`. The design is in `docs/features/local-release.md`, and
  the rest in `docs/features/session-list.md`, `docs/features/print-mode.md`,
  `docs/features/serve.md`, `docs/features/pairing.md`, and
  `docs/features/tui-attach.md`.
  """

  alias CodingAgent.AppLauncher
  alias CodingAgent.CLI.Pair
  alias CodingAgent.Lease
  alias CodingAgent.Print
  alias Helyx.Client.Wire.Connection
  alias Helyx.Product.Scaffold
  alias Helyx.Tool.Bash
  alias Helyx.TUI.SessionList

  @switches [
    model: {:string, "--model provider/model", "the model, default #{@default_model}"},
    resume:
      {:boolean, "--resume", "continue the newest session of the directory that has a message"},
    new: {:boolean, "--new", "start a new session, not the newest of the directory on a server"},
    session: {:string, "--session id", "continue the session with this id, in its folder"},
    list: {:boolean, "--list", "print the sessions of the directory, newest first"},
    all: {:boolean, "--all", "with --list, the sessions of every folder"},
    print: {:string, "-p prompt", "run one prompt with no TUI and print the answer (--print)"},
    host: {:string, "--host ip", "with serve, the address to listen on, default 127.0.0.1"},
    port: {:integer, "--port n", "with serve, the port, 0 to 65535; default 0, a free port"},
    public:
      {:string, "--public host:port",
       "with serve, a second listener of the wire with TLS, the address a link carries"},
    client:
      {:string, "--client name",
       "with pair, the name of a client app, 1 to 64 bytes of a-z, 0-9, and _"},
    app: {:string, "--app name", "open a desktop app on the server; code is Helyx Code"},
    dir: {:string, "--dir path", "with new, the folder of the product repo, default ./name"},
    platforms:
      {:string, "--platforms list",
       "with new, of server, desktop, and mobile, comma-separated; default all"},
    plugins:
      {:string, "--plugins list",
       "with new, bundled plugins by short name, comma-separated, as memory,skills"},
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

  @conflicts [
    {:model, :resume, "; a resumed session keeps its saved model"},
    {:model, :session, "; a resumed session keeps its saved model"},
    {:directory, :session, "; the session runs in the folder of its header"},
    {:resume, :session, ""},
    {:new, :resume, ""},
    {:new, :session, ""},
    {:list, :new, ""},
    {:list, :model, ""},
    {:list, :resume, ""},
    {:list, :session, ""},
    {:print, :list, ""},
    {:directory, :all, ""}
  ]

  @needs [
    all: :list,
    host: :serve,
    port: :serve,
    public: :serve,
    client: :pair,
    dir: :new_product,
    platforms: :new_product,
    plugins: :new_product
  ]

  @doc """
  Runs the agent with the command line `argv` until the user quits, and
  returns the exit status. A bad argument prints one line on stderr and
  returns 1. Without `-p`, so does a failed start or a session that stops
  while the agent runs. `--version` prints the version and returns 0, and
  so does `--list` after its lines. `-p` runs print mode (`CodingAgent.Print.main/2`)
  and does not return. Tests pass their own `halt`.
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

  defp start(argv, release_version, launcher, server_log, halt) do
    {command, argv} = split_command(argv)

    with {:ok, opts, args} <- parse(argv) do
      dispatch(command, opts, args, release_version, launcher, server_log, halt)
    end
  end

  defp split_command([command | rest]) when command in ["serve", "pair", "code", "new"],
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

  defp run_command("new", opts, args, _launcher, _server_log, _halt),
    do: new_product(opts, args)

  defp run_command(command, opts, args, launcher, _server_log, halt) do
    if command == "code" or opts[:app],
      do: app(opts[:app] || "code", opts, args, launcher),
      else: start_agent(opts, args, launcher, halt)
  end

  defp version(nil), do: "#{Application.spec(:coding_agent, :vsn)} (source)"
  defp version(release_version), do: release_version

  defp start_agent(opts, args, launcher, halt) do
    with :ok <- check_combination(opts, args), do: command(opts, args, launcher, halt)
  end

  defp command(opts, args, launcher, halt) do
    cond do
      opts[:list] ->
        list(opts[:all] == true, args, launcher)

      opts[:print] ->
        Print.main(fn -> print(opts, args, launcher) end, halt)

      true ->
        with {:ok, run} <- run_opts(opts, args), do: launch(opts, run, launcher)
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

  defp new_product(opts, [name]) do
    platforms = if text = opts[:platforms], do: [platforms: names(text)], else: []
    scaffold = [name: name, plugins: names(opts[:plugins] || "")] ++ platforms
    target = Path.expand(opts[:dir] || name)

    with :ok <- new_switches(opts),
         {:ok, _files} <- Scaffold.generate(target, scaffold) do
      IO.puts("""
      Created the product #{name} in #{target}.

          cd #{target}
          mix deps.get
          mix test\
      """)
    end
  end

  defp new_product(_opts, args),
    do: {:error, "new takes one product name, got: #{inspect(args)}"}

  defp new_switches(opts) do
    case Enum.find(Keyword.keys(opts), &(&1 not in [:dir, :platforms, :plugins])) do
      nil -> :ok
      name -> {:error, "#{switch(name)} does not combine with new"}
    end
  end

  defp names(text),
    do: for(name <- String.split(text, ","), name = String.trim(name), name != "", do: name)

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

  defp server_ready({:ok, socket, _ws}, fun) do
    :ok = :gen_tcp.close(socket)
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
  defp switch(:new_product), do: "new"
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

  defp list(all?, args, launcher) do
    result =
      with {:ok, scope} <- list_scope(all?, args),
           {:ok, _apps} <- Application.ensure_all_started(:coding_agent) do
        # Keep stdout clean for session list lines when running an in-VM server.
        _ = log_to_stderr()
        opts = [limit: 256] ++ if(scope == :all, do: [], else: [cwd: scope])

        with_server([sessions_dir: sessions_dir()], launcher, fn
          {:ok, socket, ws} -> sessions(socket, ws, opts, all?)
          {:error, text} -> {:error, {:attach, text}}
        end)
      end

    with {:error, reason} <- result, do: {:error, error_text(reason, nil)}
  end

  defp list_scope(true, _args), do: {:ok, :all}
  defp list_scope(false, args), do: cwd(args)

  defp sessions(socket, ws, opts, all?) do
    {:ok, conn, ref} = Connection.open(socket, ws)

    try do
      with {:ok, items, _next} <- Connection.list_saved(conn, opts),
           do: Enum.each(items, &IO.puts(SessionList.line(&1, all?)))
    after
      Process.exit(conn, :kill)
      Process.demonitor(ref, [:flush])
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
           do: start_or_attach(opts, [sessions_dir: sessions_dir()] ++ run, launcher)

    case result do
      {:error, reason} -> {:error, error_text(reason, opts[:session])}
      result -> result
    end
  end

  defp start_or_attach(opts, run, launcher) do
    if run[:prompt],
      do: print_over_wire(opts, run, launcher),
      else: find_server(opts, run, launcher)
  end

  defp print_over_wire(opts, run, launcher),
    do: with_server(run, launcher, &answer(opts, run, &1))

  defp answer(opts, run, {:ok, socket, ws}),
    do: CodingAgent.print(socket, ws, Keyword.take(opts, [:model]) ++ run)

  defp answer(_opts, _run, {:error, text}), do: {:error, {:attach, text}}

  # Probe for an existing server before `LogFile.run/2` creates the data directory.
  defp find_server(opts, run, launcher) do
    dir = run[:sessions_dir]

    case connect(dir) do
      {:error, text} -> {:error, {:attach, text}}
      found -> with :ok <- check_tools(found), do: held_server(found, dir, launcher, opts, run)
    end
  end

  defp held_server(found, dir, launcher, opts, run) do
    CodingAgent.LogFile.run(Path.join(dir, "tui.log"), fn held ->
      server(found, dir, launcher, &attach(opts, [held: held] ++ run, &1))
    end)
  end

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

  defp server({:ok, socket, ws}, _dir, _launcher, fun), do: fun.({:ok, socket, ws})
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

  defp log_to_stderr do
    with {:ok, log} <- :logger.get_handler_config(:default) do
      :ok = :logger.remove_handler(:default)
      :ok = :logger.add_handler(:default, :logger_std_h, put_in(log.config.type, :standard_error))
    end
  end

  defp attach(opts, run, {:ok, socket, ws}),
    do: CodingAgent.attach(socket, ws, Keyword.take(opts, [:model]) ++ reattach(opts, run))

  defp attach(_opts, _run, {:error, text}), do: {:error, {:attach, text}}

  defp reattach(opts, run) do
    if opts[:new] || opts[:model] || run[:resume],
      do: run,
      else: Keyword.put(run, :resume, :reattach)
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
