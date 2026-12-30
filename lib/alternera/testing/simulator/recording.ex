defmodule Alternera.Testing.Simulator.Recording do
  @moduledoc """
  Makes a simulation's kept copy of a recorded window
  (`Testing.SimulationExchange`): what a run plays when the recordings
  themselves go, until it is as old as they were (`expire/2`).

  `copy/4` sets the window on the simulation and starts the copy in a task of
  the simulator's. The task reads the tenant's exchanges of the window in the
  order of their time, a page at a time, and keeps of each what a run needs:
  the request as the client sent it (`Proxy.OriginalRequest`), the answer,
  and what ties it to its flow. The flows are then put together in the
  database (`Simulator.Kept.link/1`). The simulation's `recording` says how
  far it has come, and `subscribe/1` tells a page.

  What a run cannot use is kept with the reason, never left out silently:

    * a request body the recording kept only in part (`"cut"`), or not at
      all (`"lost"`): the request cannot be sent;
    * a request with values removed by stored redaction (`"redacted"`, the
      fields in `redacted`): it is sent only by a row whose pipeline writes
      them;
    * an upgrade to a WebSocket (`"websocket"`): a run sends requests;
    * an answer that is missing, cut or lost: the call cannot be answered
      from the recording.

  Exchanges a simulation run made are never copied. One copy goes at a time in
  a tenant, and none of a simulation while it runs.

  ## How much, and for how long

  A tenant's copies together take at most its limit
  (`StorageLimits.max_bytes(tenant_id, :simulation_copies)`). The copy that
  would pass it fails and keeps nothing; the ones there are stay. A copy goes
  when the recordings of its window do: `expire/2`, from the data cleanup,
  deletes the ones whose window ended before the oldest partition of HTTP
  exchanges the tenant's retention keeps.
  """

  require Ash.Query
  require Logger

  alias Alternera.DataRedactor
  alias Alternera.HeaderUtils
  alias Alternera.Partition.UUIDv7
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Proxy.OriginalRequest
  alias Alternera.Proxy.RecordedBody
  alias Alternera.StorageLimits
  alias Alternera.SystemActor
  alias Alternera.TenantFeatures
  alias Alternera.Testing.Simulation
  alias Alternera.Testing.Simulator.Kept
  alias Alternera.Testing.Simulator.Limits
  alias Alternera.Testing.Simulator.Registry, as: Runs
  alias Alternera.Testing.Simulator.Supervisor, as: Processes

  @page 500
  @progress_every 10
  # The most body bytes one insert carries.
  @batch_bytes 33_554_432

  @select [
    :id,
    :tenant_id,
    :method,
    :url,
    :request_headers,
    :request_text_body,
    :request_binary_body,
    :request_body_file_path,
    :request_body_size,
    :request_storage_type,
    :request_is_truncated,
    :request_body_decompressed,
    :original_request,
    :parent_exchange_id,
    :trace_id,
    :requested_at,
    :status_code,
    :response_headers,
    :response_text_body,
    :response_binary_body,
    :response_body_file_path,
    :response_body_size,
    :response_storage_type,
    :response_is_truncated,
    :response_body_decompressed,
    :response_time_us,
    :direction
  ]

  @doc """
  Sets `simulation`'s window to `from`..`to` and starts copying it, as
  `actor`. `{:error, messages}` says, in words, what keeps it from starting.
  """
  @spec copy(Simulation.t(), DateTime.t(), DateTime.t(), term()) ::
          {:ok, Simulation.t()} | {:error, [String.t()]}
  def copy(%Simulation{} = simulation, %DateTime{} = from, %DateTime{} = to, actor) do
    with :ok <- allowed(simulation, actor),
         :ok <- window(from, to),
         :ok <- free(simulation),
         {:ok, simulation} <-
           mark(simulation, from, to, %{"status" => "copying", "node" => to_string(node())}) do
      case Task.Supervisor.start_child(Processes.tasks(), fn -> run(simulation) end) do
        {:ok, _pid} ->
          {:ok, simulation}

        {:error, reason} ->
          Logger.error(
            "[Simulator] the copy of #{simulation.id} did not start: #{inspect(reason)}"
          )

          failed(simulation, "The copy could not be started.")
          {:error, ["The copy could not be started. The error log says why."]}
      end
    end
  end

  @doc "Takes the window and its kept copy off `simulation`, as `actor`."
  @spec clear(Simulation.t(), term()) :: {:ok, Simulation.t()} | {:error, [String.t()]}
  def clear(%Simulation{} = simulation, actor) do
    with :ok <- allowed(simulation, actor),
         :ok <- free(simulation) do
      Kept.delete(simulation.id)
      mark(simulation, nil, nil, %{})
    end
  end

  @doc "Whether the simulation has a window whose copy is ready to be played."
  @spec ready?(Simulation.t()) :: boolean()
  def ready?(%Simulation{recording: %{"status" => "ready"}, recorded_from: %DateTime{}}), do: true
  def ready?(%Simulation{}), do: false

  @doc "Whether a copy of the simulation is being made."
  @spec copying?(Simulation.t()) :: boolean()
  def copying?(%Simulation{recording: %{"status" => "copying"}}), do: true
  def copying?(%Simulation{}), do: false

  @doc "The length of the simulation's window in microseconds, 0 without one."
  @spec window_us(Simulation.t()) :: non_neg_integer()
  def window_us(%Simulation{recorded_from: %DateTime{} = from, recorded_to: %DateTime{} = to}),
    do: max(DateTime.diff(to, from, :microsecond), 0)

  def window_us(%Simulation{}), do: 0

  @doc "Subscribes to `{:simulation_recording, simulation_id, recording}`, sent as a copy goes."
  @spec subscribe(String.t()) :: :ok | {:error, term()}
  def subscribe(simulation_id),
    do: Phoenix.PubSub.subscribe(Alternera.PubSub, topic(simulation_id))

  defp topic(simulation_id), do: "simulation_recording:#{simulation_id}"

  @doc """
  Deletes the kept copies of the tenant's windows that ended before `cutoff`,
  but for one that a run is playing, and says so on their simulations. Returns
  how many.
  """
  @spec expire(String.t(), DateTime.t()) :: non_neg_integer()
  def expire(tenant_id, %DateTime{} = cutoff) do
    Simulation
    |> Ash.Query.filter(recorded_to < ^cutoff)
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, simulations} ->
        expired = Enum.filter(simulations, &(ready?(&1) and not Runs.going?(&1.id)))

        Enum.each(expired, fn simulation ->
          Kept.delete(simulation.id)
          failed(simulation, "The window is older than the tenant keeps recorded traffic.")
        end)

        length(expired)

      {:error, error} ->
        Logger.error(
          "[Simulator] the old windows of tenant #{tenant_id} were not read: #{inspect(error)}"
        )

        0
    end
  end

  @doc """
  Marks the copies whose task is gone as failed: their node stopped. Called
  every minute, with the runs' sweep (`Simulator.sweep_interrupted/0`).
  """
  @spec sweep_interrupted() :: :ok
  def sweep_interrupted do
    import Ecto.Query, only: [from: 2]

    alive = MapSet.new(Runs.nodes(), &to_string/1)

    copying =
      Alternera.Repo.all(
        from(s in "simulations",
          where: fragment("?->>'status' = 'copying'", s.recording),
          select: {type(s.id, Ecto.UUID), type(s.tenant_id, Ecto.UUID), s.recording}
        )
      )

    for {id, tenant_id, %{"node" => copier}} <- copying, gone?(id, copier, alive) do
      case Ash.get(Simulation, id, actor: SystemActor.new(), tenant: tenant_id) do
        {:ok, simulation} ->
          Kept.delete(id)
          failed(simulation, "The node that copied it stopped. Copy the window again.")

        {:error, error} ->
          Logger.error("[Simulator] the copy of #{id} was not checked: #{inspect(error)}")
      end
    end

    :ok
  end

  defp gone?(id, copier, alive) do
    if copier == to_string(node()),
      do: Registry.lookup(Processes.names(), {:copy, id}) == [],
      else: not MapSet.member?(alive, copier)
  end

  # -- before it starts --------------------------------------------------------

  defp allowed(simulation, actor) do
    cond do
      # A copy belongs to the node that makes it, and the sweep looks for it
      # among the proxy nodes.
      Alternera.NodeRole.load?() ->
        {:error, ["This node only sends simulated requests. Copy the window on a proxy node."]}

      TenantFeatures.off?(simulation.tenant_id, :simulator) ->
        {:error, ["The simulator is turned off for this tenant."]}

      not Ash.can?({simulation, :update}, actor, tenant: simulation.tenant_id) ->
        {:error, ["You may not change simulations in this tenant."]}

      true ->
        :ok
    end
  end

  defp window(from, to) do
    seconds = DateTime.diff(to, from, :second)

    cond do
      DateTime.compare(to, from) != :gt ->
        {:error, ["The window must end after it starts."]}

      seconds > Simulation.max_duration_s() ->
        {:error, ["The window can be 24 hours at most."]}

      DateTime.compare(to, DateTime.utc_now()) == :gt ->
        {:error, ["The window must have ended: it cannot reach into the future."]}

      true ->
        :ok
    end
  end

  defp free(simulation) do
    cond do
      Runs.going?(simulation.id) ->
        {:error, ["The simulation is running. Stop it before changing its window."]}

      copying?(simulation) ->
        {:error, ["Its window is being copied already."]}

      # Two at once would each find the room the other is about to take.
      another_copying?(simulation) ->
        {:error, ["Another simulation's window is being copied. Try again when it is done."]}

      true ->
        :ok
    end
  end

  defp another_copying?(simulation) do
    Simulation
    |> Ash.Query.filter(id != ^simulation.id and fragment("?->>'status' = 'copying'", recording))
    |> Ash.exists?(actor: SystemActor.new(), tenant: simulation.tenant_id)
  end

  # -- the copy ----------------------------------------------------------------

  # The name says the copy is going on this node (`sweep_interrupted/0`), and
  # keeps a second one of the same simulation from starting beside it.
  defp run(simulation) do
    case Registry.register(Processes.names(), {:copy, simulation.id}, nil) do
      {:ok, _pid} -> copy_window(simulation)
      {:error, {:already_registered, _pid}} -> :ok
    end
  end

  defp copy_window(simulation) do
    Kept.delete(simulation.id)
    headers = %{sequence: lower(simulation.sequence_header), correlation: correlation(simulation)}

    case pages(simulation, headers, nil, %{count: 0, bytes: 0, room: room(simulation)}, 0) do
      {:ok, %{bytes: bytes}} ->
        Kept.link(simulation.id)
        counts = Kept.counts(simulation.id)
        done(simulation, Map.merge(counts, %{"status" => "ready", "bytes" => bytes}))

      {:error, message} ->
        Kept.delete(simulation.id)
        failed(simulation, message)
    end
  rescue
    error ->
      Logger.error(
        "[Simulator] the copy of #{simulation.id} failed: " <>
          Exception.format(:error, error, __STACKTRACE__)
      )

      Kept.delete(simulation.id)
      failed(simulation, "The copy failed. The error log says why.")
  end

  # The bytes this copy may take, nil for no limit. Its own old rows are
  # deleted by now, and its `recording` says nothing of them.
  defp room(%{tenant_id: tenant_id}) do
    case StorageLimits.max_bytes(tenant_id, :simulation_copies) do
      0 -> nil
      limit -> max(limit - Kept.tenant_bytes(tenant_id), 0)
    end
  end

  defp pages(simulation, headers, cursor, kept, page_number) do
    case page(simulation, cursor) do
      {:ok, []} ->
        {:ok, kept}

      {:ok, exchanges} ->
        {count, bytes} = insert(exchanges, simulation, headers)
        kept = %{kept | count: kept.count + count, bytes: kept.bytes + bytes}

        cond do
          # nil is above any number.
          kept.bytes > kept.room ->
            {:error,
             "The tenant's simulations may keep " <>
               "#{StorageLimits.said(StorageLimits.max_bytes(simulation.tenant_id, :simulation_copies))} of " <>
               "recorded traffic in all, and this window does not fit. Choose a shorter one, " <>
               "or remove another simulation's window."}

          kept.count > Limits.max_kept_exchanges() ->
            {:error,
             "The window holds more than #{Limits.max_kept_exchanges()} exchanges. Choose a shorter one."}

          length(exchanges) < @page ->
            {:ok, kept}

          true ->
            if rem(page_number, @progress_every) == 0,
              do: progress(simulation, Map.put(simulation.recording, "copied", kept.count))

            pages(simulation, headers, List.last(exchanges).id, kept, page_number + 1)
        end

      {:error, error} ->
        Logger.error("[Simulator] the window of #{simulation.id} was not read: #{inspect(error)}")
        {:error, "The recorded traffic could not be read. The error log says why."}
    end
  end

  # A page's rows are made and inserted a batch at a time, so that the
  # bodies of a batch, not of the page, are in memory together.
  defp insert(exchanges, simulation, headers) do
    {batch, _bytes, count, total} =
      Enum.reduce(exchanges, {[], 0, 0, 0}, fn exchange, {batch, bytes, count, total} ->
        case row(exchange, simulation, headers) do
          [] ->
            {batch, bytes, count, total}

          [row] ->
            bytes = bytes + body_bytes(row)
            total = total + Kept.bytes([row])

            if bytes >= @batch_bytes do
              Kept.insert(Enum.reverse([row | batch]))
              {[], 0, count + 1, total}
            else
              {[row | batch], bytes, count + 1, total}
            end
        end
      end)

    Kept.insert(Enum.reverse(batch))
    {count, total}
  end

  defp body_bytes(row),
    do: byte_size(row.request_body || <<>>) + byte_size(row.response_body || <<>>)

  # By id, which is in the order of time and what the exchanges are stored by.
  defp page(simulation, cursor) do
    from = cursor || UUIDv7.from_datetime(simulation.recorded_from)
    to = UUIDv7.from_datetime(simulation.recorded_to)

    query =
      HttpExchange
      |> Ash.Query.filter(id < ^to and is_nil(simulation_run_id) and method != "CONNECT")
      |> Ash.Query.select(@select)
      |> Ash.Query.sort(id: :asc)
      |> Ash.Query.limit(@page)

    query =
      if cursor,
        do: Ash.Query.filter(query, id > ^from),
        else: Ash.Query.filter(query, id >= ^from)

    Ash.read(query, actor: SystemActor.new(), tenant: simulation.tenant_id)
  end

  # -- one exchange ------------------------------------------------------------

  @doc false
  def row(exchange, simulation, headers) do
    head = OriginalRequest.head_of_exchange(exchange)
    url = to_string(head.url)

    case URI.new(url) do
      {:ok, %URI{host: host} = uri} when is_binary(host) and host != "" ->
        request_headers = stringified(head.headers)
        {request_body, request_problem} = request(exchange, request_headers, url)
        {response_body, response_problem} = response(exchange)
        redacted = redacted(request_headers, uri, request_body)

        [
          %{
            id: Uniq.UUID.uuid7(),
            tenant_id: simulation.tenant_id,
            simulation_id: simulation.id,
            exchange_id: exchange.id,
            # A candidate until `Kept.link/1`: nothing of ours made it.
            client: is_nil(exchange.parent_exchange_id),
            by_pipeline: not is_nil(exchange.parent_exchange_id),
            trace_id: flow(exchange, request_headers, headers.correlation),
            offset_us:
              DateTime.diff(exchange.requested_at, simulation.recorded_from, :microsecond),
            position: position(request_headers, headers.sequence),
            ordinal: 1,
            direction: exchange.direction || :forward,
            method: head.method |> to_string() |> String.upcase(),
            url: url,
            host: String.downcase(host),
            path: uri.path || "/",
            request_headers: request_headers,
            request_body: request_body,
            request_problem: request_problem || (redacted != [] && "redacted") || nil,
            redacted: redacted,
            status_code: exchange.status_code,
            response_headers: stringified(exchange.response_headers),
            response_body: response_body,
            response_problem: response_problem,
            response_time_us: exchange.response_time_us
          }
        ]

      _no_host ->
        []
    end
  end

  # The value another system tied the request and its calls together with,
  # as an id of its own, else the recorded trace.
  defp flow(exchange, request_headers, correlation) do
    case Enum.find_value(correlation, &header(request_headers, &1)) do
      nil -> exchange.trace_id || exchange.id
      value -> value_id(value)
    end
  end

  defp value_id(value) do
    <<a::48, _::4, b::12, _::2, c::62>> = binary_part(:crypto.hash(:sha256, value), 0, 16)
    Ecto.UUID.load!(<<a::48, 8::4, b::12, 2::2, c::62>>)
  end

  defp position(_request_headers, nil), do: nil

  defp position(request_headers, sequence) do
    case header(request_headers, sequence) do
      nil -> nil
      value -> value |> HeaderUtils.trim() |> String.slice(0, 200)
    end
  end

  defp header(headers, lower) do
    Enum.find_value(headers, fn {name, value} ->
      if HeaderUtils.lower?(name, lower), do: first_value(value)
    end)
  end

  # A header sent more than once is kept as a list: its first value.
  defp first_value([value | _more]), do: first_value(value)
  defp first_value(value) when is_binary(value) and value != "", do: value
  defp first_value(_none), do: nil

  defp request(exchange, headers, _url) do
    if exchange.status_code == 101 or header(headers, "upgrade") != nil do
      {nil, "websocket"}
    else
      case body(exchange, :request) do
        {:ok, body} -> {body, nil}
        {:error, problem} -> {nil, problem}
      end
    end
  end

  defp response(%{status_code: nil}), do: {nil, "none"}

  defp response(exchange) do
    case body(exchange, :response) do
      {:ok, body} -> {body, nil}
      {:error, problem} -> {nil, problem}
    end
  end

  # A body the recording says is over the limit is not read to find that out.
  defp body(exchange, side) do
    size =
      Map.get(exchange, if(side == :request, do: :request_body_size, else: :response_body_size))

    if is_integer(size) and size > Limits.max_kept_body_bytes(),
      do: {:error, "cut"},
      else: read_body(exchange, side)
  end

  defp read_body(exchange, side) do
    case RecordedBody.read(exchange, side) do
      {:ok, ""} ->
        {:ok, nil}

      {:ok, body} ->
        if byte_size(body) > Limits.max_kept_body_bytes(), do: {:error, "cut"}, else: {:ok, body}

      {:error, :truncated} ->
        {:error, "cut"}

      {:error, _lost} ->
        {:error, "lost"}
    end
  end

  # The fields stored redaction took the value of. A body is looked at as
  # text: the redactor writes its mark in the place of a value.
  defp redacted(headers, uri, body) do
    in_headers =
      for {name, value} <- headers, DataRedactor.redacted?(value), do: "header " <> name

    in_body =
      if is_binary(body) and String.contains?(body, DataRedactor.redacted_value()),
        do: ["body"],
        else: []

    Enum.uniq(in_headers ++ redacted_query(uri.query || "") ++ in_body)
  end

  defp redacted_query(query) do
    for {name, value} <- URI.query_decoder(query),
        DataRedactor.redacted?(value),
        do: "query " <> name
  rescue
    # A query that cannot be decoded has nothing the redactor names.
    ArgumentError -> []
  end

  defp stringified(nil), do: %{}

  defp stringified(headers) when is_map(headers) do
    Map.new(headers, fn {name, value} -> {to_string(name), header_value(value)} end)
  end

  defp header_value(values) when is_list(values), do: Enum.map(values, &to_string/1)
  defp header_value(value), do: to_string(value)

  defp correlation(simulation),
    do:
      simulation.correlation_headers
      |> List.wrap()
      |> Enum.map(&lower/1)
      |> Enum.reject(&is_nil/1)

  defp lower(nil), do: nil

  defp lower(name) do
    case name |> to_string() |> String.trim() do
      "" -> nil
      name -> HeaderUtils.entering_name(name)
    end
  end

  # -- what the simulation says ------------------------------------------------

  defp mark(simulation, from, to, recording) do
    attrs = %{recorded_from: from, recorded_to: to, recording: recording}

    # A window's calls are answered from it unless mocks were chosen for the
    # rest: the first copy says so.
    attrs =
      cond do
        recording["status"] == "copying" and is_nil(simulation.recorded_from) and
            simulation.rest_mock_ids == [] ->
          Map.put(attrs, :rest_answer, "recorded")

        # Without a window there is no recording to answer from.
        is_nil(from) and simulation.rest_answer == "recorded" ->
          Map.put(attrs, :rest_answer, "mock")

        true ->
          attrs
      end

    case Simulation.record_window(simulation, attrs,
           actor: SystemActor.new(),
           tenant: simulation.tenant_id
         ) do
      {:ok, simulation} ->
        announce(simulation)
        {:ok, simulation}

      {:error, error} ->
        Logger.error(
          "[Simulator] the window of #{simulation.id} was not saved: #{inspect(error)}"
        )

        {:error, ["The window could not be saved."]}
    end
  end

  defp done(simulation, recording) do
    with {:error, _said} <-
           mark(fresh(simulation), simulation.recorded_from, simulation.recorded_to, recording),
         do: :ok
  end

  defp failed(simulation, message) do
    done(simulation, %{"status" => "failed", "error" => message})
  end

  # Told, not saved: a copy of a large window would write the row thousands
  # of times.
  defp progress(simulation, recording) do
    Phoenix.PubSub.broadcast(
      Alternera.PubSub,
      topic(simulation.id),
      {:simulation_recording, simulation.id, recording}
    )
  end

  defp announce(simulation), do: progress(simulation, simulation.recording)

  # The row as it is now: its rows and rules may have been saved meanwhile.
  defp fresh(simulation) do
    case Ash.get(Simulation, simulation.id,
           actor: SystemActor.new(),
           tenant: simulation.tenant_id
         ) do
      {:ok, current} ->
        current

      {:error, error} ->
        Logger.warning(
          "[Simulator] simulation #{simulation.id} was not read again: #{inspect(error)}"
        )

        simulation
    end
  end
end
