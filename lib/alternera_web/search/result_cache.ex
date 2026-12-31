defmodule AlterneraWeb.Search.ResultCache do
  @moduledoc """
  Keeps the Search page's per-type results across a trip to another page and
  back.

  `SearchLive` holds one snapshot per traffic type in its `type_cache` assign,
  but those die with the LiveView process, and every navigation link mounts a
  new one. This keeps the same snapshots outside the process, so coming back
  to Search shows what each type found instead of an empty page and a scan
  to get it back.

  Keyed by user, tenant and browser tab. The browser tab id is the socket's
  `tab_id` connect param, which `app.js` keeps in `sessionStorage` and hands
  a duplicated tab an id of its own, so two tabs side by side do not
  overwrite each other. A reload gets a new id on purpose: it asks for the
  page afresh, so it restores nothing, and `on_mount/4` drops what the old
  id held. Without an id (the disconnected render, or a client that sent
  none) nothing is read or written. The tenant is in the key because the
  rows are the tenant's: a tab switched to another tenant reads nothing of
  the first one's.

  Each type is two objects: its **results** (the snapshot `SearchLive` takes
  on a type switch, minus the timeline buckets) and its **chart** (the
  buckets per graph). They are written apart because they land apart: the
  stats run after the rows, and every graph loaded later would otherwise
  copy every row into ETS again. A `put/3` writes both, so buckets never
  outlive the rows they were counted from. A third object under the key,
  `:last_type`, names the type that was on screen last, so a bare `/search`
  reopens on it.

  An entry expires 30 minutes after it was last written or read.

  ## Caps

  Entries differ in size by orders of magnitude (a search holds up to
  10,000 rows, and an HTTP row with a body filter carries its text bodies),
  so the caps count rows rather than tabs; counting them costs nothing on a
  write. Evicting a type's results takes its chart with it.

    * **Per user, 30,000 rows**: three searches at the accumulation limit.
      Over it, that user's least recently used entries go first. Routine,
      so not logged.
    * **Server-wide, 300,000 rows**: a backstop, and reaching it is logged,
      because it means the cache holds far more than a handful of operators
      should need.

  The entry just written is never the one evicted. Two writes racing can
  overshoot a cap for a moment; the next write trims it.
  """

  import Phoenix.LiveView, only: [connected?: 1, get_connect_params: 1]

  require Logger

  @cache_table :search_result_cache
  @ttl_ms 30 * 60 * 1000
  @max_tab_id_bytes 64
  @max_rows_per_user 30_000
  @max_rows_total 300_000

  @type key :: {String.t(), String.t(), String.t()} | nil

  @doc "Create the table. Idempotent, safe to call from application start."
  @spec init_cache() :: :ok
  def init_cache do
    :ets.new(@cache_table, [:set, :public, :named_table, {:read_concurrency, true}])
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Drops what the browser tab id a reload replaced had cached.

  `app.js` sends the old id as `replaced_tab_id` on every join of the
  reloaded page, and dropping it again is a no-op. Mounted on the Search
  page; a reload that lands elsewhere leaves the old id's entries to the
  TTL.
  """
  def on_mount(:drop_replaced_tab, _params, _session, socket) do
    with true <- connected?(socket),
         %{id: user_id} <- socket.assigns[:current_user],
         %{"replaced_tab_id" => replaced} when is_binary(replaced) <- get_connect_params(socket) do
      drop_tab(user_id, replaced)
    end

    {:cont, socket}
  end

  @doc "The key for `user` in `tenant_id` and browser tab `tab_id`, or `nil` when unusable."
  @spec key(map() | nil, String.t() | nil, term()) :: key()
  def key(%{id: user_id}, tenant_id, tab_id)
      when is_binary(tenant_id) and is_binary(tab_id) and
             byte_size(tab_id) in 1..@max_tab_id_bytes,
      do: {user_id, tenant_id, tab_id}

  def key(_user, _tenant_id, _tab_id), do: nil

  @doc """
  Store `type`'s results and chart, replacing both, and name it the last
  type, then trim to the caps. `snapshot` is the map `SearchLive` keeps in
  `type_cache`: `assigns`, `url_params`, `rows`, `cached_at`; the buckets
  are lifted out of the assigns into the chart object.

  `opts` overrides the caps (`:max_rows_per_user`, `:max_rows_total`) for
  tests, which cannot fill 300,000 rows to reach them.
  """
  @spec put(key(), String.t(), map(), keyword()) :: :ok
  def put(key, type, snapshot, opts \\ [])

  def put(nil, _type, _snapshot, _opts), do: :ok

  def put({user_id, tenant_id, tab_id}, type, snapshot, opts) do
    now = now()
    sweep(now)
    expires_at = now + @ttl_ms
    written = {user_id, tenant_id, tab_id, type, :results}

    {buckets, assigns} = Map.pop(snapshot.assigns, :timeline_buckets, %{})
    results = %{snapshot | assigns: assigns}
    :ets.delete(@cache_table, {user_id, tenant_id, tab_id, type, :superseded})

    :ets.insert(@cache_table, [
      {written, results, expires_at, snapshot.rows, touch()},
      {{user_id, tenant_id, tab_id, type, :chart}, buckets, expires_at, 0, touch()},
      {{user_id, tenant_id, tab_id, :last_type, :meta}, type, expires_at, 0, touch()}
    ])

    per_user = Keyword.get(opts, :max_rows_per_user, @max_rows_per_user)
    total = Keyword.get(opts, :max_rows_total, @max_rows_total)

    evict_over(entries(user_id), per_user, written)

    case evict_over(entries(:all), total, written) do
      {_left, []} -> :ok
      {left, evicted} -> log_server_cap(total, left, evicted)
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Replace `type`'s chart and leave its results alone. Nothing is stored when
  the results are not cached (evicted, or never written), since a chart is
  only ever restored alongside them.
  """
  @spec put_chart(key(), String.t(), map()) :: :ok
  def put_chart(nil, _type, _buckets), do: :ok

  def put_chart({user_id, tenant_id, tab_id}, type, buckets) do
    if :ets.member(@cache_table, {user_id, tenant_id, tab_id, type, :results}) do
      :ets.insert(
        @cache_table,
        {{user_id, tenant_id, tab_id, type, :chart}, buckets, now() + @ttl_ms, 0, touch()}
      )
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Marks `type`'s results as those of an earlier search: another has begun.
  `fetch/1` gives them with `superseded?: true` until `put/4` replaces them.
  An object of its own, so the rows are not copied for it.
  """
  @spec supersede(key(), String.t()) :: :ok
  def supersede(nil, _type), do: :ok

  def supersede({user_id, tenant_id, tab_id}, type) do
    if :ets.member(@cache_table, {user_id, tenant_id, tab_id, type, :results}) do
      :ets.insert(
        @cache_table,
        {{user_id, tenant_id, tab_id, type, :superseded}, true, now() + @ttl_ms, 0, touch()}
      )
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Name `type` the one on screen last, without touching its results."
  @spec put_last_type(key(), String.t()) :: :ok
  def put_last_type(nil, _type), do: :ok

  def put_last_type({user_id, tenant_id, tab_id}, type) do
    :ets.insert(
      @cache_table,
      {{user_id, tenant_id, tab_id, :last_type, :meta}, type, now() + @ttl_ms, 0, touch()}
    )

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Every unexpired type under `key` as `%{snapshots: %{type => snapshot},
  last_type: type | nil}`. Reading extends every entry read. A chart without
  results is not a type. The snapshots come back in the shape `put/4` took,
  with the buckets back in the assigns.
  """
  @spec fetch(key()) :: %{snapshots: %{String.t() => map()}, last_type: String.t() | nil}
  def fetch(nil), do: %{snapshots: %{}, last_type: nil}

  def fetch({user_id, tenant_id, tab_id}) do
    now = now()

    spec = [
      {{{user_id, tenant_id, tab_id, :"$1", :"$2"}, :"$3", :"$4", :_, :_}, [{:>, :"$4", now}],
       [{{:"$1", :"$2", :"$3"}}]}
    ]

    objects = :ets.select(@cache_table, spec)

    Enum.each(objects, fn {type, part, _value} ->
      :ets.update_element(@cache_table, {user_id, tenant_id, tab_id, type, part}, [
        {3, now + @ttl_ms},
        {5, touch()}
      ])
    end)

    last_type =
      Enum.find_value(objects, fn
        {:last_type, :meta, type} -> type
        _ -> nil
      end)

    snapshots =
      objects
      |> Enum.reject(fn {type, _part, _value} -> type == :last_type end)
      |> Enum.group_by(fn {type, _part, _value} -> type end, fn {_type, part, value} ->
        {part, value}
      end)
      |> Enum.flat_map(fn {type, parts} ->
        case Map.new(parts) do
          %{results: results} = found ->
            buckets = Map.get(found, :chart, %{})
            results = put_in(results, [:assigns, :timeline_buckets], buckets)

            if Map.has_key?(found, :superseded),
              do: [{type, Map.put(results, :superseded?, true)}],
              else: [{type, results}]

          _chart_alone ->
            []
        end
      end)
      |> Map.new()

    %{snapshots: snapshots, last_type: last_type}
  rescue
    ArgumentError -> %{snapshots: %{}, last_type: nil}
  end

  @doc "Drop one type under `key`, results and chart."
  @spec delete(key(), String.t()) :: :ok
  def delete(nil, _type), do: :ok

  def delete({user_id, tenant_id, tab_id}, type) do
    :ets.delete(@cache_table, {user_id, tenant_id, tab_id, type, :results})
    :ets.delete(@cache_table, {user_id, tenant_id, tab_id, type, :chart})
    :ets.delete(@cache_table, {user_id, tenant_id, tab_id, type, :superseded})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Drop every entry under `key`."
  @spec drop(key()) :: :ok
  def drop(nil), do: :ok

  def drop({user_id, tenant_id, tab_id}) do
    :ets.match_delete(@cache_table, {{user_id, tenant_id, tab_id, :_, :_}, :_, :_, :_, :_})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Drop every entry a user's browser tab holds, for every tenant."
  @spec drop_tab(String.t(), String.t()) :: :ok
  def drop_tab(user_id, tab_id) when is_binary(tab_id) do
    :ets.match_delete(@cache_table, {{user_id, :_, tab_id, :_, :_}, :_, :_, :_, :_})
    :ok
  rescue
    ArgumentError -> :ok
  end

  # `{key, rows, touched}` for one user's results, or for everyone's. Charts
  # and the last-type marker are not counted: they carry no rows, and go with
  # the results they belong to.
  defp entries(user_id) do
    results = {:==, {:element, 5, :"$1"}, :results}

    guards =
      if user_id == :all, do: [results], else: [results, {:==, {:element, 1, :"$1"}, user_id}]

    :ets.select(@cache_table, [{{:"$1", :_, :_, :"$2", :"$3"}, guards, [{{:"$1", :"$2", :"$3"}}]}])
  end

  # Least recently used first, until the rows left fit under `cap`.
  defp evict_over(entries, cap, written) do
    total = Enum.sum_by(entries, fn {_key, rows, _touched} -> rows end)

    entries
    |> Enum.reject(fn {key, _rows, _touched} -> key == written end)
    |> Enum.sort_by(fn {_key, _rows, touched} -> touched end)
    |> Enum.reduce_while({total, []}, fn {key, rows, _touched}, {left, evicted} ->
      if left <= cap do
        {:halt, {left, evicted}}
      else
        :ets.delete(@cache_table, key)
        :ets.delete(@cache_table, put_elem(key, 4, :chart))
        :ets.delete(@cache_table, put_elem(key, 4, :superseded))
        {:cont, {left - rows, [{key, rows} | evicted]}}
      end
    end)
  end

  defp log_server_cap(cap, left, evicted) do
    rows = Enum.sum_by(evicted, fn {_key, rows} -> rows end)

    users =
      evicted
      |> Enum.map(fn {{user_id, _tenant, _tab, _type, _part}, _rows} -> user_id end)
      |> Enum.uniq()

    Logger.warning(
      "[SearchResultCache] server-wide cap of #{cap} rows reached: evicted " <>
        "#{length(evicted)} entries (#{rows} rows) from #{length(users)} users, #{left} rows left"
    )
  end

  # Recency for eviction. Monotonic and unique, so two writes in the same
  # millisecond still have an order.
  defp touch, do: System.unique_integer([:monotonic, :positive])

  # Expired entries go whenever something is written, so a browser tab that
  # is never used again does not hold its rows for the life of the node.
  defp sweep(now),
    do:
      :ets.select_delete(@cache_table, [{{:_, :_, :"$1", :_, :_}, [{:"=<", :"$1", now}], [true]}])

  defp now, do: System.monotonic_time(:millisecond)
end
