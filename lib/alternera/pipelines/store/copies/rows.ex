defmodule Alternera.Pipelines.Store.Copies.Rows do
  @moduledoc """
  What the copies of persistent stores (`Store.Copies`) ask the database: which
  stores there are, what one holds, and the storing of a write that was kept
  through an outage. A store here is all its environments' entries together.

  A failure is logged by the caller, who knows what it was for.
  """

  require Logger

  alias Alternera.Pipelines.Store.Copies.Entry
  alias Alternera.Pipelines.Store.Scope
  alias Alternera.Repo

  @table "pipeline_store_entries"
  @timeout 15_000
  @default_environment "00000000-0000-0000-0000-000000000000"
  @live "(expires_at IS NULL OR expires_at > now())"
  # The columns have the time zone of the server, which `now()` gives them.
  @written "(extract(epoch from written_at::timestamptz) * 1000)::bigint"
  @expires "(extract(epoch from expires_at::timestamptz) * 1000)::bigint"

  @type store :: {String.t(), String.t()}
  @typedoc "An entry's key in the copy: its store key (`Store.Scope`) and its key as stored."
  @type key :: {String.t(), String.t()}

  @doc "Every persistent store with its settings."
  @spec stores() :: {:ok, [{store(), map()}]} | {:error, term()}
  def stores do
    with {:ok, %{rows: rows}} <-
           ask(
             "SELECT tenant_id::text, name, when_full, reads, during_outage, read_cache_ms " <>
               "FROM pipeline_store_configs WHERE kind = 'persistent'",
             []
           ) do
      {:ok,
       for [tenant_id, name, when_full, reads, during_outage, read_cache_ms] <- rows do
         {{tenant_id, name},
          %{
            when_full: String.to_existing_atom(when_full),
            reads: String.to_existing_atom(reads),
            during_outage: String.to_existing_atom(during_outage),
            read_cache_ms: read_cache_ms
          }}
       end}
    end
  end

  @doc """
  What tells whether a copy is the same as the store: the live entries, their
  bytes, and the sums of their numbers and of their times. The times find a
  write of a version of Alternera that gave it no number.
  """
  @spec summary(store()) :: {:ok, map()} | {:error, term()}
  def summary({tenant_id, name}) do
    sql =
      "SELECT count(*), coalesce(sum(value_bytes), 0)::bigint, " <>
        "coalesce(sum(version), 0)::numeric::text, coalesce(sum(#{@written}), 0)::numeric::text " <>
        "FROM #{@table} WHERE tenant_id = $1 AND store = $2 AND #{@live}"

    with {:ok, %{rows: [[entries, bytes, versions, times]]}} <-
           ask(sql, [Ecto.UUID.dump!(tenant_id), name]) do
      {:ok,
       %{
         entries: entries,
         bytes: bytes,
         versions: String.to_integer(versions),
         times: String.to_integer(times)
       }}
    end
  end

  @doc "The live entries' keys, each with its number and time."
  @spec keys(store()) :: {:ok, %{key() => {non_neg_integer(), integer()}}} | {:error, term()}
  def keys({tenant_id, name}) do
    sql =
      "SELECT environment_id::text, key, version, #{@written} FROM #{@table} " <>
        "WHERE tenant_id = $1 AND store = $2 AND #{@live}"

    with {:ok, %{rows: rows}} <- ask(sql, [Ecto.UUID.dump!(tenant_id), name]) do
      {:ok,
       for(
         [environment, key, version, written_ms] <- rows,
         into: %{},
         do: {
           {store_key(tenant_id, environment), key},
           {version, written_ms}
         }
       )}
    end
  end

  @doc "The live entries of `keys`. One whose value cannot be read has `Entry.unreadable/0` for it, and is logged."
  @spec entries(store(), [key()]) :: {:ok, [{key(), Entry.t()}]} | {:error, term()}
  def entries({tenant_id, name}, keys) do
    {environments, stored} =
      keys |> Enum.map(fn {store_key, key} -> {environment(store_key), key} end) |> Enum.unzip()

    sql =
      "SELECT environment_id::text, key, readable_key, value, value_bytes, version, #{@written}, #{@expires} " <>
        "FROM #{@table} WHERE tenant_id = $1 AND store = $2 AND #{@live} " <>
        "AND (environment_id, key) IN (SELECT * FROM unnest($3::uuid[], $4::text[]))"

    with {:ok, %{rows: rows}} <-
           ask(sql, [Ecto.UUID.dump!(tenant_id), name, environments, stored]) do
      {:ok,
       for [environment, key, readable, bin, bytes, version, written_ms, expires_ms] <- rows do
         value =
           case decode(bin, {tenant_id, name}) do
             {:ok, value} -> value
             :error -> Entry.unreadable()
           end

         {{store_key(tenant_id, environment), key},
          %{
            version: Entry.version(version),
            readable: readable,
            value: value,
            bytes: bytes,
            written_ms: written_ms,
            expires_ms: expires_ms
          }}
       end}
    end
  end

  @doc """
  Stores a write that was kept (`Entry.settle/3`), in one transaction with the
  entry's row locked: the entry as it now is, `:newer` or `:mismatch`.
  """
  @spec store(store(), key(), Entry.kept(), pos_integer()) ::
          {:ok, Entry.t() | :newer | :mismatch} | {:error, term()}
  def store({_tenant_id, name} = store, {store_key, key}, kept, timeout \\ @timeout) do
    {tenant_id, _environment} = Scope.split(store_key)
    pk = [Ecto.UUID.dump!(tenant_id), environment(store_key), name, key]

    case Repo.transaction(fn -> settle(pk, store, kept, timeout) end, timeout: timeout) do
      # Another node inserted the key after it was looked for.
      {:error, :retry} -> store(store, {store_key, key}, kept, timeout)
      result -> result
    end
  rescue
    error -> {:error, error}
  catch
    :exit, reason -> {:error, reason}
  end

  defp settle([_tenant, _environment, _name, key] = pk, store, kept, timeout) do
    row = locked(pk, store, timeout)

    case Entry.settle(kept, row, System.os_time(:millisecond)) do
      {:store, value, written_ms, expires_ms} ->
        write(pk, row, {readable(kept, key), value, written_ms, expires_ms}, timeout)

      other ->
        other
    end
  end

  defp readable({:set, entry}, _key), do: entry.readable
  defp readable({:add, %{entry: entry}}, _key), do: entry.readable
  defp readable({:delete, _ms}, key), do: key

  defp locked(pk, store, timeout) do
    sql =
      "SELECT value, #{@written}, #{@expires}, #{@live} FROM #{@table} " <>
        "WHERE tenant_id = $1 AND environment_id = $2 AND store = $3 AND key = $4 FOR UPDATE"

    case Repo.query!(sql, pk, timeout: timeout).rows do
      [] ->
        nil

      [[bin, written_ms, expires_ms, live?]] ->
        case decode(bin, store) do
          {:ok, value} ->
            %{value: value, written_ms: written_ms, expires_ms: expires_ms, live?: live?}

          # Nothing can read it: it is replaced.
          :error ->
            %{value: nil, written_ms: 0, expires_ms: nil, live?: false}
        end
    end
  end

  defp write([_tenant, _environment, _name, key] = pk, row, entry, timeout) do
    {readable, value, written_ms, ends_ms} = entry
    bytes = :erlang.external_size(value) + byte_size(key)
    params = pk ++ [readable, :erlang.term_to_binary(value), bytes, written_ms, ends_ms]

    case Repo.query!(write_sql(row), params, timeout: timeout).rows do
      [[version]] ->
        %{
          version: Entry.version(version),
          readable: readable,
          value: value,
          bytes: bytes,
          written_ms: written_ms,
          expires_ms: ends_ms
        }

      [] ->
        Repo.rollback(:retry)
    end
  end

  @number "nextval('pipeline_store_entry_versions')"
  @from_ms "to_timestamp($8::bigint / 1000.0)"
  @to_ms "to_timestamp($9::bigint / 1000.0)"

  defp write_sql(nil) do
    "INSERT INTO #{@table} (tenant_id, environment_id, store, key, readable_key, value, " <>
      "value_bytes, written_at, expires_at, version) " <>
      "VALUES ($1, $2, $3, $4, $5, $6, $7, #{@from_ms}, #{@to_ms}, #{@number}) " <>
      "ON CONFLICT DO NOTHING RETURNING version"
  end

  defp write_sql(_row) do
    "UPDATE #{@table} SET readable_key = $5, value = $6, value_bytes = $7, " <>
      "written_at = #{@from_ms}, expires_at = #{@to_ms}, version = #{@number} " <>
      "WHERE tenant_id = $1 AND environment_id = $2 AND store = $3 AND key = $4 RETURNING version"
  end

  # -- helpers -----------------------------------------------------------------

  defp store_key(tenant_id, @default_environment), do: tenant_id
  defp store_key(tenant_id, environment), do: Scope.environment(tenant_id, environment)

  defp environment(store_key),
    do: Ecto.UUID.dump!(Scope.environment_id(store_key) || @default_environment)

  defp decode(bin, {tenant_id, name}) do
    {:ok, Plug.Crypto.non_executable_binary_to_term(bin, [:safe])}
  rescue
    ArgumentError ->
      Logger.error(
        "Pipeline store: a value of persistent store #{name} of tenant #{tenant_id} " <>
          "could not be read back (unknown atoms or a damaged row)"
      )

      :error
  end

  defp ask(sql, params) do
    Repo.query(sql, params, timeout: @timeout)
  rescue
    error -> {:error, error}
  catch
    :exit, reason -> {:error, reason}
  end
end
