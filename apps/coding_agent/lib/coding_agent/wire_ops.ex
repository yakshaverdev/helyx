defmodule CodingAgent.WireOps do
  @moduledoc "Git, worktree, checkpoint and file operations for coding clients."
  @behaviour Helyx.Transport.WebSocket.Extension
  alias Helyx.{Checkpoint, Git, Worktree}
  alias Helyx.Transport.WebSocket.Wire

  # The git runner of `CodingAgent.Files` takes at most 15,000 ms, plus a margin.
  @files_ms 20_000

  @impl true
  def id, do: "coding"

  @impl true
  def ops(_opts),
    do: %{
      "worktrees.list" => %{access: :credential, params: %{"cwd" => {:required, :string}}},
      "worktrees.remove" => %{
        access: :credential,
        params: %{"path" => {:required, :string}, "force" => {:optional, :bool}}
      },
      "git.diff" => %{
        access: :credential,
        params: %{
          "cwd" => {:required, :string},
          "scope" => {:optional, &scope/1},
          "base" => {:optional, :string}
        },
        slot?: true
      },
      "git.commit" => %{
        access: :credential,
        params: %{
          "cwd" => {:required, :string},
          "message" => {:required, :string},
          "paths" => {:optional, :strings}
        }
      },
      "git.push" => %{access: :credential, params: %{"cwd" => {:required, :string}}},
      "checkpoints.list" => %{access: :read, params: %{"session" => {:required, :string}}},
      "checkpoints.diff" => %{
        access: :read,
        params: %{
          "session" => {:required, :string},
          "from" => {:required, :string},
          "to" => {:optional, :string}
        },
        slot?: true
      },
      "checkpoints.restore" => %{
        access: :write,
        params: %{"session" => {:required, :string}, "turn_id" => {:required, :string}}
      },
      "files.tree" => %{
        access: :credential,
        params: %{
          "cwd" => {:required, :string},
          "prefix" => {:optional, :string},
          "max_entries" => {:optional, :int}
        },
        slot?: true,
        deadline: @files_ms
      },
      "files.read" => %{
        access: :credential,
        params: %{
          "cwd" => {:required, :string},
          "path" => {:required, :string},
          "offset" => {:optional, :int},
          "limit" => {:optional, :int}
        },
        slot?: true,
        deadline: @files_ms
      }
    }

  @impl true
  def start_params(_opts), do: %{"worktree" => {:optional, &worktree/1}}

  defp scope(value) when value in ~w(uncommitted branch), do: {:ok, value}
  defp scope(_), do: :error

  defp worktree(%{"branch" => branch} = worktree) when is_binary(branch) do
    base = Map.get(worktree, "base")
    origin = Map.get(worktree, "start_from_origin", false)

    if Enum.all?(Map.keys(worktree), &(&1 in ~w(branch base start_from_origin))) and
         (is_nil(base) or is_binary(base)) and is_boolean(origin),
       do: {:ok, %{branch: branch, base: base, start_from_origin: origin}},
       else: :error
  end

  defp worktree(_), do: :error

  # A failed session start leaves the new worktree available to worktrees.list.
  @impl true
  def prepare_start(%{"worktree" => wt, "cwd" => cwd} = values, env, _opts)
      when is_binary(cwd) do
    if String.trim(cwd) == "" do
      {:error, "start_failed", "worktree requires a working directory"}
    else
      opts = [start_from_origin: wt.start_from_origin, hold: false, core: env.core]

      case Worktree.create(cwd, wt.branch, wt.base, opts) do
        {:ok, made} ->
          extra = %{"worktree" => %{"path" => made.path, "branch" => made.branch}}
          {:ok, Map.put(values, "cwd", Worktree.cwd(made)), extra}

        {:error, text} ->
          {:error, "start_failed", text}
      end
    end
  end

  def prepare_start(%{"worktree" => _wt}, _env, _opts),
    do: {:error, "start_failed", "worktree requires a working directory"}

  def prepare_start(values, _env, _opts), do: {:ok, values, %{}}

  @impl true
  def run("worktrees.list", values, env, _opts) do
    case Worktree.list(values["cwd"], hold: false, core: env.core) do
      {:ok, items} -> {:ok, %{"worktrees" => Enum.map(items, &Wire.value/1)}}
      {:error, text} -> {:error, "failed", text}
    end
  end

  def run("worktrees.remove", values, env, _opts) do
    case Worktree.remove(values["path"],
           force: Map.get(values, "force", false),
           hold: false,
           core: env.core
         ) do
      :ok -> :ok
      {:error, :dirty_worktree} -> {:error, "dirty_worktree", "the worktree has changes"}
      {:error, text} -> {:error, "failed", text}
    end
  end

  def run("git.diff", values, _env, _opts) do
    opts = [scope: Map.get(values, "scope", "uncommitted"), base: values["base"], hold: false]

    case Git.diff(values["cwd"], opts) do
      {:ok, diff} -> {:ok, Wire.value(diff)}
      {:error, text} -> {:error, "failed", text}
    end
  end

  def run("git.commit", values, _env, _opts) do
    opts = [paths: values["paths"], hold: false]

    case Git.commit(values["cwd"], values["message"], opts) do
      {:ok, sha} -> {:ok, %{"sha" => sha}}
      {:error, text} -> {:error, "failed", text}
    end
  end

  def run("git.push", values, _env, _opts) do
    case Git.push(values["cwd"], hold: false) do
      {:ok, output} -> {:ok, %{"output" => output}}
      {:error, text} -> {:error, "failed", text}
    end
  end

  def run("checkpoints.list", values, %{core: core}, _opts),
    do: checkpoints_list(core, values["session"])

  def run("checkpoints.diff", values, %{core: core}, _opts),
    do: checkpoints_diff(core, values)

  def run("checkpoints.restore", values, %{core: core}, _opts),
    do: checkpoints_restore(core, values)

  def run("files.tree", values, _env, _opts) do
    opts =
      [prefix: values["prefix"], max_entries: values["max_entries"], hold: false]
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)

    with {:ok, cwd} <- folder(values["cwd"]), do: files(CodingAgent.Files.tree(cwd, opts))
  end

  def run("files.read", values, _env, _opts) do
    opts =
      [offset: values["offset"], max_bytes: values["limit"]]
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)

    with {:ok, cwd} <- folder(values["cwd"]),
         do: files(CodingAgent.Files.read(cwd, values["path"], opts))
  end

  defp checkpoints_list(core, session) do
    case session_cwd(core, session) do
      {:ok, nil} ->
        {:ok, %{"checkpoints" => []}}

      {:ok, cwd} ->
        case Checkpoint.list(cwd, session, hold: false) do
          {:ok, items} -> {:ok, %{"checkpoints" => Enum.map(items, &checkpoint/1)}}
          {:error, text} -> {:error, "failed", text}
        end

      error ->
        error
    end
  end

  defp checkpoints_diff(core, values) do
    session = values["session"]

    with {:ok, from} <- checkpoint_ref(session, values["from"]),
         {:ok, to} <- checkpoint_ref(session, values["to"]),
         {:ok, cwd} <- require_session_cwd(core, session) do
      case Checkpoint.diff(cwd, from, to, hold: false) do
        {:ok, diff} -> {:ok, Wire.value(diff)}
        {:error, text} -> {:error, "failed", text}
      end
    end
  end

  defp checkpoints_restore(core, %{"session" => session, "turn_id" => turn_id}) do
    with {:ok, cwd} <- require_session_cwd(core, session) do
      case Checkpoint.restore(cwd, session, turn_id, hold: false) do
        :ok -> {:ok, %{"restored" => true, "turn_id" => turn_id}}
        {:error, text} -> {:error, "failed", text}
      end
    end
  end

  defp require_session_cwd(core, session) do
    case session_cwd(core, session) do
      {:ok, nil} -> {:error, "failed", "session has no working directory"}
      other -> other
    end
  end

  @checkpoint_prefix "refs/helyx/checkpoints/"

  # A turn id names a checkpoint of the session; a full ref must be one of it.
  defp checkpoint_ref(_session, nil), do: {:ok, nil}

  defp checkpoint_ref(session, @checkpoint_prefix <> rest = ref) do
    if String.starts_with?(rest, session <> "/"), do: {:ok, ref}, else: :bad_params
  end

  defp checkpoint_ref(session, turn_id),
    do: {:ok, @checkpoint_prefix <> session <> "/" <> turn_id}

  # The folder of a saved session, else of a live one when the Core keeps no store.
  defp session_cwd(core, id) do
    with dir when dir != nil <- Helyx.Core.config(core, :sessions_dir),
         {:ok, %{cwd: cwd}} <- Helyx.Store.find(Helyx.Core.store(core), id) do
      {:ok, cwd}
    else
      _missing ->
        case Enum.find(Helyx.Sessions.list_live(core), &(&1.id == id)) do
          %{cwd: cwd} -> {:ok, cwd}
          nil -> {:error, :session_not_found}
        end
    end
  end

  defp checkpoint(item) do
    %{
      "turn_id" => item.turn_id,
      "ref" => item.ref,
      "sha" => item.sha,
      "created_at" => DateTime.to_unix(item.created_at, :millisecond)
    }
  end

  # An absolute folder that exists; `CodingAgent.Files` keeps every path under it.
  defp folder(cwd) do
    if Path.type(cwd) == :absolute and File.dir?(cwd),
      do: {:ok, cwd},
      else: {:error, :invalid_cwd}
  end

  defp files({:ok, result}), do: {:ok, Wire.value(result)}

  defp files({:error, :outside_root}),
    do: {:error, "bad_params", "the path leaves the folder"}

  defp files({:error, :not_directory}),
    do: {:error, "bad_params", "the prefix is not a folder"}

  defp files({:error, reason}) when reason in [:enoent, :not_regular, :enotdir],
    do: {:error, :not_found}

  defp files({:error, text}) when is_binary(text), do: {:error, "failed", text}
  defp files({:error, reason}), do: {:error, "failed", Helyx.Reason.text(reason)}
end
