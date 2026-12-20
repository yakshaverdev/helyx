defmodule Helyx.Eject do
  @moduledoc """
  Eject (ADR 0015 §8): the explicit opt-in that copies one bare piece into
  the product repo, so that the product owns it from then on.

  A piece is a source file of the bare layer, known by a name such as
  `"hook/approval"` or `"tool/read"`. For Elixir sources, `eject/3` rewrites
  the top-level module name to a distinct product module (for example
  `Crm.Ejected.Tool.Read`) and writes it into the product's compiled source
  tree (`<repo_root>/lib/<app>/ejected/<name>.ex`) so the product can compile
  and select it in place of the framework module without redefining `Helyx.*`.
  It records provenance in `<repo_root>/.helyx/ejected.json`.

  Source lookup prefers explicit `:pieces` or `:source_root` (a version-matched
  source checkout or packaged sources folder) and packaged sources over
  build-machine `module.__info__(:compile)[:source]` metadata.

  An eject needs the approval of a human: the `:approve` option is a
  function that gets the request and returns `:allow` or `:deny`. With no
  approver the eject is denied, so an agent cannot eject on its own.
  """

  require Logger

  @manifest ".helyx/ejected.json"
  @name ~r{\A[a-z0-9_]+(/[a-z0-9_]+)*\z}
  @app_name ~r/\A[a-z][a-z0-9_]{0,62}\z/
  @module_name ~r/\A[A-Z][A-Za-z0-9_]*(\.[A-Z][A-Za-z0-9_]*)*\z/

  @default_pieces %{
    "hook/approval" => %{module: Helyx.Hook.Approval, relative: "lib/helyx/hook/approval.ex"},
    "tool/bash" => %{module: Helyx.Tool.Bash, relative: "lib/helyx/tool/bash.ex"},
    "tool/edit" => %{module: Helyx.Tool.Edit, relative: "lib/helyx/tool/edit.ex"},
    "tool/read" => %{module: Helyx.Tool.Read, relative: "lib/helyx/tool/read.ex"},
    "tool/write" => %{module: Helyx.Tool.Write, relative: "lib/helyx/tool/write.ex"}
  }

  @type entry :: %{
          required(:piece) => String.t(),
          required(:ejected_at) => String.t(),
          required(:source) => String.t(),
          required(:destination) => String.t(),
          required(:sha256) => String.t(),
          optional(:module) => String.t() | nil,
          optional(:original_module) => String.t() | nil
        }

  @type request :: %{
          piece: String.t(),
          repo_root: String.t(),
          source: String.t(),
          destination: String.t(),
          module: String.t() | nil,
          original_module: String.t() | nil
        }

  @doc "The known bare piece names, sorted."
  @spec pieces() :: [String.t()]
  def pieces, do: @default_pieces |> Map.keys() |> Enum.sort()

  @doc """
  Ejects `piece` into the repo at `repo_root` after a human approves it.

  Options:

    * `:approve` - a function of the `t:request/0` that returns `:allow` or
      `:deny`; without it the eject is denied
    * `:pieces` - a map of piece name to source file, in place of the bare
      pieces that Helyx knows
    * `:source_root` - directory of a version-matched `helyx_plugins` package,
      Helyx checkout, or packaged sources directory to resolve known pieces
      from (never falls back to build-machine compile metadata)
    * `:app` - product OTP app name (string or atom) used for the compiled
      destination (`lib/<app>/ejected/...`) and module prefix; defaults to the
      name in `.helyx/product.json` when present
    * `:module` - explicit distinct product module name (atom or string, not
      under `Helyx`); defaults to `<App>.Ejected.<Piece>`

  Returns `{:ok, entry}`, or `{:error, reason}` with a reason of
  `:invalid_name`, `:invalid_app`, `:invalid_module`, `:unknown_piece`,
  `:source_not_found`, `:not_a_directory`, `:already_ejected`,
  `:destination_exists`, `:invalid_source`, `:denied`, or a file error.
  """
  @spec eject(Path.t(), String.t(), keyword()) :: {:ok, entry()} | {:error, term()}
  def eject(repo_root, piece, opts \\ []) do
    root = Path.expand(repo_root)

    with :ok <- valid_name(piece),
         :ok <- directory(root),
         {:ok, source} <- source(root, piece, opts),
         :ok <- regular(source),
         {:ok, app} <- resolve_app(root, Keyword.get(opts, :app)),
         {:ok, entries} <- read_manifest(root),
         :ok <- not_ejected(entries, piece),
         {:ok, raw} <- File.read(source),
         ext = Path.extname(source),
         {:ok, target_module} <- resolve_module(piece, app, ext, Keyword.get(opts, :module)),
         {:ok, content, original_module} <- prepare_content(raw, source, ext, target_module),
         destination = destination(root, app, piece, ext),
         :ok <- free(destination),
         request = %{
           piece: piece,
           repo_root: root,
           source: source,
           destination: destination,
           module: target_module,
           original_module: original_module
         },
         :ok <- approve(Keyword.get(opts, :approve), request) do
      write_ejected(root, entries, request, content)
    end
  end

  @doc "The pieces ejected into the repo at `repo_root`, oldest first."
  @spec list(Path.t()) :: [entry()]
  def list(repo_root) do
    case read_manifest(Path.expand(repo_root)) do
      {:ok, entries} -> entries
      {:error, reason} -> raise ArgumentError, "#{@manifest} is invalid: #{inspect(reason)}"
    end
  end

  @doc "Whether `piece` is ejected into the repo at `repo_root`."
  @spec ejected?(Path.t(), String.t()) :: boolean()
  def ejected?(repo_root, piece), do: Enum.any?(list(repo_root), &(&1.piece == piece))

  @doc """
  Replaces framework modules in `plugins` with their compiled ejected product
  modules recorded in `<repo_root>/.helyx/ejected.json`. If the manifest is
  missing or malformed, logs a warning and returns `plugins` unchanged so a
  corrupt manifest cannot stop Core from booting.
  """
  @spec select(Path.t(), [module()]) :: [module()]
  def select(repo_root, plugins) when is_list(plugins) do
    case read_manifest(Path.expand(repo_root)) do
      {:ok, entries} ->
        overrides = overrides(entries)
        Enum.map(plugins, &Map.get(overrides, &1, &1))

      {:error, reason} ->
        Logger.warning("eject select skipped: #{@manifest} is invalid (#{inspect(reason)})")
        plugins
    end
  end

  @doc """
  Returns `{original_module, ejected_module}` pairs for modules in `plugins`
  that have a compiled ejected replacement recorded in
  `<repo_root>/.helyx/ejected.json`. If the manifest is missing or malformed,
  logs a warning and returns `[]`.
  """
  @spec replacements(Path.t(), [module()]) :: [{module(), module()}]
  def replacements(repo_root, plugins) when is_list(plugins) do
    case read_manifest(Path.expand(repo_root)) do
      {:ok, entries} ->
        overrides = overrides(entries)

        for mod <- Enum.uniq(plugins),
            ejected = Map.get(overrides, mod),
            ejected != nil and ejected != mod,
            do: {mod, ejected}

      {:error, reason} ->
        Logger.warning("eject replacements skipped: #{@manifest} is invalid (#{inspect(reason)})")
        []
    end
  end

  defp overrides(entries) do
    Enum.reduce(entries, %{}, fn entry, acc ->
      with orig when is_binary(orig) <- Map.get(entry, :original_module),
           mod when is_binary(mod) <- Map.get(entry, :module),
           {:ok, orig_mod} <- existing_module(orig),
           {:ok, ejected_mod} <- existing_module(mod),
           true <- Code.ensure_loaded?(ejected_mod) do
        Map.put(acc, orig_mod, ejected_mod)
      else
        _ -> acc
      end
    end)
  end

  defp existing_module(name) do
    {:ok, String.to_existing_atom("Elixir." <> name)}
  rescue
    ArgumentError -> :error
  end

  defp valid_name(piece) when is_binary(piece) do
    if Regex.match?(@name, piece), do: :ok, else: {:error, :invalid_name}
  end

  defp valid_name(_piece), do: {:error, :invalid_name}

  defp source(root, piece, opts) do
    cond do
      Keyword.has_key?(opts, :pieces) and opts[:pieces] != nil ->
        case Map.fetch(opts[:pieces], piece) do
          {:ok, path} when is_binary(path) -> {:ok, Path.expand(path)}
          _other -> {:error, :unknown_piece}
        end

      Keyword.has_key?(opts, :source_root) and opts[:source_root] != nil ->
        from_source_root(Path.expand(opts[:source_root]), piece)

      true ->
        from_packaged_or_local(root, piece)
    end
  end

  defp from_source_root(source_root, piece) do
    case Map.fetch(@default_pieces, piece) do
      {:ok, %{relative: relative}} ->
        candidates = [
          Path.join(source_root, relative),
          Path.join([source_root, "plugins/bundled", relative]),
          Path.join(source_root, piece <> ".ex")
        ]

        first_regular(candidates)

      :error ->
        {:error, :unknown_piece}
    end
  end

  defp from_packaged_or_local(root, piece) do
    case Map.fetch(@default_pieces, piece) do
      {:ok, %{module: module, relative: relative}} ->
        candidates =
          packaged_candidates(piece, relative) ++
            [Path.join([root, "deps/helyx_plugins", relative])] ++
            compile_source_candidate(module)

        first_regular(candidates)

      :error ->
        {:error, :unknown_piece}
    end
  end

  defp packaged_candidates(piece, relative) do
    case :code.lib_dir(:helyx_plugins) do
      {:error, :bad_name} ->
        []

      dir ->
        base = List.to_string(dir)
        [Path.join([base, "priv/sources", piece <> ".ex"]), Path.join(base, relative)]
    end
  end

  defp compile_source_candidate(module) do
    if Code.ensure_loaded?(module) do
      case module.__info__(:compile)[:source] do
        source when is_list(source) -> [List.to_string(source)]
        source when is_binary(source) -> [source]
        _other -> []
      end
    else
      []
    end
  end

  defp first_regular(candidates) do
    case Enum.find(candidates, &File.regular?/1) do
      nil -> {:error, :source_not_found}
      path -> {:ok, path}
    end
  end

  defp regular(source), do: if(File.regular?(source), do: :ok, else: {:error, :enoent})

  defp directory(root), do: if(File.dir?(root), do: :ok, else: {:error, :not_a_directory})

  defp resolve_app(root, nil) do
    case Helyx.ProductAgent.read_manifest(root) do
      {:ok, %{name: name}} ->
        if Regex.match?(@app_name, name), do: {:ok, name}, else: {:ok, nil}

      {:error, _reason} ->
        {:ok, nil}
    end
  end

  defp resolve_app(_root, app) when is_atom(app), do: resolve_app(nil, Atom.to_string(app))

  defp resolve_app(_root, app) when is_binary(app) do
    if Regex.match?(@app_name, app), do: {:ok, app}, else: {:error, :invalid_app}
  end

  defp resolve_app(_root, _other), do: {:error, :invalid_app}

  defp resolve_module(_piece, _app, ext, _opt) when ext not in [".ex", ".exs"], do: {:ok, nil}

  defp resolve_module(piece, app, _ext, nil) do
    piece_mod = piece |> String.split("/") |> Enum.map_join(".", &Macro.camelize/1)

    name =
      if app,
        do: "#{Macro.camelize(app)}.Ejected.#{piece_mod}",
        else: "Ejected.#{piece_mod}"

    check_module_name(name)
  end

  defp resolve_module(_piece, _app, _ext, mod) when is_atom(mod) do
    check_module_name(Atom.to_string(mod))
  end

  defp resolve_module(_piece, _app, _ext, mod) when is_binary(mod), do: check_module_name(mod)
  defp resolve_module(_piece, _app, _ext, _other), do: {:error, :invalid_module}

  defp check_module_name(name) when is_binary(name) do
    normalized = strip_elixir_prefix(name)

    cond do
      not Regex.match?(@module_name, normalized) -> {:error, :invalid_module}
      not String.contains?(normalized, ".") -> {:error, :invalid_module}
      reserved_namespace?(normalized) -> {:error, :invalid_module}
      true -> {:ok, normalized}
    end
  end

  defp strip_elixir_prefix("Elixir." <> rest), do: strip_elixir_prefix(rest)
  defp strip_elixir_prefix(name), do: name

  defp reserved_namespace?(name) do
    name == "Helyx" or String.starts_with?(name, "Helyx.") or
      name == "Elixir" or String.starts_with?(name, "Elixir.")
  end

  defp destination(root, app, piece, ext) when ext in [".ex", ".exs"] do
    if app,
      do: Path.join([root, "lib", app, "ejected", piece <> ext]),
      else: Path.join([root, "lib", "ejected", piece <> ext])
  end

  defp destination(root, _app, piece, ext),
    do: Path.join([root, "ejected", piece <> ext])

  defp prepare_content(raw, _source, ext, nil) when ext not in [".ex", ".exs"],
    do: {:ok, raw, nil}

  defp prepare_content(raw, source, _ext, target_module) do
    with {:ok, ast} <- Code.string_to_quoted(raw, file: source),
         [_ | _] = mods <- top_level_modules(ast),
         {primary, rest} = pick_primary(mods),
         {:ok, rewritten} <- rewrite_modules(raw, primary, rest, target_module),
         {:ok, _parsed} <- Code.string_to_quoted(rewritten, file: source) do
      {:ok, rewritten, primary}
    else
      _ -> {:error, :invalid_source}
    end
  end

  # Prefer a module that is the namespace root of every other module in the file;
  # otherwise keep the first module declared in source order.
  defp pick_primary([single]), do: {single, []}

  defp pick_primary([first | _] = mods) do
    root =
      Enum.find(mods, first, fn candidate ->
        prefix = candidate <> "."
        Enum.all?(mods, &(&1 == candidate or String.starts_with?(&1, prefix)))
      end)

    {root, List.delete(mods, root)}
  end

  defp top_level_modules({:__block__, _meta, exprs}),
    do: Enum.flat_map(exprs, &top_level_modules/1)

  defp top_level_modules({:defmodule, _meta, [{:__aliases__, _alias_meta, parts}, _body]}) do
    if Enum.all?(parts, &is_atom/1), do: [Enum.map_join(parts, ".", &Atom.to_string/1)], else: []
  end

  defp top_level_modules(_other), do: []

  defp rewrite_modules(raw, primary, rest, target_module) do
    pairs =
      ([{primary, target_module}] ++
         Enum.map(rest, fn mod ->
           prefix = primary <> "."

           if String.starts_with?(mod, prefix) do
             {mod, target_module <> "." <> String.replace_prefix(mod, prefix, "")}
           else
             {mod, target_module <> "." <> mod}
           end
         end))
      |> Enum.sort_by(fn {old, _new} -> -byte_size(old) end)

    Enum.reduce_while(pairs, {:ok, raw}, fn {old, new}, {:ok, acc} ->
      decl_pattern = ~r/^defmodule\s+(?:Elixir\.)?#{Regex.escape(old)}\s+do\b/m

      if Regex.match?(decl_pattern, acc) do
        ref_pattern =
          ~r/(?<![A-Za-z0-9_.])(?:Elixir\.)?#{Regex.escape(old)}(?![A-Za-z0-9_]|\.[A-Z])/

        {:cont, {:ok, Regex.replace(ref_pattern, acc, new)}}
      else
        {:halt, {:error, :invalid_source}}
      end
    end)
  end

  defp not_ejected(entries, piece) do
    if Enum.any?(entries, &(&1.piece == piece)), do: {:error, :already_ejected}, else: :ok
  end

  defp free(destination),
    do: if(File.exists?(destination), do: {:error, :destination_exists}, else: :ok)

  defp approve(approve, request) when is_function(approve, 1) do
    case approve.(request) do
      :allow -> :ok
      _other -> {:error, :denied}
    end
  end

  defp approve(_none, _request), do: {:error, :denied}

  defp write_ejected(root, entries, request, content) do
    with :ok <- File.mkdir_p(Path.dirname(request.destination)),
         :ok <- File.write(request.destination, content) do
      entry =
        %{
          piece: request.piece,
          ejected_at: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
          source: request.source,
          destination: Path.relative_to(request.destination, root),
          sha256: :crypto.hash(:sha256, content) |> Base.encode16(case: :lower)
        }
        |> maybe_put(:module, request.module)
        |> maybe_put(:original_module, request.original_module)

      case write_manifest(root, entries ++ [entry]) do
        :ok ->
          {:ok, entry}

        {:error, reason} ->
          _ = File.rm(request.destination)
          {:error, reason}
      end
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  # The manifest is a file the agent can edit, so it is checked as input.
  defp read_manifest(root) do
    with {:ok, json} <- File.read(Path.join(root, @manifest)),
         {:ok, %{"pieces" => pieces}} when is_list(pieces) <- JSON.decode(json),
         entries when is_list(entries) <- Enum.map(pieces, &entry/1),
         false <- Enum.member?(entries, :error) do
      {:ok, entries}
    else
      {:error, :enoent} -> {:ok, []}
      {:error, reason} -> {:error, reason}
      _bad -> {:error, :invalid_manifest}
    end
  end

  @keys ["piece", "ejected_at", "source", "destination", "sha256"]
  @optional_keys ["module", "original_module"]

  defp entry(%{} = map) do
    if Enum.all?(@keys, &is_binary(map[&1])) and
         Enum.all?(@optional_keys, &(is_nil(map[&1]) or is_binary(map[&1]))) do
      %{
        piece: map["piece"],
        ejected_at: map["ejected_at"],
        source: map["source"],
        destination: map["destination"],
        sha256: map["sha256"]
      }
      |> maybe_put(:module, map["module"])
      |> maybe_put(:original_module, map["original_module"])
    else
      :error
    end
  end

  defp entry(_other), do: :error

  # A write to a temporary file and a rename, so a reader never sees half a file.
  defp write_manifest(root, entries) do
    path = Path.join(root, @manifest)
    tmp = path <> ".tmp-#{System.unique_integer([:positive])}"
    json = JSON.encode!(%{"pieces" => entries})

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(tmp, json) do
      File.rename(tmp, path)
    end
  end
end
