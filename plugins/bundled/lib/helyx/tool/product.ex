defmodule Helyx.Tool.Product do
  @moduledoc """
  Developer/repair tool connecting the product agent to `Helyx.ProductSupervisor`
  and `Helyx.Eject` (ADR 0015 §8).

  Reads its configuration from `Application.get_env(:helyx_plugins, :product_tool)`:

    * `:supervisor` - GenServer name or pid of `Helyx.ProductSupervisor`
    * `:root` - product repository root path
    * `:source_root` - optional source directory forwarded to `Helyx.Eject.eject/3`
    * `:pieces` - optional pieces map forwarded to `Helyx.Eject.eject/3`

  Actions:

    * `"status"` - returns `ProductSupervisor.status/1` and ejected pieces from
      `Helyx.Eject.list/1`
    * `"reload"` - compiles and atomically reloads a regular `.ex` source file
      under `lib/` inside `:root` via `ProductSupervisor.reload_module/2`
    * `"enter_safe_mode"` - stops product children, disables product plugins,
      and persists safe mode via `ProductSupervisor.enter_safe_mode/1`
    * `"restart_full"` - restarts product children and re-enables product plugins
      via `ProductSupervisor.restart_full/1`
    * `"eject"` - ejects a bare-layer piece into the product repo via
      `Helyx.Eject.eject/3`, requiring live human approval via `Helyx.Tool.ask/1`
  """

  @behaviour Helyx.Tool

  alias Helyx.{Eject, ProductSupervisor}
  alias Helyx.Tool.Args

  @max_links 40

  @impl true
  def name, do: "product"

  @impl true
  def description do
    ~s|Manage the running product lifecycle: inspect status and ejected pieces ("status"), | <>
      ~s|atomically reload an Elixir source file inside the product repo ("reload"), enter | <>
      ~s|safe mode ("enter_safe_mode"), restart in full mode ("restart_full"), or eject a | <>
      ~s|bare-layer piece with human approval ("eject").|
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "action" => %{
          "type" => "string",
          "enum" => ["status", "reload", "enter_safe_mode", "restart_full", "eject"],
          "description" => "Product lifecycle action to perform"
        },
        "path" => %{
          "type" => "string",
          "minLength" => 1,
          "maxLength" => 4_096,
          "description" =>
            "Path to a regular .ex source file under lib/ inside the product root (for reload)"
        },
        "piece" => %{
          "type" => "string",
          "minLength" => 1,
          "maxLength" => 128,
          "description" =>
            "Bare-layer piece name to eject, e.g. \"hook/approval\" or \"tool/read\" (for eject)"
        }
      },
      "required" => ["action"],
      "additionalProperties" => false
    }
  end

  @impl true
  def run(args, _cwd) do
    with {:ok, args} <- Args.check(args, parameters()),
         {:ok, config} <- config() do
      dispatch(args["action"], args, config)
    end
  end

  defp dispatch("status", _args, %{supervisor: sup, root: root}) do
    with {:ok, status} <- call_supervisor(fn -> ProductSupervisor.status(sup) end) do
      {ejected, ejected_error} = ejected_pieces(root)

      payload = %{
        "mode" => Atom.to_string(status.mode),
        "running" => status.running,
        "children" => Enum.map(status.children, &inspect/1),
        "last_error" => format_last_error(status.last_error),
        "ejected" => ejected
      }

      payload =
        if ejected_error,
          do: Map.put(payload, "ejected_error", ejected_error),
          else: payload

      {:ok, JSON.encode!(payload)}
    end
  end

  defp dispatch("reload", %{"path" => path}, %{supervisor: sup, root: root}) do
    with {:ok, abs_path, resolved_root} <- resolve_reload_path(path, root),
         {:ok, result} <-
           call_supervisor(fn -> ProductSupervisor.reload_module(sup, abs_path) end) do
      case result do
        {:ok, []} ->
          {:ok, "Reloaded 0 modules from #{Path.relative_to(abs_path, resolved_root)}."}

        {:ok, modules} ->
          {:ok, "Reloaded modules: #{Enum.map_join(modules, ", ", &inspect/1)}"}

        {:error, reason} ->
          {:error, "reload failed: #{format_reload_error(reason)}"}
      end
    end
  end

  defp dispatch("reload", _args, _config), do: {:error, "path is required for reload"}

  defp dispatch("enter_safe_mode", _args, %{supervisor: sup}) do
    with {:ok, result} <- call_supervisor(fn -> ProductSupervisor.enter_safe_mode(sup) end) do
      case result do
        :ok ->
          {:ok, "Entered safe mode."}

        {:error, reason} ->
          {:error,
           "entered safe mode in memory, but failed to persist state: #{ProductSupervisor.format_error(reason)}"}
      end
    end
  end

  defp dispatch("restart_full", _args, %{supervisor: sup}) do
    with {:ok, result} <- call_supervisor(fn -> ProductSupervisor.restart_full(sup) end) do
      case result do
        :ok ->
          {:ok, "Restarted in full mode."}

        {:error, reason} ->
          {:error, "restart_full failed: #{ProductSupervisor.format_error(reason)}"}
      end
    end
  end

  defp dispatch("eject", %{"piece" => piece}, %{root: root} = config) do
    opts =
      [approve: &approve_eject/1]
      |> maybe_put(:source_root, config[:source_root])
      |> maybe_put(:pieces, config[:pieces])

    case Eject.eject(root, piece, opts) do
      {:ok, entry} ->
        details =
          [
            "Ejected #{entry.piece} to #{entry.destination}",
            if(entry[:module], do: " (module #{entry.module})", else: "")
          ]
          |> IO.iodata_to_binary()

        {:ok, details <> "."}

      {:error, :denied} ->
        {:error, "eject denied: developer approval is required"}

      {:error, reason} ->
        {:error, "eject failed: #{inspect(reason)}"}
    end
  end

  defp dispatch("eject", _args, _config), do: {:error, "piece is required for eject"}

  defp approve_eject(request) do
    rel_dest = Path.relative_to(request.destination, request.repo_root)

    block = %{
      "kind" => "approval",
      "text" => "approve eject of #{request.piece} to #{rel_dest}?",
      "tool" => name(),
      "provider" => nil,
      "arguments" =>
        JSON.encode!(%{
          "action" => "eject",
          "piece" => request.piece,
          "destination" => rel_dest,
          "module" => request.module,
          "original_module" => request.original_module
        })
    }

    case ask_approval(block) do
      {:ok, %{"decision" => "allow"}} -> :allow
      _other -> :deny
    end
  end

  defp ask_approval(block) do
    Helyx.Tool.ask(block)
  rescue
    ArgumentError -> {:error, :no_client}
  end

  defp config do
    env = Application.get_env(:helyx_plugins, :product_tool)

    with true <- Keyword.keyword?(env),
         sup when not is_nil(sup) <- Keyword.get(env, :supervisor),
         root when is_binary(root) and root != "" <- Keyword.get(env, :root) do
      {:ok,
       %{
         supervisor: sup,
         root: Path.expand(root),
         source_root: Keyword.get(env, :source_root),
         pieces: Keyword.get(env, :pieces)
       }}
    else
      _other -> {:error, "product tool is not configured"}
    end
  end

  defp call_supervisor(fun) do
    {:ok, fun.()}
  catch
    :exit, {:noproc, _} -> {:error, "product supervisor is not running"}
    :exit, {:normal, _} -> {:error, "product supervisor is not running"}
    :exit, {:shutdown, _} -> {:error, "product supervisor is not running"}
    :exit, {:timeout, _} -> {:error, "product supervisor timed out (it may be busy compiling)"}
  end

  defp ejected_pieces(root) do
    {root |> Eject.list() |> Enum.map(& &1.piece), nil}
  rescue
    e in ArgumentError -> {nil, Exception.message(e)}
  end

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)

  defp format_last_error(nil), do: nil
  defp format_last_error(text) when is_binary(text), do: text
  defp format_last_error(error), do: ProductSupervisor.format_error(error)

  defp format_reload_error({:syntax, meta, message, token}) do
    line = Keyword.get(meta, :line)

    "syntax error#{if(line, do: " on line #{line}", else: "")}: #{format_syntax_msg(message)}#{token}"
  end

  defp format_reload_error({:compile, diagnostics}) when is_list(diagnostics) do
    Enum.map_join(diagnostics, "; ", fn
      %{message: msg, position: pos} -> "#{format_position(pos)}: #{msg}"
      other -> inspect(other)
    end)
  end

  defp format_reload_error({:forbidden_module, mods}),
    do: "forbidden module(s) outside product namespace: #{Enum.map_join(mods, ", ", &inspect/1)}"

  defp format_reload_error({:old_code_in_use, mods}),
    do: "old code still in use for: #{Enum.map_join(mods, ", ", &inspect/1)}"

  defp format_reload_error(reason), do: inspect(reason)

  defp format_position({line, col}) when is_integer(line) and is_integer(col),
    do: "line #{line}:#{col}"

  defp format_position(line) when is_integer(line), do: "line #{line}"
  defp format_position(nil), do: "compile error"
  defp format_position(other), do: "line #{inspect(other)}"

  defp format_syntax_msg({before, after_msg}), do: "#{before}#{after_msg}"
  defp format_syntax_msg(msg) when is_binary(msg), do: msg
  defp format_syntax_msg(msg), do: inspect(msg)

  defp resolve_reload_path(path, root) do
    cond do
      String.contains?(path, <<0>>) ->
        {:error, "path must be a regular .ex file under lib/"}

      String.starts_with?(path, "~") and path != "~" and not String.starts_with?(path, "~/") ->
        {:error, "path must be a regular .ex file under lib/"}

      true ->
        candidate = expand_candidate(path, root)
        lib_dir = Path.join(root, "lib")

        with {:ok, resolved_root} <- realpath(root),
             {:ok, resolved_lib} <- realpath(lib_dir),
             true <- under_dir?(resolved_lib, resolved_root),
             {:ok, resolved_path} <- realpath(candidate),
             {:ok, resolved_expanded} <- realpath(Path.expand(candidate)),
             true <- under_dir?(resolved_path, resolved_lib),
             true <- under_dir?(resolved_expanded, resolved_lib),
             true <- Path.extname(resolved_path) == ".ex" and Path.extname(candidate) == ".ex",
             {:ok, %File.Stat{type: :regular}} <- File.stat(resolved_path) do
          {:ok, resolved_path, resolved_root}
        else
          {:error, :enoent} ->
            {:error, "reload failed: file not found"}

          _other ->
            {:error, "path must be a regular .ex file under lib/"}
        end
    end
  end

  defp expand_candidate("~", _root), do: Path.expand("~")
  defp expand_candidate("~/" <> rest, _root), do: Path.join(Path.expand("~"), rest)

  defp expand_candidate(path, root) do
    if Path.type(path) == :absolute, do: path, else: Path.join(root, path)
  end

  defp under_dir?(path, dir) do
    parts = Path.split(path)
    dir_parts = Path.split(dir)
    Enum.take(parts, length(dir_parts)) == dir_parts
  end

  defp realpath(path), do: walk(Path.split(path), "/", 0)

  defp walk([], acc, _links), do: {:ok, acc}
  defp walk(["/" | rest], _acc, links), do: walk(rest, "/", links)
  defp walk(["." | rest], acc, links), do: walk(rest, acc, links)
  defp walk([".." | rest], acc, links), do: walk(rest, Path.dirname(acc), links)

  defp walk([part | rest], acc, links) do
    next = Path.join(acc, part)

    case File.read_link(next) do
      {:ok, target} when links < @max_links ->
        abs = if Path.type(target) == :absolute, do: target, else: Path.join(acc, target)
        walk(Path.split(abs) ++ rest, "/", links + 1)

      {:ok, _target} ->
        {:error, :eloop}

      _other ->
        walk(rest, next, links)
    end
  end
end
