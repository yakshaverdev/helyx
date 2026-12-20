defmodule Helyx.ProductSupervisor.CompileGuard do
  @moduledoc false
  # Compiler tracer + `@before_compile` guard active only for the file path
  # currently being compiled by `Helyx.ProductSupervisor.reload_module/2`.
  # Prevents `@compile {:autoload, true}` (including computed `@compile @opts`,
  # `Module.put_attribute/3`, and `@before_compile`-injected options) from
  # loading modules into the VM before `:code.soft_purge/1` and
  # `:code.atomic_load/1` run.

  @app :helyx_plugins
  @key __MODULE__

  @spec set_target(Path.t()) :: :ok
  def set_target(path), do: Application.put_env(@app, @key, path)

  @spec clear_target() :: :ok
  def clear_target, do: Application.delete_env(@app, @key)

  @spec trace(term(), Macro.Env.t()) :: :ok
  def trace(_event, env) do
    if env.module != nil and env.file == target() and Module.open?(env.module) do
      check!(env)
      ensure_before_compile(env.module)
    end

    :ok
  end

  defmacro __before_compile__(env) do
    check!(env)
    :ok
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

  defp ensure_before_compile(mod) do
    case Module.get_attribute(mod, :before_compile) do
      [{__MODULE__, :__before_compile__} | _] -> :ok
      _other -> Module.put_attribute(mod, :before_compile, __MODULE__)
    end
  end

  defp target, do: Application.get_env(@app, @key)

  defp autoload_opt?(:autoload), do: true
  defp autoload_opt?({:autoload, value}) when value != false, do: true
  defp autoload_opt?(_other), do: false
end
