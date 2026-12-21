defmodule Helyx.ProductSupervisor.CompileGuard do
  @moduledoc false
  # Compiler tracer active only for the file path currently being compiled by
  # `Helyx.ProductSupervisor.reload_module/2`.
  #
  # 1. Reports every compiler worker PID tracing the target file back to the
  #    calling supervisor so a compile timeout kills all worker processes.
  # 2. Registers `{__MODULE__, :verify}` in `:after_verify` while each module
  #    is open. `:elixir_module` seals the module (`make_readonly`) after all
  #    `@before_compile` callbacks finish and then emits the `:after_verify`
  #    remote-function trace event BEFORE `code:load_binary/3` runs, so
  #    `check!/1` inspects the final sealed `@compile` options and blocks any
  #    explicit `:autoload` / `{:autoload, true}` option before live code can
  #    be mutated. (Elixir 1.19's `compile_to_path/3` defaults to not
  #    autoloading, and `cleanup_compiled_dir/1` deletes and purges any modules
  #    lazily loaded from the temp compile dir during macro/struct expansion.)

  @app :helyx_plugins
  @key __MODULE__

  @spec set_target(Path.t(), pid()) :: :ok
  def set_target(path, owner), do: Application.put_env(@app, @key, {path, owner})

  @spec clear_target() :: :ok
  def clear_target, do: Application.delete_env(@app, @key)

  @spec verify(module()) :: :ok
  def verify(_module), do: :ok

  @spec trace(term(), Macro.Env.t()) :: :ok
  def trace({:remote_function, _meta, __MODULE__, :verify, 1}, env) do
    case target() do
      {file, owner} when env.file == file ->
        report_worker(owner)
        check!(env)

      _other ->
        :ok
    end
  end

  def trace(_event, env) do
    case target() do
      {file, owner} when env.file == file ->
        report_worker(owner)
        guard_open_module(env)

      _other ->
        :ok
    end
  end

  @spec check!(Macro.Env.t()) :: :ok
  def check!(env) do
    opts = env.module |> Module.get_attribute(:compile) |> List.wrap() |> List.flatten()

    if Enum.any?(opts, &autoload_opt?/1) do
      raise CompileError,
        file: env.file,
        line: env.line,
        description: "autoload compile option is not allowed during live reload"
    end

    :ok
  end

  defp guard_open_module(%{module: mod} = env) when mod != nil do
    if Module.open?(mod) do
      check!(env)

      unless {__MODULE__, :verify} in Module.get_attribute(mod, :after_verify) do
        Module.put_attribute(mod, :after_verify, {__MODULE__, :verify})
      end
    end

    :ok
  end

  defp guard_open_module(_env), do: :ok

  defp report_worker(owner) do
    if Process.get({__MODULE__, :reported}) != owner do
      Process.put({__MODULE__, :reported}, owner)
      send(owner, {:compile_worker, self()})
    end

    :ok
  end

  defp target, do: Application.get_env(@app, @key)

  defp autoload_opt?(:autoload), do: true
  defp autoload_opt?({:autoload, value}) when value != false, do: true
  defp autoload_opt?(_other), do: false
end
