defmodule AlterneraProxy.Pipelines.Store.ResponseFill do
  @moduledoc """
  Keeps an upstream response for a response cache (spec 062 S3, S4,
  research R8, R9): a copy of the body taken beside the client's, never in
  its way.

  The door opens a fill at the response head for the fills the runner
  marked (`open/2`, `Pipelines.Runner.response_fills/1`), with the head as
  the upstream sent it (status, headers in their own case, before the
  response steps). Each piece of the upstream's body, de-chunked but not
  decompressed, goes in with `feed/2` after the door wrote it to the
  client; trailers with `trailers/2`. When the body ended cleanly the door
  calls `finalize/1`, which stores the response and completes the flight;
  on every other end `discard/2`, which drops the copy and abandons the
  flight, so its waiters run uncached. The doors carry the fill on the
  recording accumulator (`Streaming.Recording`), which feeds it where it
  captures the response body and discards what is left when it emits.

  The copy is a `Proxy.BodyTee`: in memory up to the spill threshold (the
  container's `limits.spill_threshold_bytes`, else the tenant's
  `cache_spill_threshold_bytes`), past it in a file under
  `{storage}/tenants/<tenant>/cache/`, mode 0600. The in-memory part claims
  `Proxy.HeldBytesBudget` while the body streams; a refused claim sends the
  copy to a file from the first byte. The copy is dropped the moment it
  goes past the body limit (`limits.max_body_bytes`, else the tenant's
  `cache_max_body_bytes`; the smaller of the two, Q11): its memory or file
  is released at once and the flight abandoned while the client's stream
  goes on (FR-038).

  The entry is a `:response` value of plain data:
  `%{"status", "headers" => [[name, value]], "body", "trailers"}`. The
  body is a binary, or `{:file, path, size}` for a spilled one, kept at
  `tenants/<tenant>/cache/<hash of the store>/<n>.body`. The store
  releases that file when the entry is replaced, evicted or deleted
  (`Store.Writer`); `Store.Sweeper` removes every `tenants/*/cache` at
  boot (D1). A hit reads the file through a hard link of its own
  (`Plugin.Body.link/1`), so an eviction during a long download does
  not take the bytes away.

  The headers are kept without the ones that frame or belong to the
  upstream's connection (`Connection`, `Keep-Alive`, `Transfer-Encoding`,
  `Content-Length`, `TE`, `Trailer`, `Upgrade`, `Proxy-Connection`, and
  any `Connection` names): the body is kept decoded, and the door that
  serves a hit frames it itself, on HTTP/2 without connection headers.
  """

  require Logger

  alias AlterneraProxy.BodyStorage
  alias AlterneraProxy.Pipelines.Store
  alias AlterneraProxy.Pipelines.Store.Flight
  alias AlterneraProxy.Plugin.Body
  alias AlterneraProxy.Proxy.BodyTee
  alias AlterneraProxy.Proxy.HeldBytesBudget

  require Body

  @file_mode 0o600

  defstruct [:fills, :head, :tee, :claim, :cap, :dir, trailers: [], dropped: nil, observers: []]

  @type t :: %__MODULE__{}

  @type head :: %{status: 100..599, headers: [{String.t(), String.t()}]}

  @type response :: %{
          status: 100..599,
          headers: [{String.t(), String.t()}],
          body: binary() | Body.t(),
          trailers: [{String.t(), String.t()}]
        }

  @doc """
  A fill for the response whose head is `head`, or nil for no fills. All
  `fills` (one per response cache the exchange passed) share the copy;
  each is stored under its own limit.
  """
  @spec open([map()], head()) :: t() | nil
  def open(fills, head) do
    # A holding step's body observer (`Plugin.BodyObserver`,
    # `%{observer: {module, state}, once: ref}`) sees the head the door
    # opened the copy with (`open/2`, when it has one), each piece as the copy does,
    # read-only, and its end, once (`ended/3`): `finish/2` with the
    # trailers on a clean end or `abort/2` with why on any other.
    {observers, fills} = Enum.split_with(fills, &is_map_key(&1, :observer))
    observers = Enum.map(observers, &opened(&1, head))

    case open_fills(fills, head) do
      nil when observers == [] -> nil
      nil -> %__MODULE__{fills: [], head: head, observers: observers}
      fill -> %{fill | observers: observers}
    end
  end

  defp open_fills([], _head), do: nil

  defp open_fills([first | _] = fills, head) do
    cap = fills |> Enum.map(&max_body_bytes/1) |> Enum.max()
    threshold = fills |> Enum.map(&spill_threshold/1) |> Enum.min() |> min(cap)
    dir = cache_dir(first.tenant)

    {threshold, claim} =
      case HeldBytesBudget.claim(threshold) do
        {:ok, claim} -> {threshold, claim}
        {:error, :budget_exhausted} -> {0, nil}
      end

    %__MODULE__{
      fills: fills,
      head: head,
      cap: cap,
      dir: dir,
      claim: claim,
      tee:
        BodyTee.init(
          on_overflow: :spill_to_file,
          threshold: threshold,
          file_mode: @file_mode,
          path: Path.join(dir, "fill-#{System.unique_integer([:positive])}.body")
        )
    }
    |> make_dir(threshold)
  end

  # The spill file's directory, made when the copy may need it.
  defp make_dir(%__MODULE__{} = fill, threshold) when threshold >= fill.cap, do: fill

  defp make_dir(%__MODULE__{} = fill, _threshold) do
    case File.mkdir_p(fill.dir) do
      :ok ->
        fill

      {:error, reason} ->
        Logger.error(
          "Pipeline response cache: could not make #{fill.dir}: #{inspect(reason)}; " <>
            "the response is not kept"
        )

        drop(fill, "aborted")
    end
  end

  @doc "Adds a piece of the upstream's body. Past the body limit the copy is dropped."
  @spec feed(t() | nil, iodata()) :: t() | nil
  def feed(nil, _bytes), do: nil

  def feed(%__MODULE__{observers: [_ | _] = observers} = fill, bytes) do
    observers = Enum.map(observers, &observed(&1, :chunk, bytes))
    feed_copy(%{fill | observers: observers}, bytes)
  end

  def feed(fill, bytes), do: feed_copy(fill, bytes)

  defp feed_copy(%__MODULE__{fills: []} = fill, _bytes), do: fill
  defp feed_copy(%__MODULE__{dropped: reason} = fill, _bytes) when is_binary(reason), do: fill

  defp feed_copy(%__MODULE__{} = fill, bytes) do
    tee = BodyTee.capture(fill.tee, bytes)

    if tee.total_size > fill.cap,
      do: drop(%{fill | tee: tee}, "too_large"),
      else: %{fill | tee: tee}
  end

  @doc "Adds the upstream's trailers."
  @spec trailers(t() | nil, [{String.t(), String.t()}] | nil) :: t() | nil
  def trailers(nil, _trailers), do: nil
  def trailers(fill, nil), do: fill
  def trailers(%__MODULE__{dropped: reason} = fill, _list) when is_binary(reason), do: fill
  def trailers(%__MODULE__{} = fill, list), do: %{fill | trailers: fill.trailers ++ list}

  @doc "Whether the copy is still being kept (not dropped)."
  @spec keeping?(t() | nil) :: boolean()
  def keeping?(%__MODULE__{dropped: nil}), do: true
  def keeping?(_fill), do: false

  @doc """
  The body ended cleanly: stores the response for each fill and completes
  its flight. `:ok`, or `{:bypass, reason}` when it was not kept.
  """
  @spec finalize(t() | nil) :: :ok | {:bypass, String.t()}
  def finalize(nil), do: :ok

  def finalize(%__MODULE__{observers: [_ | _] = observers} = fill) do
    Enum.each(observers, &ended(&1, :finish, fill.trailers))
    finalize(%{fill | observers: []})
  end

  def finalize(%__MODULE__{fills: []}), do: :ok
  def finalize(%__MODULE__{dropped: reason}) when is_binary(reason), do: {:bypass, reason}

  # The memory claim is given back once the body is stored: the store's
  # own limits count it from there. It is given back in `after` so that a
  # store that raises (a crashed writer, an unreadable spill file) never
  # leaves the instance's held-bytes budget short until the process dies.
  def finalize(%__MODULE__{} = fill) do
    store_copy(fill)
  after
    HeldBytesBudget.release(fill.claim)
  end

  defp store_copy(fill) do
    case BodyTee.finalize(fill.tee) do
      {:inline, body, _size, false} ->
        fill.fills |> Enum.map(&store_one(fill, &1, body, byte_size(body))) |> first_result()

      {:file, path, size} ->
        results = Enum.map(fill.fills, &store_one(fill, &1, {:file, path, size}, size))
        remove_copy(path)
        first_result(results)

      other ->
        Logger.error(
          "Pipeline response cache: the copy of the body was lost (#{inspect(other)}); " <>
            "the response is not kept"
        )

        Enum.each(fill.fills, &give_up/1)
        {:bypass, "aborted"}
    end
  end

  @doc """
  The body did not end cleanly (the client went away, the upstream broke
  off, a body step failed): the copy is dropped and the flights abandoned.
  """
  @spec discard(t() | nil, String.t()) :: :ok
  def discard(nil, _reason), do: :ok

  def discard(%__MODULE__{observers: [_ | _] = observers} = fill, reason) do
    Enum.each(observers, &ended(&1, :abort, reason))
    discard(%{fill | observers: []}, reason)
  end

  def discard(%__MODULE__{fills: []}, _reason), do: :ok
  def discard(%__MODULE__{dropped: dropped}, _reason) when is_binary(dropped), do: :ok

  def discard(%__MODULE__{} = fill, reason) do
    _ = drop(fill, reason)
    :ok
  end

  @doc """
  Stores a response held whole (`store/2` for a body in hand): `:ok`, or
  `{:bypass, reason}` when it is not kept.
  """
  @spec store(map(), response()) :: :ok | {:bypass, String.t()}
  def store(fill, response) do
    open = open([fill], %{status: response.status, headers: response.headers})

    response.body
    |> chunks()
    |> Enum.reduce(open, &feed(&2, &1))
    |> trailers(Map.get(response, :trailers) || [])
    |> finalize()
  end

  @doc """
  Feeds a body held whole (an answer made on the request side) to a
  body observer, and finishes it.
  """
  @spec observe_whole(map(), binary() | Body.t()) :: :ok
  def observe_whole(%{observer: _observer} = observing, body) do
    observing = opened(observing, Map.get(observing, :head))
    observing = body |> chunks() |> Enum.reduce(observing, &observed(&2, :chunk, &1))
    ended(observing, :finish, [])
    :ok
  end

  @doc """
  Ends a body observer whose body no door opened (the exchange ended
  before it did): `abort/2` with `reason`, unless it already ended.
  """
  @spec abandon(map(), String.t()) :: :ok
  def abandon(%{observer: _observer} = observing, reason) do
    ended(observing, :abort, reason)
    :ok
  end

  defp opened(observing, nil), do: observing

  defp opened(%{observer: {module, _state}} = observing, head) do
    if function_exported?(module, :open, 2),
      do: observed(observing, :open, head),
      else: observing
  end

  defp opened(observing, _head), do: observing

  # An observer that has ended (a cleanup that abandoned the exchange got
  # there first, as when a later response step answered) is not called
  # again: no open or chunk follows its end.
  defp observed(observing, call, arg) do
    if ended?(Map.get(observing, :once)),
      do: %{observing | observer: nil},
      else: %{observing | observer: observe(observing.observer, call, arg)}
  end

  # The end is called once for each observer, whichever process gets
  # there first (`once`, an `:atomics` the runner made with it): a door
  # that finished it and the cleanup that abandons the exchange after
  # (`Runner.abandon_response_fills/1`) both reach it.
  defp ended(%{observer: nil}, _call, _arg), do: :ok

  defp ended(observing, call, arg) do
    if first_end?(Map.get(observing, :once)), do: observe(observing.observer, call, arg)
    :ok
  end

  defp ended?(nil), do: false
  defp ended?(once), do: :atomics.get(once, 1) == 1

  defp first_end?(nil), do: true
  defp first_end?(once), do: :atomics.compare_exchange(once, 1, 0, 1) == :ok

  # An observer that raises is logged and dropped: what the client gets
  # never depends on it.
  defp observe(nil, _call, _arg), do: nil

  defp observe({module, state}, call, arg) do
    case apply(module, call, [arg, state]) do
      {:ok, state} -> {module, state}
      _done -> {module, state}
    end
  catch
    kind, reason ->
      Logger.error(
        "Pipeline body observer #{inspect(module)} failed on #{call}: " <>
          Exception.format(kind, reason, __STACKTRACE__)
      )

      nil
  end

  defp chunks(body) when is_binary(body), do: [body]
  defp chunks(body) when Body.is_body(body), do: Body.stream(body)
  defp chunks(_none), do: []

  @doc """
  An entry's value as a step, a script or a tool sees it: a body kept in
  a file is not read, it shows as nil with its size in `"body_bytes"`.
  """
  @spec plain(term()) :: term()
  def plain(%{"body" => {:file, _path, size}} = value),
    do: value |> Map.put("body", nil) |> Map.put("body_bytes", size)

  def plain(value), do: value

  @doc """
  An entry a hit is about to serve, its file body (if it has one) behind a
  hard link of the hit's own: an eviction or a replacement while the body
  streams to the client removes only the store's name. The link is a held
  file (`BodyStorage.held_file?/1`) in the tenant's body directory, so
  the door releases it when the response is out (`Plugin.Body.release/1`)
  and `TempFileCleanup` takes one a crash left behind; reading it keeps it
  fresh (`Plugin.Body.stream/2`). `:gone` when the file went before the
  link was made.
  """
  @spec pin(map(), String.t()) :: {:ok, map()} | :gone
  def pin(%{value: %{"body" => {:file, path, size}} = value} = entry, tenant) do
    link =
      BodyStorage.generate_file_path(
        "#{System.unique_integer([:positive])}-held-response",
        tenant,
        "",
        "application/octet-stream"
      )

    case File.ln(path, link) do
      :ok ->
        {:ok, %{entry | value: %{value | "body" => {:file, link, size}}}}

      {:error, reason} ->
        Logger.warning(
          "Pipeline response cache: the cached body #{path} could not be read: #{inspect(reason)}"
        )

        :gone
    end
  rescue
    error ->
      Logger.error("Pipeline response cache: could not pin a cached body: #{inspect(error)}")
      :gone
  end

  def pin(entry, _tenant), do: {:ok, entry}

  @doc "The directory a tenant's cached bodies spill to."
  @spec cache_dir(String.t()) :: Path.t()
  def cache_dir(tenant),
    do: Path.join([BodyStorage.storage_root(), "tenants", to_string(tenant), "cache"])

  # -- storing --------------------------------------------------------------

  defp first_result(results), do: Enum.find(results, :ok, &(&1 != :ok))

  defp store_one(fill, target, body, size) do
    if size > max_body_bytes(target) do
      finish(target, {:bypass, "too_large"})
    else
      case own_body(target, body) do
        {:ok, kept} -> finish(target, put(target, fill, kept))
        :error -> finish(target, {:bypass, "aborted"})
      end
    end
  end

  # A spilled body gets a name of its own under the store's directory (a
  # hard link to the copy, which is removed after): each store releases
  # its own file.
  defp own_body(_target, body) when is_binary(body), do: {:ok, body}

  defp own_body(target, {:file, path, size}) do
    dir = Path.join(cache_dir(target.tenant), store_dir(target.ref))
    dest = Path.join(dir, "#{System.unique_integer([:positive])}.body")

    with :ok <- File.mkdir_p(dir),
         :ok <- File.ln(path, dest) do
      {:ok, {:file, dest, size}}
    else
      {:error, reason} ->
        Logger.error(
          "Pipeline response cache #{target.cache_id}: could not keep the body at #{dest}: " <>
            inspect(reason)
        )

        :error
    end
  end

  # The copy's own name, once each store has a link of its own. A file left
  # behind lasts until the boot sweep of `tenants/*/cache`.
  defp remove_copy(path) do
    case File.rm(path) do
      :ok ->
        :ok

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Pipeline response cache: could not remove the copy #{path}: #{inspect(reason)}"
        )
    end
  end

  defp store_dir(ref) do
    :sha256
    |> :crypto.hash(:erlang.term_to_binary(ref))
    |> Base.url_encode64(padding: false)
    |> binary_part(0, 22)
  end

  # A Response cache step's fill carries the head as it reached its Close
  # when a step above the Close changed it (`Plugins.PluginHost`'s
  # `response_cache_keep/3`); every other is kept with the head the copy
  # was opened with.
  defp put(target, fill, body) do
    head = Map.get(target, :head) || fill.head

    value = %{
      "status" => head.status,
      "headers" => head.headers |> end_to_end() |> pairs(),
      "body" => body,
      "trailers" => pairs(fill.trailers)
    }

    opts =
      [kind: :response, overrides: target.limits] ++
        if(target.ttl, do: [ttl: target.ttl], else: [])

    case Store.put(target.tenant, target.ref, target.entry_key, value, opts) do
      :ok ->
        {:ok, value}

      {:error, :store_value_too_large} ->
        Body.release(file_body(body))
        {:bypass, "too_large"}

      {:error, reason} ->
        Body.release(file_body(body))

        Logger.error(
          "Pipeline response cache #{target.cache_id}: the response was not stored: #{inspect(reason)}"
        )

        {:bypass, "aborted"}
    end
  end

  defp file_body({:file, _path, _size} = body), do: body
  defp file_body(_body), do: nil

  defp finish(target, {:ok, value}) do
    with {flight_key, leader} <- target.flight,
         do: Flight.complete(flight_key, leader, %{value: value, kind: :response, age_s: 0})

    :ok
  end

  defp finish(target, {:bypass, _reason} = bypass) do
    give_up(target)
    bypass
  end

  defp give_up(target) do
    with {flight_key, leader} <- target.flight, do: Flight.abandon(flight_key, leader)
    Store.count_bypass(target.tenant, target.ref)
  end

  # Drops the copy at once: its memory and file go, the flights are
  # abandoned, and later pieces are not kept.
  defp drop(%__MODULE__{} = fill, reason) do
    if fill.tee, do: BodyTee.discard(fill.tee)
    HeldBytesBudget.release(fill.claim)
    Enum.each(fill.fills, &give_up/1)
    %{fill | tee: nil, claim: nil, trailers: [], dropped: reason}
  end

  # -- limits ---------------------------------------------------------------

  defp max_body_bytes(fill) do
    tenant_cap = Store.settings(fill.tenant).cache_max_body_bytes

    case Map.get(fill.limits || %{}, "max_body_bytes") do
      limit when is_integer(limit) -> min(limit, tenant_cap)
      _none -> tenant_cap
    end
  end

  defp spill_threshold(fill) do
    case Map.get(fill.limits || %{}, "spill_threshold_bytes") do
      limit when is_integer(limit) -> limit
      _none -> Store.settings(fill.tenant).cache_spill_threshold_bytes
    end
  end

  @hop_by_hop ~w(connection keep-alive transfer-encoding content-length te trailer upgrade proxy-connection)

  # The end-to-end headers: what `Connection` names goes with it.
  defp end_to_end(headers) do
    named =
      for {name, value} <- headers,
          String.downcase(to_string(name)) == "connection",
          token <- value |> to_string() |> String.split(","),
          do: token |> String.trim() |> String.downcase()

    drop = @hop_by_hop ++ named
    Enum.reject(headers, fn {name, _value} -> String.downcase(to_string(name)) in drop end)
  end

  defp pairs(headers),
    do: Enum.map(headers, fn {name, value} -> [to_string(name), to_string(value)] end)
end
