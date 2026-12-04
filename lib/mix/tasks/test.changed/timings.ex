defmodule Mix.Tasks.Test.Changed.Timings do
  @moduledoc """
  How long each test file took when `mix test.changed` last ran it, so
  that `Mix.Tasks.Test.Changed.Partitions` can balance partitions by time
  rather than by file count.

  An ExUnit formatter added beside the configured ones (`install/0`)
  measures each test module from its `:module_started` to its
  `:module_finished` event and adds that time to the module's file. For an
  `async: false` module that is its time in the serial phase; an async
  module shares the BEAM with others, so its time is longer than its share
  of the async phase, which the partitioner allows for. At
  `:suite_finished` the formatter leaves the times where `take/0` picks
  them up after `mix test` returns (ExUnit stops its formatters, and so
  waits for that event, before it returns).

  The times sit in the git common directory beside the references
  (`.git/alternera/test_changed_timings`), shared by every worktree, keyed
  by path alone: a file's time changes little when it is edited. Only a
  run that passes nothing to `mix test` records times, since a filter
  (`--only`, `--failed`, a `file:line`) runs part of a file.
  """

  use Boundary, classify_to: AlterneraWeb
  use GenServer

  alias Mix.Tasks.Test.Changed.Refs

  @store "alternera/test_changed_timings"
  @vsn 1
  @result_key {__MODULE__, :result}

  @typedoc "test file path => milliseconds"
  @type t :: %{Path.t() => non_neg_integer()}

  ## Recording

  @doc "Adds this formatter to the ones ExUnit will run."
  def install do
    Application.ensure_loaded(:ex_unit)
    formatters = Application.get_env(:ex_unit, :formatters, [ExUnit.CLIFormatter])

    unless __MODULE__ in formatters,
      do: Application.put_env(:ex_unit, :formatters, formatters ++ [__MODULE__])

    :ok
  end

  @doc "Takes the formatter back out (`install/0` undone)."
  def uninstall do
    formatters = Application.get_env(:ex_unit, :formatters, [])
    Application.put_env(:ex_unit, :formatters, List.delete(formatters, __MODULE__))
  end

  @doc "The times the last run measured, removed so a second run starts empty."
  @spec take() :: t()
  def take do
    times = :persistent_term.get(@result_key, %{})
    :persistent_term.erase(@result_key)
    times
  end

  @impl GenServer
  def init(_opts), do: {:ok, %{started: %{}, times: %{}}}

  @impl GenServer
  def handle_cast({:module_started, %ExUnit.TestModule{name: name}}, state) do
    {:noreply, put_in(state.started[name], System.monotonic_time(:millisecond))}
  end

  def handle_cast({:module_finished, %ExUnit.TestModule{name: name, file: file}}, state) do
    case Map.pop(state.started, name) do
      {nil, _started} ->
        {:noreply, state}

      {at, started} ->
        ms = System.monotonic_time(:millisecond) - at
        path = Path.relative_to_cwd(file)

        {:noreply,
         %{state | started: started, times: Map.update(state.times, path, ms, &(&1 + ms))}}
    end
  end

  def handle_cast({:suite_finished, _times_us}, state) do
    :persistent_term.put(@result_key, state.times)
    {:noreply, state}
  end

  def handle_cast(_event, state), do: {:noreply, state}

  ## The store

  @doc "The recorded times; empty when there are none yet."
  @spec read(Path.t() | :default) :: t()
  def read(path \\ :default) do
    path = if path == :default, do: path(), else: path

    case File.read(path) do
      {:ok, bin} ->
        case :erlang.binary_to_term(bin) do
          {@vsn, %{} = times} ->
            times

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

  @doc "Merges `times` into the store as it is on disk now, newer over older."
  @spec merge(t(), Path.t() | :default) :: :ok
  def merge(times, path \\ :default)
  def merge(times, _path) when times == %{}, do: :ok

  def merge(times, path) do
    path = if path == :default, do: path(), else: path
    Refs.write_atomically!(path, {@vsn, Map.merge(read(path), times)})
  end

  defp path, do: Refs.shared_path(@store, "compile.test_changed_timings")
end
