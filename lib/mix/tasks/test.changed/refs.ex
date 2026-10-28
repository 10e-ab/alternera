defmodule Mix.Tasks.Test.Changed.Refs do
  @moduledoc """
  Which modules each test file references, recorded by `mix test.changed`
  as it runs them.

  Mix keeps the same information in its `--stale` manifest, but only a
  full `mix test --stale` writes it, and a `--stale` run given files or a
  partition prunes it to those files. This store is written by every
  `mix test.changed` run instead: a compiler tracer watches the selected
  files being required and records every remote call, imported call,
  alias, struct, `require` and `import` under the file it came from. Each
  entry is keyed by the file's content digest, so an edit makes the entry
  stale and the file runs regardless until the next run records it again.
  Mix's manifest seeds a file this store has not seen yet, as long as the
  file is no newer than that manifest.
  """

  use Boundary, classify_to: AlterneraProxyWeb

  @store "compile.test_changed"
  @vsn 1
  @table_key {__MODULE__, :table}

  @typedoc "test file path => {content digest, modules it references}"
  @type store :: %{Path.t() => {binary(), [module()]}}

  @doc "Where the store lives: next to Mix's own manifests."
  def path, do: Path.join(Mix.Project.manifest_path(), @store)

  @doc "The store, or an empty one when there is none yet or its format is not this one."
  @spec read() :: store()
  def read do
    case File.read(path()) do
      {:ok, bin} ->
        case :erlang.binary_to_term(bin) do
          {@vsn, %{} = store} ->
            store

          _other ->
            Mix.shell().info(
              "#{path()} is from another version of mix test.changed; starting over"
            )

            %{}
        end

      {:error, :enoent} ->
        %{}

      {:error, reason} ->
        Mix.raise("cannot read #{path()}: #{:file.format_error(reason)}")
    end
  end

  @spec write(store()) :: :ok
  def write(store) do
    File.mkdir_p!(Path.dirname(path()))
    File.write!(path(), :erlang.term_to_binary({@vsn, store}, [:compressed]))
  end

  @doc "The digest an entry is keyed by."
  def digest(content), do: :erlang.md5(content)

  ## Tracing

  @doc """
  Starts recording references. Returns the session to pass to
  `stop_tracing/1`. Sessions nest: an inner one takes the events until it
  stops, then the outer one continues.
  """
  def start_tracing do
    table = :ets.new(__MODULE__, [:bag, :public, write_concurrency: true])
    previous = :persistent_term.get(@table_key, nil)
    :persistent_term.put(@table_key, table)

    tracers = Code.get_compiler_option(:tracers)
    unless __MODULE__ in tracers, do: Code.put_compiler_option(:tracers, [__MODULE__ | tracers])

    %{table: table, previous: previous}
  end

  @doc "Stops the session and returns what it recorded: file => modules."
  @spec stop_tracing(map()) :: %{Path.t() => [module()]}
  def stop_tracing(%{table: table, previous: previous}) do
    if previous do
      :persistent_term.put(@table_key, previous)
    else
      :persistent_term.erase(@table_key)

      Code.put_compiler_option(
        :tracers,
        List.delete(Code.get_compiler_option(:tracers), __MODULE__)
      )
    end

    refs =
      table
      |> :ets.tab2list()
      |> Enum.group_by(fn {file, _module} -> file end, fn {_file, module} -> module end)
      |> Map.new(fn {file, modules} -> {file, Enum.uniq(modules)} end)

    :ets.delete(table)
    refs
  end

  @doc false
  # The compiler tracer callback, run in the compiler's processes.
  def trace(event, env) do
    with module when is_atom(module) <- referenced(event),
         table when table != nil <- :persistent_term.get(@table_key, nil) do
      try do
        :ets.insert(table, {Path.relative_to_cwd(env.file), module})
      rescue
        # The session ended while this file was still compiling; its
        # references belong to no session.
        ArgumentError -> :ok
      end
    end

    :ok
  end

  defp referenced({:remote_function, _meta, module, _name, _arity}), do: module
  defp referenced({:remote_macro, _meta, module, _name, _arity}), do: module
  defp referenced({:imported_function, _meta, module, _name, _arity}), do: module
  defp referenced({:imported_macro, _meta, module, _name, _arity}), do: module
  defp referenced({:alias_reference, _meta, module}), do: module
  defp referenced({:struct_expansion, _meta, module, _keys}), do: module
  defp referenced({:require, _meta, module, _opts}), do: module
  defp referenced({:import, _meta, module, _opts}), do: module
  defp referenced(_event), do: nil
end
