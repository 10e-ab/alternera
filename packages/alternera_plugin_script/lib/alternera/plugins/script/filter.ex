defmodule Alternera.Plugins.Script.Filter do
  @moduledoc """
  A Stream script's body filter (`Plugin.BodyFilter`): `Plugins.Script`'s
  `call/3` answers `{:stream, [], {Filter, state}, []}` for a record script
  (`each`) on its own whole body, and the proxy feeds it the body as it
  arrives.

  `JsonArrayStream` hands over each element as it completes; a record
  worker (`Sandbox.start_records/4`), started at the first element, maps
  them a batch per piece. A body that is no array may be XML, whose root's
  child elements are the records (`XmlRecordStream`). One that is neither
  is told apart before anything is sent and goes on as it came, without a
  worker: the finish skips the step (`each_not_an_array`, `not_json`), as
  the held path does. With a `stream` line's `from` the array is inside
  the body: `JsonPathSeek` finds its `[` (mode `:seek`), every byte before
  it goes on as it came, the array is scanned from there with what follows
  it passed on too, and a body without it goes on whole and skips the step
  (`records_not_found`; no XML then). A script with `head` holds the bytes
  before the array instead: at the `[` the worker starts with them
  decoded, its setup calls `head`, and what that returned goes out in
  their place. One with `tail` holds the bytes after the `]` to the end of
  the body, and the worker's `tail` gets them with the counts there. Both
  are bounded as an element is. The step's time left bounds each batch;
  the tenant's read timeout bounds the whole stream.

  A record that fails, or a body that stops being the array or document
  the records come from, fails the step with a type (`typed/1`): the codec
  cuts the body off where it is and records the step failed. `abort/2`
  stops the worker when the stream ends before its finish, so it does not
  live on to its idle timeout.
  """

  @behaviour Alternera.Plugin.BodyFilter

  alias Alternera.Plugin.JsonArrayStream
  alias Alternera.Plugin.JsonPath
  alias Alternera.Plugin.Provisional.Reads, as: ProxyReads
  alias Alternera.Plugins.Script.JsonPathSeek
  alias Alternera.Plugins.Script.Lua
  alias Alternera.Plugins.Script.MemoryLimit
  alias Alternera.Plugins.Script.Sandbox
  alias Alternera.Plugins.Script.XmlRecordStream

  @doc """
  The filter's state for a prepared record step, `env` its script's
  environment (`Plugins.Script`), in the step's `context`, which gives
  each batch's time and the whole stream's.
  """
  @spec new(map(), map(), map()) :: map()
  def new(opts, env, context) do
    hooks = Map.get(opts, :hooks, [])

    env =
      env
      |> Map.put(:records, true)
      |> Map.put(:hooks, hooks)
      |> Map.put(:records_at, Map.get(opts, :records_at, []))
      |> Map.put(:omit, Map.get(opts, :omit))

    {mode, scan} =
      case Map.get(opts, :records_at, []) do
        [] -> {:scan, JsonArrayStream.new()}
        path -> {:seek, JsonPathSeek.new(path)}
      end

    %{
      opts: opts,
      env: env,
      limits:
        [
          memory_limit: Map.get(opts, :memory_limit),
          starting_heap_kib: Map.get(opts, :starting_heap_kib)
        ] ++ stream_limits(context),
      deadline: System.monotonic_time(:millisecond) + stream_total_ms(context),
      scan: scan,
      mode: mode,
      inside?: mode == :seek,
      # The bytes before the array are held until it begins: what goes
      # out in their place is what `head` returns, or nothing of them
      # without one, and a body without the array goes on as it came.
      # The bytes after it are held for `tail`, and dropped without one.
      head: if(mode == :seek, do: [], else: nil),
      head_bytes: 0,
      tail: if(mode == :seek and "tail" in hooks, do: [], else: nil),
      tail_bytes: 0,
      # Whether keys after the array were left out for want of `tail`,
      # so the step's summary says so (`counts/1`).
      tail_left_out?: false,
      worker: nil,
      opened?: false,
      closed?: false,
      records: 0,
      dropped: 0
    }
  end

  @doc "Whether there is room now for what its worker would reserve (`Sandbox.records_room/1`)."
  @spec room(map()) :: :ok | {:error, :busy | :limit, String.t()}
  def room(%{limits: limits}), do: Sandbox.records_room(limits)

  @impl true
  def chunk(bytes, state), do: bytes |> chunk_bytes(state) |> typed()

  @impl true
  def finish(state), do: state |> finish_body() |> typed()

  # The stream ended before its finish (the client or upstream went away,
  # a later step failed it): the worker goes now.
  @impl true
  def abort(_reason, state), do: stop_worker(state)

  defp chunk_bytes(bytes, %{mode: :pass} = state), do: {:ok, bytes, state}

  defp chunk_bytes(bytes, %{mode: :seek} = state) do
    case JsonPathSeek.feed(state.scan, bytes) do
      {:more, seek} ->
        case keep_head(state, bytes) do
          {:ok, state} -> {:ok, [], %{state | scan: seek}}
          {:error, _too_large} -> not_found(state, bytes)
        end

      {:found, at} ->
        <<prefix::binary-size(^at), ?[, rest::binary>> = bytes
        scan = JsonArrayStream.new(opened: true, trailing: :pass)

        case keep_head(state, prefix) do
          {:ok, state} ->
            with {:ok, head, state} <- open_head(state, prefix),
                 {:ok, out, state} <- chunk_bytes(rest, %{state | mode: :scan, scan: scan}),
                 do: {:ok, [head, out], state}

          {:error, _too_large} ->
            not_found(state, bytes)
        end

      :absent ->
        not_found(state, bytes)
    end
  end

  defp chunk_bytes(bytes, %{mode: :scan} = state) do
    case JsonArrayStream.feed(state.scan, bytes) do
      {:ok, elements, scan} ->
        opened? = JsonArrayStream.opened?(scan)
        opening = if opened? and not state.opened?, do: "[", else: []
        state = %{state | scan: scan, opened?: opened?}

        with {:ok, out, state} <- each_records(elements, state),
             {:ok, closing, state} <- closing(state) do
          {:ok, [opening, out, closing], state}
        else
          {:error, _reason} = error ->
            stop_worker(state)
            error
        end

      {:not_array, seen} ->
        start_xml(seen, state)

      {:error, reason} ->
        stop_worker(state)
        {:error, {:not_json, reason}}
    end
  end

  defp chunk_bytes(bytes, %{mode: :xml} = state) do
    case XmlRecordStream.feed(state.scan, bytes) do
      {:ok, pieces, scan} ->
        xml_records(pieces, %{state | scan: scan})

      {:error, reason} ->
        stop_worker(state)
        {:error, {:not_xml, reason}}
    end
  end

  # The bytes before or after the array, for `head` or `tail`, bounded
  # as an element is: memory stays bounded however much there is.
  defp keep_head(%{head: nil} = state, _bytes), do: {:ok, state}

  defp keep_head(state, bytes) do
    kept = state.head_bytes + byte_size(bytes)

    if kept > JsonPathSeek.max_head_bytes(),
      do: {:error, :head_too_large},
      else: {:ok, %{state | head: [state.head, bytes], head_bytes: kept}}
  end

  # The array has gone out by now: a tail too large to hold fails the step.
  defp keep_tail(state, bytes) do
    kept = state.tail_bytes + byte_size(bytes)

    if kept > JsonPathSeek.max_head_bytes(),
      do: {:error, {:not_json, :element_too_large}},
      else: {:ok, %{state | tail: [state.tail, bytes], tail_bytes: kept}}
  end

  # No array at the path, or none within the first
  # `JsonPathSeek.max_head_bytes/0` of the body: what was held goes out,
  # and the rest of the body as it comes; nothing is changed. The held
  # path (`Script.Lua`) gives up at the same size.
  defp not_found(state, bytes) do
    {:ok, [held(state), bytes],
     Map.merge(state, %{mode: :pass, skipped: :records_not_found, head: nil})}
  end

  # What was held before the array, for a body that turned out not to
  # have it: it goes out unchanged.
  defp held(%{head: head}) when is_list(head), do: head
  defp held(_state), do: []

  # At the array's `[`: the keys before it go into the env the worker is
  # set up with when the script wants them; with `head` the worker starts
  # here, its setup calls `head`, and what that returned is the text that
  # goes out. Without `head` none of those keys does, only the objects on
  # the way to the array.
  defp open_head(state, _prefix) do
    text = IO.iodata_to_binary(state.head)
    %{records_at: path, hooks: hooks} = state.opts
    as = Map.get(state.opts, :records_as)

    with {:ok, state} <- put_head_object(state, text) do
      state = %{state | head: nil}

      if "head" in hooks do
        with {:ok, state} <- ensure_worker(state),
             {:ok, head} <-
               framed(Lua.framed(state.worker.head_out, text, path, :head, as), state),
             do: {:ok, head, state}
      else
        with {:ok, head} <- framed(Lua.framed(:drop, text, path, :head, as), state),
             do: {:ok, head, state}
      end
    end
  end

  # The keys before the array, decoded, for the worker's setup: only for a
  # script that hands them to `head` or `tail`.
  defp put_head_object(state, text) do
    if "head" in state.opts.hooks or
         ("tail" in state.opts.hooks and Map.get(state.opts, :keep_head, false)) do
      with {:ok, object} <- decoded(JsonPathSeek.head_object(text, state.opts.records_at), :head),
           do: {:ok, %{state | env: Map.put(state.env, :head_object, object)}}
    else
      {:ok, state}
    end
  end

  defp decoded({:ok, object}, _side), do: {:ok, object}

  defp decoded(:error, :head),
    do: {:error, {:not_json, "the keys before the array do not decode"}}

  defp decoded(:error, :tail), do: {:error, {:not_json, "the keys after the array do not decode"}}

  defp framed({:ok, iodata}, _state), do: {:ok, iodata}

  defp framed(error, state) do
    stop_worker(state)
    {:error, stream_error(error)}
  end

  # An array inside the body (the `stream` line's `from`) is closed as
  # soon as its `]` is read. A script with `tail` holds what follows to
  # the end of the body; without one none of it goes out, only the closing
  # braces of the objects on the way, sent with the `]`.
  defp closing(%{inside?: true, scan: scan} = state) do
    if JsonArrayStream.closed?(scan) do
      {tail, scan} = JsonArrayStream.take_tail(scan)
      first? = not state.closed?
      state = %{state | scan: scan, closed?: true}

      # After the `]` a comma can only begin another key: without `tail`
      # it is left out, and the summary says so.
      state =
        if state.tail == nil and :binary.match(tail, ",") != :nomatch,
          do: %{state | tail_left_out?: true},
          else: state

      case state.tail do
        nil when first? ->
          %{records_at: path} = state.opts

          with {:ok, foot} <-
                 framed(
                   Lua.framed(:drop, "", path, :tail, Map.get(state.opts, :records_as)),
                   state
                 ),
               do: {:ok, ["]", foot], state}

        nil ->
          {:ok, [], state}

        _held ->
          with {:ok, state} <- keep_tail(state, tail),
               do: {:ok, if(first?, do: "]", else: []), state}
      end
    else
      {:ok, [], state}
    end
  end

  defp closing(state), do: {:ok, [], state}

  # At the end of the body, a script with `tail` gets the text after the
  # array decoded and the counts, and what it returns goes out in its place.
  defp close_tail(%{tail: nil} = state), do: {:ok, [], state}

  defp close_tail(state) do
    text = IO.iodata_to_binary(state.tail)
    path = state.opts.records_at
    stats = %{"records" => state.records, "dropped" => state.dropped}

    with {:ok, object} <- decoded(JsonPathSeek.tail_object(text, path), :tail),
         {:ok, state} <- ensure_worker(state) do
      case Sandbox.records_tail(state.worker, object, stats) do
        {:ok, out} ->
          with {:ok, foot} <-
                 framed(
                   Lua.framed(out, text, path, :tail, Map.get(state.opts, :records_as)),
                   state
                 ),
               do: {:ok, foot, state}

        other ->
          stop_worker(state)
          {:error, stream_error(other, state)}
      end
    end
  end

  # A body that is no JSON array may be an XML document, whose root's child
  # elements are the records (`XmlRecordStream`); one that is neither goes
  # on as it came.
  defp start_xml(seen, state) do
    case XmlRecordStream.feed(XmlRecordStream.new(), seen) do
      {:ok, pieces, scan} ->
        env = Map.put(state.env, :records, :xml)
        xml_records(pieces, %{state | mode: :xml, scan: scan, env: env})

      {:not_xml, seen} ->
        {:ok, seen, Map.merge(state, %{mode: :pass, skipped: :each_not_an_array})}

      {:error, reason} ->
        {:error, {:not_xml, reason}}
    end
  end

  # The records of a piece mapped as one batch, spliced back between the
  # bytes around them.
  defp xml_records(pieces, state) do
    with {:ok, elements} <- xml_elements(pieces),
         size = for({:record, text} <- pieces, reduce: 0, do: (n -> n + byte_size(text))),
         {:ok, outputs, state} <- run_batch(elements, state, size) do
      {:ok, Lua.splice_records(pieces, outputs), state}
    else
      {:error, _reason} = error ->
        stop_worker(state)
        error
    end
  end

  defp xml_elements(pieces) do
    case Lua.xml_records(pieces) do
      {:ok, elements} -> {:ok, elements}
      {:skip, :not_xml} -> {:error, {:not_xml, :element}}
    end
  end

  defp run_batch([], state, _size), do: {:ok, [], state}

  defp run_batch(elements, state, size) do
    with :ok <- within_stream_time(state),
         {:ok, state} <- ensure_worker(state) do
      case Sandbox.records(state.worker, elements, size) do
        {:ok, outputs} ->
          {:ok, outputs, counted(outputs, state)}

        # The caller only has the state from before `ensure_worker/1`: stop
        # the worker here, so no path that leaves it alive can leak it.
        other ->
          stop_worker(state)
          {:error, stream_error(other, state)}
      end
    end
  end

  # A body that turned out to hold no records went on as it came: the step
  # is skipped, for the reason the held path gives.
  defp finish_body(%{mode: :pass} = state), do: {:skip, [], state.skipped}

  # The body ended before the path's array began: it went on as it came.
  defp finish_body(%{mode: :seek} = state),
    do: {:skip, held(state), :records_not_found}

  defp finish_body(%{inside?: true} = state) do
    case JsonArrayStream.finish(state.scan) do
      :ok ->
        result = close_tail(state)
        stop_worker(state_of(result, state))

        with {:ok, foot, state} <- result, do: {:ok, foot, counts(state)}

      {:error, reason} ->
        stop_worker(state)
        {:error, {:not_json, reason}}
    end
  end

  defp finish_body(%{mode: :xml} = state) do
    stop_worker(state)

    case XmlRecordStream.finish(state.scan) do
      {:ok, pieces} -> {:ok, Lua.splice_records(pieces, []), counts(state)}
      {:error, reason} -> {:error, {:not_xml, reason}}
    end
  end

  defp finish_body(state) do
    stop_worker(state)

    case JsonArrayStream.finish(state.scan) do
      :ok -> {:ok, "]", counts(state)}
      :not_array -> {:skip, JsonArrayStream.pending(state.scan), :not_json}
      {:error, reason} -> {:error, {:not_json, reason}}
    end
  end

  defp state_of({:ok, _out, state}, _state), do: state
  defp state_of(_error, state), do: state

  defp each_records([], state), do: {:ok, [], state}

  defp each_records(elements, state) do
    size = Enum.reduce(elements, 0, &(byte_size(&1) + &2))

    with {:ok, decoded} <- decode_records(elements),
         {:ok, outputs, next} <- run_batch(decoded, state, size) do
      {:ok, encode_outputs(outputs, state), next}
    end
  end

  defp counts(%{tail_left_out?: true} = state),
    do: %{records: state.records, dropped: state.dropped, keys_after_left_out: true}

  defp counts(state), do: %{records: state.records, dropped: state.dropped}

  defp decode_records(elements) do
    Enum.reduce_while(elements, {:ok, []}, fn text, {:ok, acc} ->
      case JsonPath.decode(text) do
        {:ok, json} -> {:cont, {:ok, [json | acc]}}
        {:error, _reason} -> {:halt, {:error, {:not_json, :element}}}
      end
    end)
    |> then(fn
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end)
  end

  defp ensure_worker(%{worker: nil} = state) do
    case Sandbox.start_records(state.opts.source, state.opts.hash, state.env, state.limits) do
      {:ok, worker} -> {:ok, %{state | worker: worker}}
      other -> {:error, stream_error(other, state)}
    end
  end

  defp ensure_worker(state), do: {:ok, state}

  # The kept outputs, comma-separated, after what earlier pieces sent.
  defp encode_outputs(outputs, state) do
    outputs
    |> Enum.reject(&(&1 == :dropped))
    |> Enum.with_index(state.records - state.dropped)
    |> Enum.map(fn {json, index} -> if index > 0, do: [",", json], else: json end)
  end

  defp counted(outputs, state) do
    dropped = Enum.count(outputs, &(&1 == :dropped))
    %{state | records: state.records + length(outputs), dropped: state.dropped + dropped}
  end

  defp within_stream_time(state) do
    if System.monotonic_time(:millisecond) <= state.deadline,
      do: :ok,
      else: {:error, :timeout}
  end

  defp stop_worker(%{worker: nil}), do: :ok
  defp stop_worker(%{worker: worker}), do: Sandbox.stop_records(worker)

  # What stopped the record worker, as the step's error: the memory limit
  # it had under the step's setting, a limit whose reservation found no
  # room (the head is on its way by then, so no status goes with it), or
  # what `stream_error/1` words.
  defp stream_error(:memory_limit, %{limits: limits}) do
    message =
      limits
      |> Keyword.get(:memory_limit)
      |> MemoryLimit.stopped(Sandbox.records_limit_bytes(limits), :stream)

    {:script_error, message}
  end

  defp stream_error({:claim_refused, _kind, message}, _state), do: {:memory_limit, message}
  defp stream_error(other, _state), do: stream_error(other)

  defp stream_error({:error, {:lua, message}}), do: {:script_error, message}
  defp stream_error({:error, {:crash, message}}), do: {:script_error, message}
  defp stream_error({:error, {:result, message}}), do: {:invalid_result, message}

  defp stream_error({:error, {:unresolved_variable, message}}),
    do: {:unresolved_variable, message}

  defp stream_error({:error, {:store_error, type, message}}), do: {type, message}

  # A record script's `fail(...)`: its type and message. The body is on its
  # way out by then, so there is no status to answer with.
  defp stream_error({:error, {:script_fail, type, message, _status}}), do: {type, message}

  defp stream_error(:timeout), do: :timeout

  # The step's error for a filter that cannot go on, typed as the held
  # path types it (`settle/7`); bytes it cannot read are the body's
  # (`malformed_body`), not the script's.
  defp typed({:ok, _out, _state} = ok), do: ok
  defp typed({:skip, _last, _reason} = skip), do: skip

  defp typed({:error, :timeout}),
    do: {:error, :timeout, "the script ran past its time and was stopped"}

  defp typed({:error, {:not_json, reason}}),
    do: {:error, :malformed_body, "the body stopped being a JSON array (#{reason})"}

  defp typed({:error, {:not_xml, reason}}),
    do: {:error, :malformed_body, "the body stopped being an XML document (#{reason})"}

  defp typed({:error, {type, message}}) when is_binary(message), do: {:error, type, message}

  # A shape none of the above knows fails the step rather than the codec's
  # process.
  defp typed({:error, reason}), do: {:error, :script_error, inspect(reason)}

  # A batch has the step's time left; the whole stream the tenant's read
  # timeout (what a client would wait for anyway). The worker stays that
  # long between batches too: one that left after its own idle time would
  # make the next batch wait out its timeout instead of failing at once.
  defp stream_limits(context) do
    idle = [idle_ms: stream_total_ms(context), tenant_id: Map.get(context, :tenant_id)]

    case Map.get(context, :time_left_ms) do
      ms when is_integer(ms) and ms > 0 -> [timeout_ms: ms] ++ idle
      _none -> idle
    end
  end

  defp stream_total_ms(context) do
    case Map.get(context, :tenant_id) do
      tenant_id when is_binary(tenant_id) -> ProxyReads.read_timeout_ms(tenant_id)
      _none -> ProxyReads.read_timeout_ms(nil)
    end
  end
end
