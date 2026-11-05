defmodule AlterneraProxy.Plugins.Script do
  @moduledoc """
  Runs a Lua script that reads the exchange and writes one place of it:
  for a change Transform's actions cannot express, on a JSON body or any
  other.

      %{"direction" => "response", "language" => "lua",
        "source" => "local input = json.decode(res.body)\\n" <>
          "return json.encode(map(input.items, function(item) return obj(\\"id\\", item.Id) end))"}

  The script reads what its direction allows (`Plugin.Location`): `req`,
  the request, and in a response step `res`, the response, each with
  `headers` (lower-case names), `body` (a string, or nil when the body is
  not held), `content_type` and, for `req`, `query`; and `vars`, the
  pipeline's variables (`Script.Lua`; each pipeline has its own). It writes one `target`, the
  direction's whole body when the step names none: what it returns is
  written there, and nothing else changes. A body target is the whole
  body (no path: a script that changes one field decodes and encodes the
  body itself). For a body, a header or a query parameter the script
  returns a string, sent byte for byte; for a variable, any value JSON
  holds. Nothing (or nil) leaves
  the target as it was (`{:skip, :no_result}`); anything the target cannot
  take is the step's failure (`invalid_result`), handled by the step's
  error policy (`Pipelines.Runner`). The plugin never decodes a body: JSON is the
  script's business, with `json.decode(req.body)` and `json.encode(value)`
  (key order kept).

  Which bodies a step holds is decided from its text, once
  (`Script.Reads`): a step runs in its direction's body phase when it
  reads that body (`req.body` on the request, `res.body` on the response)
  or writes it, and in the head phase otherwise, holding no body; a
  response step that reads `req.body` has the request body kept until the
  response (`keeps_request_body?/1`). Only a step that reads or writes
  more than its own body gets the exchange view.

  For a body target, a second return value sets the message's
  `Content-Type`. Without one, a body that is byte for byte what
  `json.encode` or `xml.encode` returned in the call (`Script.Lua`
  reports it as `{:encoded, kind}`) gets `application/json` or
  `application/xml`, with `content_type_from` in the summary, unless the
  incoming type is already of that kind (`+json`, `text/xml` and the
  like), which stays. For any other target it is ignored, so a script written for a body can be pointed at a variable as
  it is:

      return json.encode(rows), "application/json"

  It goes back as `{:ok, body, summary, %{content_type: value}}`, and into
  the summary as `content_type`. The runner checks it is one header value
  (`AlterneraProxy.Plugin.check_content_type/1`) and the forwarder replaces
  the header with it. A second value that is not a string or nil, or one
  with a nil body, is the step's failure.
  The helpers and the JSON ↔ Lua mapping are `Script.Lua`'s; the settings
  are checked by `Script.Settings`.

  XML is the script's business too: `xml.decode(body)` parses it into an
  element tree (`{name, attrs, children}`, with no DTD, no entities and
  nothing fetched), `xml.encode(tree)` writes it back, and `xml.find`,
  `xml.findall`, `xml.text`, `xml.attr`, `xml.element` and `xml.totable`
  (to a JSON-friendly table) work on it; `Script.Xml` parses and writes.

  Every call runs in a process of its own with a heap limit and a
  wall-clock limit (`Script.Sandbox`), from a state prepared once per
  script and cached (`Script.Cache`). The wall-clock limit is the step's
  time left (`time_left_ms` in its context: its `timeout_ms`, default
  10 s, or the pipeline's budget left, whichever is less). What a limit or
  an error stops is the step's failure: `timeout` for the wall clock,
  `script_error` for the memory limit and an error in the script
  (`"line N: …"`); each is logged with the tenant, the pipeline and the
  step, never the body, and the step's error policy decides what follows
  (a stored step migrated to `continue` goes on as it always did).

  In a catch or On error the script reads the error it handles as `err`
  (`err.type`, `err.message`, `err.status`, `err.step_id`,
  `err.attempt`); `error` stays Lua's own function.

  Without a second value `Content-Type` stays what it was. The body is the
  decoded one the codec holds within the tenant's
  `body_inspect_max_bytes`; the codec writes a new `Content-Length` for
  it.
  """

  use Boundary,
    top_level?: true,
    deps: [AlterneraProxy, AlterneraProxy.Pipelines, AlterneraProxy.Plugins.Script.Reads],
    exports: :all

  use AlterneraProxy.Plugin,
    id: "script",
    docs: "script/docs/user.md",
    directional: true,
    name: "Script",
    description:
      "Runs a Lua script on the body as a string and sends on the string it returns: for a change Transform's actions cannot express, on JSON, XML or any other body. It can also set named values in its outputs table, each written where its To row says.",
    feature: nil

  require Logger

  alias AlterneraProxy.Plugin.Error
  alias AlterneraProxy.Plugin.JsonArrayStream
  alias AlterneraProxy.Plugin.JsonPath
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.MediaType
  alias AlterneraProxy.Plugin.Provisional.Analysis
  alias AlterneraProxy.Plugin.Provisional.Calls
  alias AlterneraProxy.Plugin.Provisional.Reads, as: ProxyReads
  alias AlterneraProxy.Plugin.Targets
  alias AlterneraProxy.Plugin.Variables
  alias AlterneraProxy.Plugins.Script.DeclaredOutputs
  alias AlterneraProxy.Plugins.Script.JsonPathSeek
  alias AlterneraProxy.Plugins.Script.Lua
  alias AlterneraProxy.Plugins.Script.Reads
  alias AlterneraProxy.Plugins.Script.Rename
  alias AlterneraProxy.Plugins.Script.Sandbox
  alias AlterneraProxy.Plugins.Script.Settings
  alias AlterneraProxy.Plugins.Script.Starter
  alias AlterneraProxy.Plugins.Script.XmlRecordStream

  @behaviour AlterneraProxy.Plugin.Provisional.Analysis
  @behaviour AlterneraProxy.Plugin.Provisional.Editing

  # A script that names no place (neither `target` nor `targets`) writes
  # its own body: in an Implementation of own steps, the response. So does
  # one whose To rows write the response.
  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def produces_response?(settings) do
    (not Map.has_key?(settings, "target") and not Map.has_key?(settings, "targets")) or
      Analysis.rows_write_response?(settings)
  end

  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def step_reads(settings) do
    case source_of(settings) do
      nil -> nil
      source -> Reads.analyse(source)
    end
  end

  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def pipelines_called(settings), do: Reads.call_targets(source_of(settings) || "")

  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def stores(settings), do: Reads.store_names(source_of(settings) || "")

  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def secret_references?(settings) do
    names = Reads.literal_names(source_of(settings) || "")
    names.secret != [] or names.dynamic
  end

  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def own_heap?, do: true

  # Where the declared named values and the script's `outputs.<name> =`
  # disagree, and a nudge to declare them (`Script.DeclaredOutputs`).
  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def warnings(settings), do: DeclaredOutputs.warnings(settings)

  # A declared named value renamed in the list (`Script.DeclaredOutputs`).
  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def output_renames(before, later) do
    case DeclaredOutputs.renamed(before, later) do
      {old, new} -> [{"outputs", old, new}]
      nil -> []
    end
  end

  # Its script's reads of a renamed step, input, context value, variable or
  # store follow the rename (`Script.Rename`); `:unknown` when the script
  # cannot be shown to read the same with the new name.
  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def rename(settings, {:own_output, "outputs"} = kind, old, new) do
    key = if Map.has_key?(settings, :source), do: :source, else: "source"

    with {:ok, settings} <-
           (case source_of(settings) do
              nil ->
                {:ok, settings}

              source ->
                with {:ok, renamed} <- Rename.rename_key(source, kind, old, new),
                     do: {:ok, Map.put(settings, key, renamed)}
            end) do
      {:ok, DeclaredOutputs.rename(settings, old, new)}
    end
  end

  def rename(settings, {:step_output, _id, _output} = kind, old, new) do
    key = if Map.has_key?(settings, :source), do: :source, else: "source"

    case source_of(settings) do
      nil ->
        {:ok, settings}

      source ->
        with {:ok, renamed} <- Rename.rename_key(source, kind, old, new),
             do: {:ok, Map.put(settings, key, renamed)}
    end
  end

  def rename(_settings, kind, _old, _new) when is_tuple(kind), do: :unknown

  def rename(settings, kind, old, new) do
    key = if Map.has_key?(settings, :source), do: :source, else: "source"

    case source_of(settings) do
      nil ->
        {:ok, settings}

      source ->
        with {:ok, renamed} <- Rename.rename(source, kind, old, new),
             do: {:ok, Map.put(settings, key, renamed)}
    end
  end

  @brief_path Path.join(__DIR__, "script/docs/brief.md")
  @external_resource @brief_path
  @brief File.read!(@brief_path)

  @doc """
  What a model needs to write a Script step, beyond the pipeline guide's
  notes on its settings: the step's shape, what a script reads and
  returns, and worked examples (`script/docs/brief.md`, whose examples
  `test/unit/mcp/script_brief_test.exs` runs). `get_pipeline_guide` with
  the topic `script` returns it after the plugin's entry.
  """
  @spec brief() :: String.t()
  def brief, do: @brief

  # A new step's script returns its side's body as it is; the pipeline editor
  # puts the starter of its input in place of it when there is one.
  @impl AlterneraProxy.Plugin.Provisional.Editing
  def initial_settings(side) do
    %{"language" => "lua", "mode" => "full_body", "source" => Starter.default_source(side)}
  end

  @impl AlterneraProxy.Plugin.Provisional.Editing
  def starter(body, side, mode) do
    with {:ok, %{source: source, mode: mode}} <- Starter.starter(body, side, mode) do
      settings = %{"source" => source, "mode" => Atom.to_string(mode)}
      {:ok, %{settings: settings, source: source}}
    end
  end

  @impl AlterneraProxy.Plugin.Provisional.Editing
  def configuration_toggle?, do: true

  # Whether it streams is its mode, a choice the user makes; one that reads and
  # writes no body runs on the head instead.
  @impl AlterneraProxy.Plugin.Provisional.Editing
  def chooses_streaming?, do: true

  defp source_of(settings) do
    case Map.get(settings, "source", Map.get(settings, :source)) do
      source when is_binary(source) -> source
      _none -> nil
    end
  end

  @impl true
  def init(settings), do: Settings.init(settings)

  @impl true
  def outputs, do: Settings.outputs()

  # The named values a later step that reads its `outputs` is offered: the
  # declared ones, or without a declaration the names the script sets with
  # `outputs.<name> =` (`Script.DeclaredOutputs.keys/1`).
  @impl true
  def output_keys(settings) do
    case DeclaredOutputs.keys(settings) do
      [] -> %{}
      names -> %{"outputs" => names}
    end
  end

  @impl true
  def requirements(%{source: nil}), do: []

  def requirements(%{direction: direction} = opts) do
    own = Settings.own_body(direction)

    if Reads.reads_body?(reads(opts), base(direction)) or Location.body(target(opts)) == own,
      do: [own],
      else: [direction]
  end

  # A script that reads no body and writes only variables (its result and
  # its outputs rows) can run in either phase of its side (`neutral?/1`).
  @impl true
  def neutral?(%{source: source, direction: direction} = opts) when is_binary(source) do
    requirements(opts) == [direction] and
      vars_only?(target(opts)) and
      Enum.all?(Map.get(opts, :outputs) || [], &vars_only?(Map.get(&1, :to)))
  end

  def neutral?(_opts), do: false

  # A script that reads a step output or a late variable runs after the body step before it
  # (`AlterneraProxy.Plugin`'s `follows?/1`) when it reads no body and
  # writes only variables, or, in an Implementation of own steps, the
  # response it makes, which is sent only when the request side ends.
  @impl true
  def follows?(%{source: source, direction: direction} = opts) when is_binary(source) do
    reads_steps?(opts) and
      (neutral?(opts) or
         (requirements(opts) == [direction] and Map.get(opts, :answer?) == true and
            Location.answer_write?(target(opts)) and
            Enum.all?(Map.get(opts, :outputs) || [], &Location.answer_write?(Map.get(&1, :to)))))
  end

  def follows?(_opts), do: false

  defp reads_steps?(opts) do
    Map.get(reads(opts), :steps_unknown) == true or
      Enum.any?(reads(opts).fields, &(&1 == "vars" or String.starts_with?(&1, "steps.")))
  end

  defp vars_only?(nil), do: true
  defp vars_only?(%{in: kind}) when kind in [:vars, :outer], do: true
  defp vars_only?(_location), do: false

  # A Stream script (`each`, 046 3c) streams on its own body: the proxy
  # calls `each` per element as the array arrives (`stream_chunk/2`).
  # `Settings` refuses one that reads its whole body or writes elsewhere,
  # so a Stream script always can.
  @impl true
  def streams?(%{records: true}), do: true

  def streams?(_opts), do: {:holds, "Full body mode: the script runs on the whole body"}

  # The filter: `JsonArrayStream` hands over each element as it completes;
  # a record worker (`Sandbox.start_records/4`), started at the first
  # element, maps them a batch per piece. A body that is no array may be
  # XML, whose root's child elements are the records (`XmlRecordStream`).
  # One that is neither is told apart before anything is sent and goes on
  # as it came, without a worker. With a `stream` line's `from` the array is inside
  # the body: `JsonPathSeek` finds its `[` (mode `:seek`), every byte
  # before it goes on as it came, the array is scanned from there with
  # what follows it passed on too, and a body without it goes on whole
  # (no XML then). A script with `head` holds the bytes before the array
  # instead: at the `[` the worker starts with them decoded, its setup
  # calls `head`, and what that returned goes out in their place. One
  # with `tail` holds the bytes after the `]` to the end of the body, and
  # the worker's `tail` gets them with the counts there. Both are bounded
  # as an element is. The step's time left bounds each batch; the tenant's read
  # timeout bounds the whole stream.
  @impl true
  def stream_init(opts, context) do
    hooks = Map.get(opts, :hooks, [])

    env =
      opts
      |> then(&env(nil, &1, context, :value))
      |> Map.put(:records, true)
      |> Map.put(:hooks, hooks)
      |> Map.put(:records_at, Map.get(opts, :records_at, []))
      |> Map.put(:omit, Map.get(opts, :omit))

    {mode, scan} =
      case Map.get(opts, :records_at, []) do
        [] -> {:scan, JsonArrayStream.new()}
        path -> {:seek, JsonPathSeek.new(path)}
      end

    {:ok, [],
     %{
       opts: opts,
       env: env,
       limits: stream_limits(context),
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
     }}
  end

  # A record that fails, or a body that stops being the array or document
  # the records come from, fails the step with a type (`typed/1`): the
  # codec cuts the body off where it is and records the step failed.
  @impl true
  def stream_chunk(bytes, state), do: bytes |> chunk(state) |> typed()

  @impl true
  def stream_finish(state), do: state |> finish() |> typed()

  defp chunk(bytes, %{mode: :pass} = state), do: {:ok, bytes, state}

  defp chunk(bytes, %{mode: :seek} = state) do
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
                 {:ok, out, state} <- chunk(rest, %{state | mode: :scan, scan: scan}),
                 do: {:ok, [head, out], state}

          {:error, _too_large} ->
            not_found(state, bytes)
        end

      :absent ->
        not_found(state, bytes)
    end
  end

  defp chunk(bytes, %{mode: :scan} = state) do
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

  defp chunk(bytes, %{mode: :xml} = state) do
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
     Map.merge(state, %{mode: :pass, skipped: "records_not_found", head: nil})}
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
          {:error, stream_error(other)}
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
        {:ok, seen, Map.merge(state, %{mode: :pass, skipped: "each_not_an_array"})}

      {:error, reason} ->
        {:error, {:not_xml, reason}}
    end
  end

  # The records of a piece mapped as one batch, spliced back between the
  # bytes around them.
  defp xml_records(pieces, state) do
    with {:ok, elements} <- xml_elements(pieces),
         {:ok, outputs, state} <- run_batch(elements, state) do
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

  defp run_batch([], state), do: {:ok, [], state}

  defp run_batch(elements, state) do
    with :ok <- within_stream_time(state),
         {:ok, state} <- ensure_worker(state) do
      case Sandbox.records(state.worker, elements) do
        {:ok, outputs} ->
          {:ok, outputs, counted(outputs, state)}

        # The caller only has the state from before `ensure_worker/1`: stop
        # the worker here, so no path that leaves it alive can leak it.
        other ->
          stop_worker(state)
          {:error, stream_error(other)}
      end
    end
  end

  defp finish(%{mode: :pass} = state), do: {:ok, [], %{skipped: state.skipped}}

  # The body ended before the path's array began: it went on as it came.
  defp finish(%{mode: :seek} = state),
    do: {:ok, held(state), %{skipped: "records_not_found"}}

  defp finish(%{inside?: true} = state) do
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

  defp finish(%{mode: :xml} = state) do
    stop_worker(state)

    case XmlRecordStream.finish(state.scan) do
      {:ok, pieces} -> {:ok, Lua.splice_records(pieces, []), counts(state)}
      {:error, reason} -> {:error, {:not_xml, reason}}
    end
  end

  defp finish(state) do
    stop_worker(state)

    case JsonArrayStream.finish(state.scan) do
      :ok -> {:ok, "]", counts(state)}
      :not_array -> {:ok, JsonArrayStream.pending(state.scan), %{skipped: "not_json"}}
      {:error, reason} -> {:error, {:not_json, reason}}
    end
  end

  defp state_of({:ok, _out, state}, _state), do: state
  defp state_of(_error, state), do: state

  defp each_records([], state), do: {:ok, [], state}

  defp each_records(elements, state) do
    with {:ok, decoded} <- decode_records(elements),
         {:ok, outputs, next} <- run_batch(decoded, state) do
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
      other -> {:error, stream_error(other)}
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
  defp stream_error(:memory_limit), do: :memory_limit

  # The step's error for a filter that cannot go on, typed as the held
  # path types it (`settle/7`); bytes it cannot read are the body's
  # (`malformed_body`), not the script's.
  defp typed({:ok, _out, _state} = ok), do: ok

  defp typed({:error, :timeout}),
    do: {:error, :timeout, "the script ran past its time and was stopped"}

  defp typed({:error, :memory_limit}),
    do: {:error, :script_error, "the script went over its memory limit and was stopped"}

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

  @impl true
  def exchange?(%{source: nil}), do: false

  def exchange?(%{direction: direction} = opts) do
    own_fields = ["#{base(direction)}.body", "#{base(direction)}.content_type"]
    %{fields: fields, unknown: unknown} = reads(opts)

    not (target(opts) == %{in: Settings.own_body(direction), path: nil} and not unknown and
           Enum.all?(fields, &(&1 in own_fields)))
  end

  # The sandbox stops a script at its time limit.
  @impl true
  def stoppable?(_opts), do: true

  @impl true
  def keeps_request_body?(%{direction: :response, source: source} = opts) when is_binary(source),
    do: Reads.reads_body?(reads(opts), "req")

  def keeps_request_body?(_opts), do: false

  # A step prepared (and embedded by a compile) before reads and target:
  # it reads anything, and writes its direction's whole body.
  defp reads(opts), do: Map.get(opts, :reads) || %{fields: [], unknown: true}

  # nil: a step whose To list has only outputs rows discards what the
  # script returns. A step prepared before targets has no key: its
  # direction's whole body.
  defp target(%{direction: direction} = opts) do
    case Map.fetch(opts, :target) do
      {:ok, target} -> target
      :error -> %{in: Settings.own_body(direction), path: nil}
    end
  end

  defp base(:request), do: "req"
  defp base(:response), do: "res"

  @impl true
  def request(request, opts, context), do: run_head(request, opts, context)

  @impl true
  def response(response, opts, context), do: run_head(response, opts, context)

  @impl true
  def request_body(body, opts, context), do: run(body, opts, context)

  @impl true
  def response_body(body, opts, context), do: run(body, opts, context)

  # A head phase: no body of its direction is held; the result is written
  # to the target.
  defp run_head(message, opts, context) do
    case run(nil, opts, context) do
      {:ok, nil, summary, extras} ->
        # After a `pipeline.call` the message is the one the call left.
        {message, extras} = Map.pop(extras, :called_message, message)
        {:cont, message, Map.put(extras, :summary, summary)}

      {:skip, reason} ->
        {:skip, reason}

      {:error, _type, _message} = error ->
        error

      # `fail(type, message, status)`: the status rides with the error.
      {:error, _type, _message, _status} = error ->
        error
    end
  end

  @impl true
  def editor, do: AlterneraProxy.Plugins.Script.Editor

  # The script reads the tenant's variables by name (`tenant.var`,
  # `tenant.secret`): the runner loads them for it. A name only known when
  # the script runs is checked then.
  @impl true
  def tenant_vars?(%{source: source}) when is_binary(source),
    do: String.contains?(source, "tenant.")

  def tenant_vars?(_opts), do: false

  # The names a script passes as a literal, as references, so a save checks
  # them as it checks a template's. A secret is allowed on both sides: the
  # script only ever gets the reference text, which may feed a Request
  # step's call; toward the client it goes as `{{secret.NAME}}`, without
  # the exchange's token (`Pipelines.WireSecrets`).
  @impl true
  def templates(%{"source" => source}) when is_binary(source) do
    %{plain: plain, secret: secret} = Reads.literal_names(source)
    Enum.map(plain, &{"{{#{&1}}}", :secret}) ++ Enum.map(secret, &{"{{secret.#{&1}}}", :secret})
  end

  def templates(_settings), do: []

  # `script_error`, and the types the source's `fail(...)` calls name: a
  # quoted literal is read from the source (comments left out), any other
  # first argument is a type only the run knows (`:others`).
  @impl true
  def raises(%{"source" => source}) when is_binary(source) do
    calls =
      source
      |> String.replace(~r/--\[(=*)\[.*?\]\1\]/s, "")
      |> String.replace(~r/--[^\n]*/, "")
      |> String.replace(~r/function\s+fail\s*\(/, "")
      |> then(&Regex.scan(~r/(?<![\w.:])fail\s*\(\s*(?:(["'])([^"'\n]*)\1\s*[,)])?/, &1))

    types =
      Enum.map(calls, fn
        [_call, _quote, type] -> if Error.valid_type?(type), do: type, else: :others
        [_call] -> :others
      end)

    Enum.uniq(["script_error" | types])
  end

  def raises(_settings), do: ["script_error"]

  @impl true
  def describe(settings), do: Settings.describe(settings)

  @impl true
  def settings_schema do
    [
      %{
        key: "direction",
        type: :enum,
        required: true,
        values: Settings.directions(),
        description:
          "When the script runs: on the request, where it reads the request and the variables, or on the response, where it reads the response too."
      },
      %{
        key: "language",
        type: :enum,
        required: false,
        values: Settings.languages(),
        description: "The script's language; `lua` (Lua 5.3) when absent."
      },
      %{
        key: "source",
        type: :string,
        required: false,
        description:
          "The script, at most #{div(Settings.max_source_bytes(), 1024)} KiB; it must compile. It reads `req`, the request, and in After `res`, the response: each has `headers` (lower-case names), `body` (a string, nil when not held) and `content_type`, and `req` has `query` and the request facts a template reads: `path` (`${path}`, no query, after any earlier Rewrite), `method`, `request_id`, `timestamp` (Unix seconds, a number), `client_ip` and `client_cert` (a reverse site's verified client certificate, a table of `subject`, `issuer`, `common_name`, `sans`, `serial`, `fingerprint` and `not_after`, nil without one) and `caller` (the signed-in caller, a table of `id`, `name`, `method`, `subject`, `issuer`, `groups` and `scopes`, each left out when it has none, nil for an anonymous caller); assigning to any of these changes nothing; `vars` holds this pipeline's variables (each pipeline has its own), and in a catch or On error `err` the error it handles; it may set named values in its global `outputs` table (`outputs.order_id = 42`) for `targets` outputs rows. It returns what goes to `target`: a string for a body, a header or a query parameter, any JSON value for a variable; nil leaves it unchanged, anything else fails the step. A body target is the whole body, never a path in it. For a body target, a second return value, a string, replaces the Content-Type header (`return json.encode(v), \"application/json\"`); without one the header stays, unless the body is exactly what `json.encode` or `xml.encode` returned: it then becomes application/json or application/xml, when the header is not already of that kind; for any other target it is ignored. The bodies the step holds follow from what its text reads. JSON goes through `json.decode(req.body)` and `json.encode(value)`, XML through `xml.decode(res.body)` (an element tree of name, attrs and children; a DOCTYPE is refused) and `xml.encode(tree)`, with `xml.find`, `xml.findall`, `xml.text`, `xml.attr`, `xml.element` and `xml.totable`. `pipeline.call(\"<name>\", inputs)` runs another pipeline of the tenant on the exchange, with `inputs` (an optional table) as its `input`, and returns its result (what its Return step names, or what its last producing step made), or true when it has none; its failure is the step's. In a called pipeline the global `input` holds the inputs its caller passed. Each call has the step's timeout (default 10 s) and a memory limit; an error or a limit fails the step. Without a source the step does nothing."
      },
      %{
        key: "outputs",
        type: :list,
        required: false,
        description:
          "The named values the script sets in its `outputs` table, declared: later steps are offered these names, and renaming one in the list moves the steps that read it. Only the proxy's analysis reads the list; at run time the script sets whatever it assigns. A name the script assigns but the list lacks, or one the list declares that the script assigns nowhere, is a warning on save. Without the list, the names are what the script assigns (`outputs.<name> =`). At most #{DeclaredOutputs.max()} entries.",
        item: %{
          fields: [
            %{
              key: "name",
              type: :string,
              required: true,
              description:
                "The name: a letter or _ first, then letters, digits and _ (at most 64), not a Lua keyword; each once."
            },
            %{
              key: "type",
              type: :enum,
              required: false,
              values: DeclaredOutputs.types(),
              description: "What the value is; `text` when absent. Documentation only."
            },
            %{
              key: "description",
              type: :string,
              required: false,
              description: "What the value holds, for whoever reads it."
            }
          ]
        }
      },
      Location.schema_field(
        "target",
        "Where the returned value goes. Defaults to the whole body of the step's direction. A request step writes the request and the variables; a response step the response and the variables.",
        false
      ),
      Targets.schema_field(
        outputs(),
        "The returned value goes to one place at most (a Result row; a list of outputs rows only discards it); an empty list writes nothing: the step only keeps what it returns and sets in outputs, for the steps after it (steps.<id>.body, steps.<id>.outputs.<name>); any number of outputs rows, each a name the script sets in its global outputs table (outputs.order_id = 42). A record script (each) takes no outputs rows."
      )
    ]
  end

  @doc """
  Runs a prepared step on `body` the way a body phase does. `limits`
  (`Script.Sandbox.run/5`) replaces the sandbox's heap and time limits; a
  body phase passes none, tests pass their own.
  """
  @spec run(binary() | nil, Settings.opts(), map(), keyword()) ::
          AlterneraProxy.Plugin.body_result()
  def run(body, opts, context, limits \\ [])

  def run(_body, %{source: nil}, _context, _limits), do: {:skip, :no_script}

  def run(body, %{source: source, hash: hash} = opts, context, limits) do
    target = target(opts)
    whole_body? = target == %{in: Settings.own_body(opts.direction), path: nil}
    env = env(body, opts, context, if(string_target?(target), do: :string, else: :value))
    # A record script (`each`) on its own whole body runs per element.
    records? = whole_body? and Map.get(opts, :records, false)

    env =
      if records?,
        do:
          env
          |> Map.put(:records, true)
          |> Map.put(:records_at, Map.get(opts, :records_at, []))
          |> Map.put(:hooks, Map.get(opts, :hooks, []))
          |> Map.put(:keep_head, Map.get(opts, :keep_head, false))
          |> Map.put(:records_as, Map.get(opts, :records_as))
          |> Map.put(:omit, Map.get(opts, :omit)),
        else: env

    # The tenant's script cache keeps the state.
    limits = Keyword.put_new(limits, :tenant_id, Map.get(context, :tenant_id))

    # The step's time left is the sandbox's wall clock, unless a caller (a
    # test) set its own.
    limits =
      case Map.get(context, :time_left_ms) do
        ms when is_integer(ms) and ms > 0 -> Keyword.put_new(limits, :timeout_ms, ms)
        _none -> limits
      end

    calls = calls(context, opts, env.mode)
    started = System.monotonic_time(:microsecond)
    {result, calls} = Sandbox.run_with_calls(source, hash, env, limits, calls)
    elapsed = System.monotonic_time(:microsecond) - started

    {values, result} = split_outputs(result)
    {result, counts} = record_counts(result)

    result
    |> encoded_type(body)
    |> settle(body, target, whole_body?, elapsed, limits, context)
    |> answer_type(result, target, opts)
    |> after_calls(calls, whole_body?, body)
    |> put_counts(counts)
    |> put_outputs(body, Map.get(opts, :outputs, []), values, elapsed)
    |> put_values(returned(result), values, body, elapsed)
  end

  defp returned({:ok, value, _content_type}), do: value
  defp returned(_result), do: nil

  # What the script returned and the values it set in `outputs` are the
  # step's `body` and `outputs` (`Plugin.StepOutputs`), whatever its To
  # list takes of them. A script that only returned its new body leaves the
  # result as it is: the runner keeps the body it returns as the output.
  # One that returned nothing but set `outputs` leaves its target as it was
  # and still hands them on, as `put_outputs/5` does for its rows' writes.
  defp put_values(result, returned, outputs, body, elapsed) do
    values =
      %{}
      |> then(&if(is_nil(returned), do: &1, else: Map.put(&1, "body", returned)))
      |> then(&if(outputs == %{}, do: &1, else: Map.put(&1, "outputs", outputs)))

    case result do
      _result when values == %{} ->
        result

      # It returned its new body: the runner keeps that as the output.
      {:ok, new_body, _summary} when outputs == %{} and new_body === returned ->
        result

      {:ok, new_body, summary} ->
        {:ok, new_body, summary, %{values: values}}

      {:ok, new_body, summary, extras} ->
        {:ok, new_body, summary, Map.put(extras, :values, values)}

      {:skip, _reason} ->
        {:ok, body, %{time_us: elapsed}, %{values: values}}

      other ->
        other
    end
  end

  # The named values the script set in `outputs` (`Script.Lua`), beside
  # what it returned.
  defp split_outputs({:outputs, values, result}), do: {values, result}
  defp split_outputs(result), do: {%{}, result}

  # The `outputs` rows' writes join the step's own. A script that returned
  # nothing still writes them; a failed one writes nothing. One that set
  # nothing in `outputs` writes nothing either, a row for all of them
  # included: an empty table is not a value to put anywhere, so a body the
  # row points at keeps what it had rather than becoming `{}`.
  defp put_outputs(result, _body, [], _values, _elapsed), do: result
  defp put_outputs(result, _body, _rows, values, _elapsed) when values == %{}, do: result

  defp put_outputs(result, body, rows, values, elapsed) do
    case {result, Targets.writes(rows, %{"outputs" => values})} do
      {result, []} ->
        result

      {{:ok, new_body, summary}, writes} ->
        {:ok, new_body, summary, %{writes: writes}}

      {{:ok, new_body, summary, extras}, writes} ->
        {:ok, new_body, summary, Map.update(extras, :writes, writes, &(&1 ++ writes))}

      {{:skip, _reason}, writes} ->
        {:ok, body, %{time_us: elapsed}, %{writes: writes}}

      {failure, _writes} ->
        failure
    end
  end

  # A record script's result is the joined array plus its counts, which go
  # into the summary.
  defp record_counts({:ok, {:records, json, counts}, content_type}),
    do: {{:ok, json, content_type}, counts}

  defp record_counts(result), do: {result, nil}

  defp put_counts(result, nil), do: result
  defp put_counts({:ok, body, summary}, counts), do: {:ok, body, Map.merge(summary, counts)}

  defp put_counts({:ok, body, summary, extras}, counts),
    do: {:ok, body, Map.merge(summary, counts), extras}

  defp put_counts(result, _counts), do: result

  # A body `json.encode` or `xml.encode` made, returned without a content
  # type: its kind's type, unless the message's type when the script
  # returned (`incoming`, after any `pipeline.call`) is already of that
  # kind (a vendor `+json` type or a charset stays as it was), or the body
  # is the one the step got, unchanged: an encode that happened to give the
  # same bytes made nothing new.
  defp encoded_type({:ok, value, {:encoded, kind, incoming}}, body) do
    if value == body or MediaType.kind(incoming) == kind,
      do: {:ok, value, nil},
      else: {:ok, value, {:encoded, kind, MediaType.base_type(kind)}}
  end

  defp encoded_type(result, _body), do: result

  defp own_key(:request), do: :req
  defp own_key(:response), do: :res

  defp settle(result, body, target, whole_body?, elapsed, limits, context) do
    case result do
      {:ok, new_body, nil} when whole_body? ->
        {:ok, new_body, %{time_us: elapsed}}

      {:ok, new_body, {:encoded, kind, content_type}} when whole_body? ->
        {:ok, new_body,
         %{time_us: elapsed, content_type: content_type, content_type_from: "#{kind}.encode"},
         %{content_type: content_type}}

      {:ok, new_body, content_type} when whole_body? ->
        {:ok, new_body, %{time_us: elapsed, content_type: content_type},
         %{content_type: content_type}}

      # No place for what the script returned: only its outputs count.
      {:ok, _value, _content_type} when is_nil(target) ->
        {:ok, body, %{time_us: elapsed}}

      # A content type goes with a body: ignored for a header, a query
      # parameter or a variable.
      {:ok, value, _content_type} ->
        {:ok, body, %{time_us: elapsed, target: Location.describe(target)},
         %{writes: [{target, value}]}}

      failure ->
        settle_failure(failure, limits, context)
    end
  end

  # An `answer` step (an Implementation of own steps) that
  # writes the response body sets the response's Content-Type as a body
  # step sets its own: from a second return value, or from what
  # `json.encode` / `xml.encode` returned.
  defp answer_type(
         {:ok, body, summary, %{writes: writes} = extras},
         result,
         %{in: :response_body, path: nil},
         %{answer?: true}
       ) do
    case answer_content_type(result) do
      nil ->
        {:ok, body, summary, extras}

      type ->
        {:ok, header} = Location.parse(%{"in" => "response_headers", "name" => "content-type"})

        {:ok, body, Map.put(summary, :content_type, type),
         %{extras | writes: writes ++ [{header, type}]}}
    end
  end

  defp answer_type(settled, _result, _target, _opts), do: settled

  defp answer_content_type({:ok, _value, {:encoded, :json, _type}}), do: "application/json"
  defp answer_content_type({:ok, _value, {:encoded, :xml, _type}}), do: "application/xml"
  defp answer_content_type({:ok, _value, type}) when is_binary(type), do: type
  defp answer_content_type(_result), do: nil

  defp settle_failure(result, limits, context) do
    case result do
      {:skip, reason} ->
        {:skip, reason}

      :timeout ->
        limit = Keyword.get(limits, :timeout_ms, Sandbox.timeout_ms())
        warn(context, "ran past its #{limit} ms limit and was stopped")
        {:error, :timeout, "the script ran past its #{limit} ms limit and was stopped"}

      :memory_limit ->
        warn(context, "went over its memory limit and was stopped")
        {:error, :script_error, "the script went over its memory limit and was stopped"}

      {:error, {kind, message}} when kind in [:lua, :crash] ->
        warn(context, "failed: #{message}")
        {:error, :script_error, message}

      {:error, {:result, message}} ->
        {:error, :invalid_result, message}

      {:error, {:unresolved_variable, message}} ->
        {:error, "unresolved_variable", message}

      # A raised `store.*` failure keeps the store's error type, so a try
      # catches it by name (`Script.StoreApi`).
      {:error, {:store_error, type, message}} ->
        {:error, type, message}

      # `fail(type, message, status)`: the error the script named, as a Fail
      # step's (`Plugins.Fail`): on purpose, so the error answer passes its
      # message and status on, and its status is On error's to answer with.
      {:error, {:script_fail, type, message, status}} ->
        {:error, type, message, %{status: status, on_purpose: true}}
    end
  end

  # `pipeline.call` (`Script.Sandbox.run_with_calls/5`): the runner's
  # handler (`Plugin.Provisional.Calls`) runs the pipeline on the
  # exchange as the step started it plus what earlier calls wrote, never
  # on the script's own edits to its tables; the script then reads what
  # the call left. Nil when the runner offers none (a test, a preview).
  defp calls(context, opts, mode) do
    case Calls.start(context) do
      nil -> nil
      handle -> calls(handle, context, opts, mode)
    end
  end

  defp calls(handle, context, opts, mode) do
    %{
      state: %{inner: handle, called?: false, current: nil, error: nil},
      run: fn name, acc, time_left_ms ->
        case Calls.call(acc.inner, name, time_left_ms) do
          {{:ok, %{current: current} = reply}, inner} ->
            body = if is_map(current), do: nil, else: current
            env = env(body, opts, called_context(context, reply), mode)

            env =
              env
              |> Map.take([:req, :res, :vars])
              |> Map.put(:result, Map.get(reply, :result))

            {{:ok, env}, %{acc | inner: inner, called?: true, current: current, error: nil}}

          {{:error, type, message}, inner} ->
            {{:error, message}, %{acc | inner: inner, called?: true, error: {type, message}}}
        end
      end
    }
  end

  # The context after a call: its view and, in a body phase, the content
  # type the callee left the body with.
  defp called_context(context, %{view: view} = reply) do
    context = Map.put(context, :view, view)

    case reply do
      %{content_type: content_type} -> Map.put(context, :content_type, content_type)
      _head_phase -> context
    end
  end

  # What the calls left joins the step's result: the runner goes on from
  # the exchange after them (`Calls.finish/2`), with the step's own write on
  # top; a body or a message the step did not replace is the one the calls
  # left. A script that stopped on a call's failure fails with the called
  # pipeline's error.
  defp after_calls(result, %{called?: true} = calls, whole_body?, body) do
    # The step's own body when it wrote the whole body; otherwise the one
    # the calls left.
    own = fn new_body -> if whole_body?, do: new_body end

    case result do
      # The script stopped on the call's failure (a Lua error it did not
      # catch); a limit that stopped it is its own.
      {:error, :script_error, _message} when calls.error != nil ->
        {type, message} = calls.error
        {:error, type, message}

      {:error, _type, _message} = error ->
        error

      {:error, _type, _message, _status} = error ->
        error

      {:skip, _reason} = skip when calls.current == nil ->
        skip

      {:skip, _reason} ->
        called_result(calls, nil, body, %{}, %{})

      {:ok, new_body, summary} ->
        called_result(calls, own.(new_body), body, summary, %{})

      {:ok, new_body, summary, extras} ->
        called_result(calls, own.(new_body), body, summary, extras)
    end
  end

  defp after_calls(result, _calls, _whole_body?, _body), do: result

  defp called_result(%{current: current} = calls, _own, body, summary, extras)
       when is_map(current) do
    extras = extras |> Calls.finish(calls.inner) |> Map.put(:called_message, current)
    {:ok, body, summary, extras}
  end

  # A body phase: the step's own whole body, else the one the last
  # successful call left, else the one the step got. A head phase: nil.
  defp called_result(calls, own, body, summary, extras) do
    new_body =
      cond do
        is_binary(own) -> own
        is_binary(calls.current) -> calls.current
        true -> body
      end

    {:ok, new_body, summary, Calls.finish(extras, calls.inner)}
  end

  # A body, a header or a query parameter takes a string; a variable any
  # JSON value, the response status a number (or its text).
  defp string_target?(nil), do: false
  defp string_target?(%{in: kind}) when kind in [:vars, :outer], do: false
  defp string_target?(%{in: :response_status}), do: false
  defp string_target?(_target), do: true

  # What the script reads (`Script.Lua.env/0`). With the exchange view, the
  # request and the response from it; the body of the step's own phase is
  # the one the phase hands over (nil in a head phase), with the content
  # type an earlier body step left. Without a view (a step that reads only
  # its own body), its own side alone.
  defp env(body, %{direction: direction} = opts, context, mode) do
    view = Map.get(context, :view)
    own = own_message(body, context, view && own_head(view, direction))

    {req, res} =
      case direction do
        :request -> {own, nil}
        :response -> {other_message(view), own}
      end

    %{
      req: req |> with_facts(view) |> with_allowed_methods(view, opts),
      res: res,
      own: own_key(direction),
      mode: mode,
      error: error_table(Map.get(context, :error)),
      # `tenant.var` / `tenant.secret`; the latter gives the reference text.
      tenant_vars: Map.get(context, :tenant_vars),
      allow_secret?: true,
      # `store.*`: the tenant's stores; writes skipped in a dry run.
      store: store_access(context)
    }
    |> Map.merge(exchange_tables(view))
  end

  # A pipeline test run's script uses the run's private store, and writes
  # to it (spec 067, `Store.Scope`).
  defp store_access(context) do
    scoped = Map.get(context, :store_tenant)

    case scoped || Map.get(context, :tenant_id) do
      tenant when is_binary(tenant) ->
        %{tenant_id: tenant, dry_run?: Map.get(context, :dry_run?) == true and is_nil(scoped)}

      _none ->
        nil
    end
  end

  # What the script reads of the exchange beyond its messages: the
  # variables (without the values written to Outer pipeline parameters, held in
  # them under `Location.outer_key/0`; a wrapper reads them as
  # `input`), the step outputs and the inputs of the call; empty without
  # a view.
  defp exchange_tables(nil), do: %{vars: %{}, steps: %{}, input: %{}, context: %{}}

  defp exchange_tables(view) do
    %{
      vars: Map.delete(view.vars || %{}, Location.outer_key()),
      steps: Map.get(view, :steps) || %{},
      input: Map.get(view, :input) || %{},
      context: Map.get(view, :context) || %{}
    }
  end

  # The request facts a template resolves (`${path}`, `${method}`,
  # `${request_id}`, `${timestamp}`, `${client_ip}`, `${client_cert.…}`,
  # `${caller.…}`), read from the same
  # request by the same function, so `req.path` is `${path}` at this step:
  # the path without the query, after any earlier Rewrite of it. A copy,
  # like the rest of `req`: a script that assigns to one changes nothing.
  # `req.path_params` holds the values the pipeline's path template
  # matched (`Pipelines.PathParams`), an empty table without one.
  defp with_facts(message, view) do
    request = view && Map.get(view, :request)

    Variables.request_facts()
    |> Enum.reduce(message, &Map.put(&2, &1, Variables.request_fact(&1, request)))
    |> Map.put(:path_params, (request && Map.get(request, :path_params)) || %{})
  end

  # `req.allowed_methods` (`Pipelines.AllowedMethods`), only for a script
  # that names it or reaches `req` in a way `Script.Reads` cannot follow:
  # the list matches the tenant's pipelines again, which a script that
  # never reads it must not pay for.
  defp with_allowed_methods(message, view, opts) do
    %{fields: fields, unknown: unknown} = reads(opts)

    if unknown or "req.allowed_methods" in fields do
      request = view && Map.get(view, :request)
      Map.put(message, :allowed_methods, ProxyReads.allowed_methods(request))
    else
      message
    end
  end

  # The error a catch or On error handles, as the script reads it (`err`).
  defp error_table(nil), do: nil

  defp error_table(error),
    do: error |> ProxyReads.error_map() |> Map.delete("pipeline_id")

  defp own_head(view, :request), do: view.request
  defp own_head(view, :response), do: view.response

  defp own_message(body, context, head) do
    headers = Location.headers(head)

    content_type =
      case Map.fetch(context, :content_type) do
        {:ok, value} when is_binary(value) or (is_nil(value) and is_binary(body)) -> value
        _none -> Map.get(headers, "content-type")
      end

    message = %{body: body, content_type: content_type}

    case head do
      nil -> message
      head -> Map.merge(message, %{headers: headers, query: query_of(head)})
    end
  end

  # The request as a response step reads it: as forwarded, with the body
  # when it was kept for the response.
  defp other_message(nil), do: %{}

  defp other_message(view) do
    headers = Location.headers(view.request)

    %{
      headers: headers,
      query: Location.query(view.request),
      body: view.request_body,
      content_type: Map.get(headers, "content-type")
    }
  end

  defp query_of(%{status: _}), do: nil
  defp query_of(head), do: Location.query(head)

  defp warn(context, what) do
    Logger.warning(
      "Script step #{Map.get(context, :step)} of pipeline #{inspect(Map.get(context, :pipeline_name))} " <>
        "(#{Map.get(context, :pipeline_id)}), tenant #{Map.get(context, :tenant_id)}, " <>
        "#{Map.get(context, :phase)}: the script #{what}"
    )
  end
end
