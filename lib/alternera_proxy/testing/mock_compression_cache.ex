defmodule AlterneraProxy.Testing.MockCompressionCache do
  @moduledoc """
  Compressed mock bodies, computed once per test version and coding.

  A mock with a remembered `response_content_encoding` stores its body as
  plaintext and re-compresses it at serve time (`TestExecutor`). The result is
  a pure function of the stored body and the coding, so recomputing it per
  request only burned CPU — about a second per megabyte for brotli at the
  library's default quality — and, for a file-backed body, read the whole file
  into the serving process on every hit. The executor now asks here first.

  One public ETS table, owned by this process so it outlives any codec. The
  key is `{test_id, version, coding}` where `version` is the test's
  `updated_at` (baked into compiled mocks too): a test edit produces a new
  key, and the stale entry ages out under the size cap. Entries above
  `max_entry_bytes` are not cached at all (they are served compressed, just
  recomputed), and once the table holds more than `max_total_bytes` it is
  cleared wholesale — simple, and a cold cache costs one compression per hot
  mock, not a wrong response. Both caps come from
  `config :alternera_proxy, :mock_compression_cache`.
  """

  use GenServer

  require Logger

  @table :mock_compression_cache
  @total_key :__total_bytes__

  @default_max_entry_bytes 16 * 1024 * 1024
  @default_max_total_bytes 256 * 1024 * 1024

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    _ =
      :ets.new(@table, [
        :named_table,
        :public,
        :set,
        read_concurrency: true,
        write_concurrency: true
      ])

    true = :ets.insert(@table, {@total_key, 0})
    {:ok, %{}}
  end

  @doc """
  The cache key for `test` served as `coding`, or `nil` when the test cannot
  be keyed (no id or no version) — `fetch/1` then always misses and `put/2` is
  a no-op, so an unkeyable test is simply compressed per serve as before.
  """
  @spec key(map(), String.t()) :: tuple() | nil
  def key(test, coding) when is_map(test) and is_binary(coding) do
    case {Map.get(test, :id), Map.get(test, :updated_at)} do
      {id, version} when not is_nil(id) and not is_nil(version) -> {id, version, coding}
      _ -> nil
    end
  end

  @doc "The cached compressed body for `key`, or `:miss`."
  @spec fetch(tuple() | nil) :: {:hit, binary()} | :miss
  def fetch(nil), do: :miss

  def fetch(key) do
    case :ets.lookup(@table, key) do
      [{^key, compressed}] -> {:hit, compressed}
      [] -> :miss
    end
  rescue
    # The table is absent only before this process has started (boot) or
    # after it crashed; either way a miss is the right answer.
    ArgumentError -> :miss
  end

  @doc """
  Remembers `compressed` under `key`. Oversized entries are not stored; a
  table over its total cap is cleared before the insert.
  """
  @spec put(tuple() | nil, binary()) :: :ok
  def put(nil, _compressed), do: :ok

  def put(key, compressed) when is_binary(compressed) do
    size = byte_size(compressed)

    cond do
      size > max_entry_bytes() ->
        :ok

      # A concurrent serve may have stored the same bytes a moment ago; only
      # the insert that actually landed counts toward the total.
      :ets.insert_new(@table, {key, compressed}) ->
        total = :ets.update_counter(@table, @total_key, {2, size}, {@total_key, 0})

        if total > max_total_bytes() do
          Logger.debug(
            "[MockCompressionCache] #{total} bytes cached, over the #{max_total_bytes()} cap — clearing"
          )

          clear()
        end

        :ok

      true ->
        :ok
    end
  rescue
    ArgumentError -> :ok
  end

  @doc "Drops every cached body."
  @spec clear() :: :ok
  def clear do
    true = :ets.delete_all_objects(@table)
    true = :ets.insert(@table, {@total_key, 0})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Entry count and cached bytes, for diagnostics and tests."
  @spec stats() :: %{entries: non_neg_integer(), bytes: non_neg_integer()}
  def stats do
    bytes =
      case :ets.lookup(@table, @total_key) do
        [{@total_key, total}] -> total
        [] -> 0
      end

    %{entries: max(:ets.info(@table, :size) - 1, 0), bytes: bytes}
  rescue
    ArgumentError -> %{entries: 0, bytes: 0}
  end

  defp max_entry_bytes, do: config(:max_entry_bytes, @default_max_entry_bytes)
  defp max_total_bytes, do: config(:max_total_bytes, @default_max_total_bytes)

  defp config(key, default) do
    :alternera_proxy
    |> Application.get_env(:mock_compression_cache, [])
    |> Keyword.get(key, default)
  end
end
