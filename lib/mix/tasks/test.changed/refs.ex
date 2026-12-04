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

  The store lives in the git common directory, not in `_build`, so that
  every checkout of the repository shares it: a new worktree starts with
  every file the other checkouts have recorded instead of running the
  whole suite. An entry is keyed by the file's path and content digest, so
  a file that differs between two checkouts has an entry for each version
  (the newest four of a path are kept). A write
  merges into the store as it is on disk at that moment and replaces it
  by a rename, so two checkouts writing at once lose at most the entries
  of one of them, which then run again. Outside a git repository the
  store falls back to `_build`, next to Mix's own manifests.
  """

  use Boundary, classify_to: AlterneraWeb

  @store "compile.test_changed"
  @shared_store "alternera/test_changed_refs"
  @vsn 2
  @versions_kept 4
  @table_key {__MODULE__, :table}

  @typedoc """
  {test file path, content digest} => {modules it references, when it was
  written (system time, seconds)}
  """
  @type store :: %{{Path.t(), binary()} => {[module()], integer()}}

  @typedoc "What a run recorded: test file path => {content digest, modules it references}"
  @type recorded :: %{Path.t() => {binary(), [module()]}}

  @doc """
  Where the store lives: in the git common directory, shared by every
  worktree, or next to Mix's own manifests outside a git repository.
  """
  def path, do: shared_path(@shared_store, @store)

  @doc false
  # `name` under the git common directory, or `fallback` next to Mix's
  # manifests outside a git repository.
  def shared_path(name, fallback) do
    case System.cmd("git", ["rev-parse", "--git-common-dir"], stderr_to_stdout: true) do
      {dir, 0} -> Path.expand(Path.join(String.trim(dir), name))
      {_out, _status} -> Path.join(Mix.Project.manifest_path(), fallback)
    end
  end

  @doc false
  # Writes `term` to `path` through a temporary file and a rename, so a
  # reader never sees half a file.
  def write_atomically!(path, term) do
    tmp = "#{path}.#{System.os_time()}.#{:erlang.phash2(self())}.tmp"
    File.mkdir_p!(Path.dirname(path))
    File.write!(tmp, :erlang.term_to_binary(term, [:compressed]))
    File.rename!(tmp, path)
  end

  # Where the store lived before it moved to the git common directory; a
  # checkout that has one seeds the shared store from it once.
  defp legacy_path, do: Path.join(Mix.Project.manifest_path(), @store)

  @doc """
  The store, or an empty one when there is none yet or its format is not
  this one. While the shared store does not exist yet, a store this
  checkout's `_build` still holds stands in for it.
  """
  @spec read() :: store()
  def read do
    shared = path()
    legacy = legacy_path()

    if not File.exists?(shared) and shared != legacy and File.exists?(legacy),
      do: read(legacy),
      else: read(shared)
  end

  @doc false
  # The store at `path`, empty when there is none; tests read a store of
  # their own.
  def read(path) do
    case File.read(path) do
      {:ok, bin} ->
        case :erlang.binary_to_term(bin) do
          {@vsn, %{} = store} ->
            store

          # One entry per path, from before entries were keyed by digest too.
          {1, %{} = store} ->
            Map.new(store, fn {path, {digest, refs}} -> {{path, digest}, {refs, 0}} end)

          _other ->
            Mix.shell().info("#{path} is from another version of mix test.changed; starting over")
            %{}
        end

      {:error, :enoent} ->
        %{}

      {:error, reason} ->
        Mix.raise("cannot read #{path}: #{:file.format_error(reason)}")
    end
  end

  @doc "The modules the file at `path` with content `digest` references, if recorded."
  @spec lookup(store(), Path.t(), binary()) :: {:ok, [module()]} | :error
  def lookup(store, path, digest) do
    case store do
      %{{^path, ^digest} => {refs, _written}} -> {:ok, refs}
      _ -> :error
    end
  end

  @doc """
  Merges `recorded` into the store as it is on disk now, keeping the
  newest #{@versions_kept} versions of each path, and replaces the file by
  a rename, so a reader never sees half a file and a concurrent writer's
  entries are kept unless its rename lands between this read and this
  rename.
  """
  @spec merge(recorded(), Path.t() | :default) :: :ok
  def merge(recorded, path \\ :default) do
    {path, on_disk} = if path == :default, do: {path(), read()}, else: {path, read(path)}
    now = System.system_time(:second)

    store =
      on_disk
      |> Map.merge(
        Map.new(recorded, fn {file, {digest, refs}} -> {{file, digest}, {refs, now}} end)
      )
      |> prune()

    write_atomically!(path, {@vsn, store})
  end

  # Keeps the newest versions of each path; an edited test file adds one
  # per run, which would otherwise pile up.
  defp prune(store) do
    store
    |> Enum.group_by(fn {{file, _digest}, _value} -> file end)
    |> Enum.flat_map(fn {_file, versions} ->
      versions
      |> Enum.sort_by(fn {_key, {_refs, written}} -> written end, :desc)
      |> Enum.take(@versions_kept)
    end)
    |> Map.new()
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
