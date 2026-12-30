defmodule Alternera.Testing.Simulator.Loader do
  @moduledoc """
  Reads a run's kept copy of the recorded window (`Simulator.Kept`) a bounded
  stretch ahead of the clock, and hands its sender the requests to send with
  the times they are due.

  The window is never loaded whole. The loader reads the clients' requests
  in the order of their time, a page at a time, and goes no further than
  the lookahead (`Simulator.Limits.lookahead/0`): the requests due within
  the next minute of the run, at most 1,000 of them, each copy a Volume makes
  counted, and 256 MiB of request bodies in one delivery. The sender asks for more when it
  runs low (`more/1`) and gets `{:loaded, loader, items, done?}`.

  ## The times

  A request recorded `offset` into the window is due `offset` divided by the
  playback speed into the run, and a window's length later for each pass of
  the repeat. A send row's Volume sends each of its requests that many
  times, spread evenly over the time until the next recorded request (the
  window's end for the last one). A Volume with a fraction is added up over
  the row's requests: at 3.5 every request goes three times and every other
  one a fourth time, at 0.5 every other request goes once. The first send
  row whose host and conditions match a request decides; the rest is for
  the requests none matches.

  ## The answers

  The recorded answers of a request's flow are on every node
  (`Simulator.Answers`) before the request is handed over, so nothing is
  sent whose answers are not there, and they are dropped once the last copy
  has had its time to be answered. A request that cannot be sent as it is
  (`Testing.SimulationExchange`'s `request_problem`) is left out and
  counted; one with redacted values goes when its row has a pipeline, which
  is to write them.

  The process belongs to its sender and ends with it.
  """

  use GenServer

  require Logger

  alias Alternera.HostPattern
  alias Alternera.Matching
  alias Alternera.Testing.Simulator.Answers
  alias Alternera.Testing.Simulator.Counts
  alias Alternera.Testing.Simulator.Kept
  alias Alternera.Testing.Simulator.Limits
  alias Alternera.Testing.Simulator.Registry, as: Runs

  @page 500
  # How long after its last copy is due a flow's answers are kept: a call may
  # be held back at a host's highest rate that long (`Proxy.Simulated`).
  @answer_slack_ms 30_000
  @sweep_ms 10_000

  @rest "rest"

  @doc "The id the requests no send row matches go by in a run's result."
  @spec rest() :: String.t()
  def rest, do: @rest

  @doc """
  Starts the loader of one share. `start_us` is the sender's zero on the
  monotonic clock, in microseconds.
  """
  @spec start_link(%{
          plan: map(),
          share: {non_neg_integer(), pos_integer()},
          sender: pid(),
          start_us: integer()
        }) :: GenServer.on_start()
  def start_link(arg), do: GenServer.start_link(__MODULE__, arg)

  @doc "Asks for the next requests. They come as `{:loaded, loader, items, done?}`."
  @spec more(pid()) :: :ok
  def more(pid), do: GenServer.cast(pid, :more)

  @doc """
  The send rows of a simulation that name recorded requests, ready to ask
  (`row_of/3`): `rows` as stored, `compiled` the prepared pipelines by id.
  """
  @spec compile([map()], map()) :: [map()]
  def compile(rows, compiled) do
    for row <- rows, row["kind"] == "recorded" do
      {:ok, host} = HostPattern.parse(row["host_pattern"])

      %{
        id: row["id"],
        host: host,
        conditions: Matching.conditions(row["conditions"]),
        volume: row["volume"] * 1.0,
        compiled: compiled[row["pipeline_id"]]
      }
    end
  end

  @doc "The send row a recorded request falls under, or `rest`."
  @spec row_of([map()], map(), map(), map()) :: map()
  def row_of(rows, rest, recorded, variables \\ %{}) do
    request = matched(recorded)
    host = HostPattern.normalize(request.host)

    Enum.find(rows, rest, fn row ->
      HostPattern.match?(row.host, host) and holds?(row, request, variables)
    end)
  end

  defp holds?(row, request, variables) do
    Matching.all?(row.conditions, request, variables: variables)
  rescue
    error ->
      Logger.error(
        "[Simulator] send row #{row.id} matches nothing, its conditions could not be read: " <>
          inspect(error)
      )

      false
  end

  @doc "A kept request as the matcher reads a request."
  @spec matched(map()) :: map()
  def matched(recorded) do
    uri = URI.parse(recorded.url)
    query = uri.query || ""

    %{
      method: recorded.method,
      url: recorded.url,
      host: recorded.host,
      path: recorded.path,
      scheme: uri.scheme,
      port: uri.port,
      query_string: query,
      query_params: query_params(query),
      headers: lower_headers(Map.get(recorded, :request_headers) || %{}),
      body: <<>>,
      client_ip: "127.0.0.1"
    }
  end

  defp query_params(query) do
    query
    |> String.split("&", trim: true)
    |> Map.new(fn pair ->
      case String.split(pair, "=", parts: 2) do
        [name, value] -> {name, value}
        [name] -> {name, ""}
      end
    end)
  end

  defp lower_headers(headers) do
    Map.new(headers, fn {name, value} ->
      {Alternera.HeaderUtils.entering_name(name), first(value)}
    end)
  end

  defp first([value | _]), do: value
  defp first(value), do: value

  # -- the process -------------------------------------------------------------

  @impl true
  def init(%{plan: plan, share: share, sender: sender, start_us: start_us}) do
    recorded = plan.recorded
    Process.send_after(self(), :sweep, @sweep_ms)

    {:ok,
     %{
       run_id: plan.run_id,
       simulation_id: plan.simulation_id,
       sender: sender,
       start_us: start_us,
       share: share,
       rows: recorded.rows,
       rest: recorded.rest,
       variables: recorded.variables,
       window_us: recorded.window_us,
       speed: recorded.speed,
       repeat: recorded.repeat,
       pass: 0,
       cursor: nil,
       buffer: [],
       # The request whose copies did not all fit in the last delivery.
       part: nil,
       exhausted?: false,
       done?: false,
       wanted?: false,
       timer: nil,
       # Each row's Volume added up over its requests, and how many went.
       volumes: %{},
       number: 0
     }}
  end

  @impl true
  def handle_cast(:more, state), do: {:noreply, deliver(%{state | wanted?: true})}

  @impl true
  def handle_info(:horizon, state), do: {:noreply, deliver(%{state | timer: nil})}

  def handle_info(:sweep, state) do
    Answers.sweep(state.run_id, System.monotonic_time(:millisecond))
    Process.send_after(self(), :sweep, @sweep_ms)
    {:noreply, state}
  end

  # -- handing over ------------------------------------------------------------

  defp deliver(%{wanted?: false} = state), do: state

  defp deliver(%{done?: true} = state) do
    send(state.sender, {:loaded, self(), [], true})
    %{state | wanted?: false}
  end

  defp deliver(state) do
    lookahead = Limits.lookahead()
    horizon = now_us() - state.start_us + lookahead.ms * 1000
    limits = %{horizon: horizon, requests: lookahead.requests, bytes: lookahead.bytes}
    {taken, state} = take(state, limits, [], 0, 0)

    cond do
      taken != [] ->
        hand_over(state, Enum.reverse(taken))

      state.done? ->
        deliver(state)

      true ->
        wait_for_horizon(state, horizon)
    end
  end

  # The next request lies beyond the lookahead: it is read when the clock
  # has come close enough.
  defp wait_for_horizon(%{buffer: [next | _]} = state, horizon) do
    if state.timer, do: Process.cancel_timer(state.timer)
    ms = max(ceil((due(state, next.offset_us, state.pass) - horizon) / 1000), 1)
    %{state | timer: Process.send_after(self(), :horizon, ms)}
  end

  # The copies left of a request, before anything after it.
  defp take(%{part: %{} = part} = state, limits, taken, count, bytes) do
    room = limits.requests - count

    if room <= 0 or bytes > limits.bytes do
      {taken, state}
    else
      copies = min(part.copies - part.from, room)
      piece = Map.put(part, :upto, part.from + copies)
      left = if piece.upto < part.copies, do: %{part | from: piece.upto}
      size = if part.from == 0, do: size(part.request), else: 0
      take(%{state | part: left}, limits, [piece | taken], count + copies, bytes + size)
    end
  end

  defp take(state, limits, taken, count, bytes) do
    state = fill(state)

    case state.buffer do
      [] ->
        next_pass(state, limits, taken, count, bytes)

      [request | rest] ->
        if due(state, request.offset_us, state.pass) > limits.horizon or
             count >= limits.requests or bytes > limits.bytes do
          {taken, state}
        else
          until =
            case rest do
              [next | _] -> next.offset_us
              [] -> max(state.window_us, request.offset_us)
            end

          row = row_of(state.rows, state.rest, request, state.variables)
          {copies, state} = copies(state, row)

          part =
            if copies > 0,
              do: %{
                request: request,
                row: row,
                pass: state.pass,
                until: until,
                copies: copies,
                from: 0
              }

          # One the Volume leaves out was read all the same.
          count = if part, do: count, else: count + 1
          take(%{state | buffer: rest, part: part}, limits, taken, count, bytes)
        end
    end
  end

  defp next_pass(%{pass: pass, repeat: repeat} = state, limits, taken, count, bytes)
       when pass + 1 < repeat do
    take(
      %{state | pass: pass + 1, cursor: nil, exhausted?: false},
      limits,
      taken,
      count,
      bytes
    )
  end

  defp next_pass(state, _limits, taken, _count, _bytes), do: {taken, %{state | done?: true}}

  # Two in the buffer, where there are two: a request's copies are spread
  # until the next one.
  defp fill(%{exhausted?: false, buffer: buffer} = state) when length(buffer) < 2 do
    page = Kept.clients(state.simulation_id, state.cursor, @page)

    cursor =
      case List.last(page) do
        nil -> state.cursor
        last -> {last.offset_us, last.id}
      end

    %{state | buffer: buffer ++ page, cursor: cursor, exhausted?: length(page) < @page}
  end

  defp fill(state), do: state

  defp size(request), do: request.body_bytes + 1_000

  # A page carries the small bodies; a large one is read here, when its
  # request is about to go.
  defp body(%{request_body: nil, body_bytes: bytes, id: id}) when bytes > 0,
    do: Kept.request_body(id)

  defp body(request), do: request.request_body

  defp hand_over(state, taken) do
    {items, flows, state} = Enum.reduce(taken, {[], [], state}, &scheduled/2)
    items = Enum.reverse(items)

    case put_answers(state, flows) do
      :ok ->
        send(state.sender, {:loaded, self(), items, false})

      {:error, message} ->
        Logger.error("[Simulator] run #{state.run_id}: #{message}")

        for {row_id, items} <- Enum.group_by(items, & &1.row_id) do
          count(state, row_id, [
            {:not_sent, length(items)},
            {{:problem, "The recorded answers could not be put on every node."}, length(items)}
          ])
        end

        send(state.sender, {:loaded, self(), [], false})
    end

    %{state | wanted?: false}
  end

  # The copies of one recorded request, or the piece of them this delivery
  # has room for, that fall in this share.
  defp scheduled(piece, {items, flows, state}) do
    %{request: request, row: row, pass: pass, until: until, copies: copies} = piece
    # Every share reads the whole window, and the first one counts what none
    # of them sends.
    if problem = problem(request, row) do
      left_out = piece.upto - piece.from

      if elem(state.share, 0) == 0,
        do: count(state, row.id, [{:left_out, left_out}, {{:problem, problem}, left_out}])

      {items, flows, state}
    else
      {index, shares} = state.share
      gap = max(until - request.offset_us, 0) / copies
      body = body(request)
      headers = header_list(request.request_headers)

      mine =
        for copy <- piece.from..(piece.upto - 1), rem(state.number + copy, shares) == index do
          %{
            at: round(due(state, request.offset_us + copy * gap, pass)),
            # The sender has the row's pipeline (`Sender`): a message would
            # copy it once for each item.
            row_id: row.id,
            direction: request.direction,
            source: request.id,
            # Its place among the copies, for the requests that depend on
            # each other (`Simulator.Links`).
            copy: "#{pass}.#{copy}",
            request: %{
              method: request.method,
              url: request.url,
              headers: headers,
              body: body
            }
          }
        end

      state = if piece.upto == copies, do: %{state | number: state.number + copies}, else: state

      if mine == [] do
        {items, flows, state}
      else
        planned(state, row.id, request, length(mine))
        last = mine |> List.last() |> Map.fetch!(:at)
        {Enum.reverse(mine) ++ items, [{request.id, last} | flows], state}
      end
    end
  end

  # A Volume's whole part goes with every request, its fraction when it has
  # added up to one.
  defp copies(state, row) do
    before = Map.get(state.volumes, row.id, 0.0)
    total = before + row.volume
    # Rounded, so that ten times 0.1 is one.
    copies = floor(Float.round(total, 6)) - floor(Float.round(before, 6))
    {copies, %{state | volumes: Map.put(state.volumes, row.id, total)}}
  end

  defp problem(%{request_problem: nil}, _row), do: nil
  defp problem(%{request_problem: "redacted"}, %{compiled: %{}}), do: nil

  defp problem(%{request_problem: "redacted"}, _row),
    do: "Left out: values were removed when it was recorded, and no pipeline writes them."

  defp problem(%{request_problem: "cut"}, _row),
    do: "Left out: only the start of its body was recorded."

  defp problem(%{request_problem: "websocket"}, _row),
    do: "Left out: it opened a WebSocket."

  defp problem(_lost, _row), do: "Left out: its body was not recorded."

  defp header_list(headers) do
    Enum.flat_map(headers, fn
      {name, values} when is_list(values) -> Enum.map(values, &{name, &1})
      {name, value} -> [{name, value}]
    end)
  end

  defp put_answers(_state, []), do: :ok

  defp put_answers(state, flows) do
    timeout = Limits.request_timeout_ms() + @answer_slack_ms
    start_ms = div(state.start_us, 1000)
    until = Map.new(flows, fn {id, last_us} -> {id, start_ms + div(last_us, 1000) + timeout} end)

    state.simulation_id
    |> Kept.answers(Map.keys(until))
    |> Enum.group_by(& &1.root_id)
    |> Enum.flat_map(fn {root_id, rows} ->
      Answers.entries(state.run_id, rows, Map.fetch!(until, root_id))
    end)
    |> Answers.put()
  end

  # What the row was to send, and how long its requests took when they were
  # recorded, for the run's result.
  defp planned(state, row_id, request, copies) do
    times =
      case request.response_time_us do
        us when is_integer(us) and us > 0 -> [{{:recorded_us, Counts.bucket(us)}, copies}]
        _none -> []
      end

    count(state, row_id, [{:planned, copies} | times])
  end

  defp count(state, row_id, fields) do
    with %{} = head <- Runs.part(state.run_id, :head),
         do: Counts.add(state.run_id, Runs.second(head), :sent, row_id, fields)
  end

  # When a request `offset_us` into the window is due in pass `pass`, in
  # microseconds from the run's start.
  defp due(state, offset_us, pass), do: (pass * state.window_us + offset_us) / state.speed

  defp now_us, do: System.monotonic_time(:microsecond)
end
