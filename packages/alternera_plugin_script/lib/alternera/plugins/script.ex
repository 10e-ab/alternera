defmodule Alternera.Plugins.Script do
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
  (key order kept), or with `req.json` / `res.json`, the body read through
  its JSON document (`Plugin.JsonDoc`) as lazy tables: the own side's,
  returned to its own whole body, is written as the edits that bring the
  document to it (`Script.JsonEdits`), the untouched bytes as they came,
  and a body held in a file is never read whole for a script that names
  only its `json`.

  Which bodies a step holds is decided from its text, once
  (`Script.Reads`): a step runs in its direction's body phase when it
  reads that body (`req.body` on the request, `res.body` on the response)
  or writes it, and in the head phase otherwise, holding no body; a
  response step that reads `req.body` has the request body kept until the
  response (`Plugin.Signature.keeps_request_body?/1`). Only a step that reads or writes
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
  (`Alternera.Plugin.check_content_type/1`) and the forwarder replaces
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
  `script_error` for the memory limit (the step's `memory_limit`,
  `Script.MemoryLimit`) and an error in the script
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

  use Alternera.Plugin,
    id: "script",
    docs: "script/docs/user.md",
    directional: true,
    streams: true,
    stoppable: true,
    # A spooled body of its own reaches it as the handle: a script run per
    # record reads it from the file in chunks (`Script.Lua`), any other
    # reads it whole first (`run/3`).
    own_body_handle: true,
    name: "Script",
    description:
      "Runs a Lua script on the body as a string and sends on the string it returns: for a change Transform's actions cannot express, on JSON, XML or any other body. It can also set named values in its outputs table, each written where its To row says.",
    settings: :cast,
    inline: true

  require Logger

  alias Alternera.Plugin.Body
  alias Alternera.Plugin.Error
  alias Alternera.Plugin.Host
  alias Alternera.Plugin.Inputs
  alias Alternera.Plugin.JsonDoc
  alias Alternera.Plugin.Location
  alias Alternera.Plugin.MediaType
  alias Alternera.Plugin.Provisional.Analysis
  alias Alternera.Plugin.Provisional.Calls
  alias Alternera.Plugin.Provisional.Reads, as: ProxyReads
  alias Alternera.Plugin.Provisional.SecretReads
  alias Alternera.Plugin.Provisional.StepHeap
  alias Alternera.Plugin.Provisional.Store
  alias Alternera.Plugin.Signature
  alias Alternera.Plugin.Targets
  alias Alternera.Plugin.Variables
  alias Alternera.Plugins.Script.DeclaredOutputs
  alias Alternera.Plugins.Script.Filter
  alias Alternera.Plugins.Script.LinkNames
  alias Alternera.Plugins.Script.LogText
  alias Alternera.Plugins.Script.Lua
  alias Alternera.Plugins.Script.MemoryLimit
  alias Alternera.Plugins.Script.Omit
  alias Alternera.Plugins.Script.Reads
  alias Alternera.Plugins.Script.Rename
  alias Alternera.Plugins.Script.Sandbox
  alias Alternera.Plugins.Script.Settings
  alias Alternera.Plugins.Script.Starter
  alias Alternera.Plugins.Script.StartingHeap

  @behaviour Alternera.Plugin.Provisional.Analysis
  @behaviour Alternera.Plugin.Provisional.Editing

  # A script that names no place (neither `target` nor `targets`) writes
  # its own body: in an Implementation of own steps, the response. So does
  # one whose To rows write the response.
  @impl Alternera.Plugin.Provisional.Analysis
  def produces_response?(settings) do
    (not Map.has_key?(settings, "target") and not Map.has_key?(settings, "targets")) or
      Analysis.rows_write_response?(settings)
  end

  @impl Alternera.Plugin.Provisional.Analysis
  def step_reads(settings) do
    case source_of(settings) do
      nil -> nil
      source -> Reads.analyse(source)
    end
  end

  @impl Alternera.Plugin.Provisional.Analysis
  def pipelines_called(settings), do: Reads.call_targets(source_of(settings) || "")

  @impl Alternera.Plugin.Provisional.Analysis
  def stores(settings), do: Reads.store_names(source_of(settings) || "")

  @impl Alternera.Plugin.Provisional.Analysis
  def own_heap?, do: true

  # Measured with `Plugin.Provisional.HeapPeak` on 9.6 MB of JSON
  # records, in the sandbox as it runs a call (`Script.Sandbox`):
  #
  #   * a script that hands the body on as a string, slices it, finds or
  #     matches in it, or rewrites it with `gsub` and a string: 1 to 5 times
  #     it (`..` and `string.rep` 3, `gsub` 4.6);
  #   * one that decodes it (`json.decode`, the `xml` table) and encodes it
  #     again: 1 to 5 when it reads or edits a few records (`json.decode`
  #     builds a table only when the script touches it, and `json.encode`
  #     writes an untouched one from its text, `Lua.decode_lazy/3`), 15 to
  #     19 when it edits every record (the tables of a body of records are
  #     about 6.5 times it, and the rest is garbage the collector has not
  #     yet freed); the factor covers the second;
  #   * one that runs the whole body through a Luerl string function built
  #     on a list of characters (`upper`, `lower`, `reverse`, or `gsub` with
  #     a function for its replacement): 27 to 51.
  #
  # The source decides which (`memory_factor/1`), so a script is claimed by
  # the heaviest thing it may do. The sandbox claims this much before it
  # runs (`Plugin.Host.claim_held_bytes/2`).
  #
  # A Full body script run per record (`Script.AutoStream`) never holds the
  # body as tables: on 10 and 50 MB of records it peaked at 4.2 and 4.7
  # times the body, whatever its source, so that run claims
  # `@record_factor`. When the body turns out not to suit it and the script
  # runs as written, that run claims the source's factor again.
  @string_factor 6
  @decoding_factor 22
  @char_list_factor 52
  @record_factor 6

  # On a body held in a file the run per record holds no copy of the body:
  # what it holds is a chunk it read, the outputs of that chunk, and the
  # records of one reset window (`Lua.reset_bytes/0` of text, plus the
  # record that crosses it, at most `Lua.record_allowance_bytes/0`) as
  # tables and the garbage their runs leave, each at most
  # `Lua.record_worst_factor/0` times its text. So it claims that window at
  # the worst factor, and the chunk three times (`file_claim_bytes/1`).
  @file_working_set 3 * Lua.file_chunk_bytes() +
                      (Lua.reset_bytes() + Lua.record_allowance_bytes()) *
                        Lua.record_worst_factor()

  # The most of a body held in a file that run holds at once: a chunk read,
  # a reset window of records and one record up to the ceiling.
  @file_window_bytes Lua.file_chunk_bytes() + Lua.reset_bytes() + Lua.record_ceiling_bytes()

  @decoding ["json.decode", "xml.", "req.json", "res.json"]
  @char_list ~r/\b(upper|lower|reverse)\s*\(|gsub\s*\([^\n]*\bfunction\b/

  @impl Alternera.Plugin
  def memory_factor(settings) do
    source = source_of(settings) || ""

    cond do
      Regex.match?(@char_list, source) -> @char_list_factor
      decodes?(source) -> @decoding_factor
      true -> @string_factor
    end
  end

  # A script that turns the body into Lua values: `json.decode`, the `xml`
  # table's parse, `req.json` / `res.json`.
  defp decodes?(source), do: String.contains?(source, @decoding)

  # A call whose body reaches the script as Lua values (a target that is
  # not a string) is decoded by the sandbox whatever the source says.
  defp claim_factor(_opts, :value), do: @decoding_factor

  defp claim_factor(opts, _mode),
    do:
      Map.get_lazy(opts, :source_claim_factor, fn -> memory_factor(%{"source" => opts.source}) end)

  # Only a call that builds the whole body as Lua values up front gets a
  # heap sized for it (`Script.Sandbox`): one that parses XML, or whose
  # body reaches it as values. `json.decode` builds only what the script
  # touches (`Lua.decode_lazy/3`) unless it is given `{lazy = false}` or
  # the text is small, and a call that keeps the body a string needs none.
  defp presize_heap(_opts, :value), do: true

  defp presize_heap(opts, _mode),
    do: Map.get_lazy(opts, :source_presize, fn -> source_presize(opts.source) end)

  # `:small_body` for a source with a `json.decode` that leaves the choice
  # to the size: the sandbox sizes the heap when the call takes in no more
  # than `Lua.eager_default_bytes/0`, which such a decode builds at once.
  defp source_presize(source) do
    cond do
      String.contains?(source, "xml.") or eager_decode?(source) -> true
      String.contains?(source, "json.decode") -> :small_body
      true -> false
    end
  end

  # `json.decode(s, {lazy = false})`, which builds every table up front,
  # written in the call; options passed in a variable are not seen, and
  # such a call runs without the pre-size, only slower.
  defp eager_decode?(source),
    do: Regex.match?(~r/json\.decode\s*\([^\n]*\blazy\s*=\s*false\b/, source)

  # A `tenant.var`/`tenant.secret` call with a name built at run time, or
  # `tenant` named where the calls cannot be read: `Reads.literal_names/1`
  # gives only the literal names.
  @impl Alternera.Plugin.Provisional.Analysis
  def tenant_vars_unseen?(settings) do
    case source_of(settings) do
      nil -> false
      source -> Reads.literal_names(source).dynamic or Reads.tenant_unseen?(source)
    end
  end

  # Where the declared named values and the script's `outputs.<name> =`
  # disagree, and a nudge to declare them (`Script.DeclaredOutputs`), and
  # names a simulation's run refuses.
  @impl Alternera.Plugin.Provisional.Analysis
  def warnings(settings), do: DeclaredOutputs.warnings(settings) ++ LinkNames.warnings(settings)

  # A declared named value renamed in the list (`Script.DeclaredOutputs`).
  @impl Alternera.Plugin.Provisional.Analysis
  def output_renames(before, later) do
    case DeclaredOutputs.renamed(before, later) do
      {old, new} -> [{"outputs", old, new}]
      nil -> []
    end
  end

  # Its script's reads of a renamed step, input, context value, variable or
  # store follow the rename (`Script.Rename`); `:unknown` when the script
  # cannot be shown to read the same with the new name.
  @impl Alternera.Plugin.Provisional.Analysis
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
  @impl Alternera.Plugin.Provisional.Editing
  def initial_settings(side) do
    %{"language" => "lua", "mode" => "full_body", "source" => Starter.default_source(side)}
  end

  @impl Alternera.Plugin.Provisional.Editing
  def starter(body, side, mode) do
    with {:ok, %{source: source, mode: mode}} <- Starter.starter(body, side, mode) do
      settings = %{"source" => source, "mode" => Atom.to_string(mode)}
      {:ok, %{settings: settings, source: source}}
    end
  end

  @impl Alternera.Plugin.Provisional.Editing
  def configuration_toggle?, do: true

  # Whether it streams is its mode, a choice the user makes; one that reads and
  # writes no body runs on the head instead.
  @impl Alternera.Plugin.Provisional.Editing
  def chooses_streaming?, do: true

  defp source_of(settings) do
    case Map.get(settings, "source", Map.get(settings, :source)) do
      source when is_binary(source) -> source
      _none -> nil
    end
  end

  @impl true
  def settings_opts(cast), do: cast |> Settings.opts() |> with_source_facts()

  # What a run's limits take from the source alone, found once when the
  # step is prepared: both are searches of the whole source, two of them
  # regular expressions, and cost a 2 KB script about 14 microseconds on
  # every call.
  defp with_source_facts({:ok, %{source: source} = opts}) when is_binary(source) do
    {:ok,
     Map.merge(opts, %{
       source_claim_factor: memory_factor(%{"source" => source}),
       source_presize: source_presize(source)
     })}
  end

  defp with_source_facts(result), do: result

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

  # The step's signature (`Plugin.Signature`), from its text
  # (`Script.Reads`), adding what the schema cannot say:
  #
  #   * the place the returned value goes when the settings name none (its
  #     direction's whole body, the response for an `answer` step), and
  #     beside a whole body its `Content-Type`, which the script may set;
  #   * its own body, read when the step runs on it (it reads or writes
  #     it), and in a response step the request body when it reads
  #     `req.body`, which keeps it until the response;
  #   * `reads_any` when it reads more than its own body and content type:
  #     its tables are the exchange (`Inputs.view/1`), with the variables
  #     and step outputs it names as reads, so a step that reads them
  #     follows the body step before it;
  #   * the tenant variables and secrets it names, as templates;
  #     `secret_references` when it names a secret, one built at run
  #     time, or `tenant` where the calls cannot be read; and
  #     `tenant_vars` when its text names `tenant` at all, so the runner
  #     loads the tenant's variables only for a script that can read them
  #     (`Reads.tenant_vars?/1`).
  @impl true
  def signature(settings, derived) do
    settings = Map.new(settings, fn {key, value} -> {to_string(key), value} end)

    with source when is_binary(source) <- source_of(settings),
         false <- String.trim(source) == "" do
      names = Reads.literal_names(source)

      derived = %{
        derived
        | templates: derived.templates ++ name_templates(names),
          secret_references: names.secret != [] or names.dynamic or Reads.tenant_unseen?(source),
          tenant_vars: Reads.tenant_vars?(source)
      }

      # Where the value goes needs a direction; settings without one (a
      # secret check of the source alone) still name their secrets.
      case Settings.place(settings) do
        {direction, access, target} ->
          placed(derived, settings, source, direction, access, target)

        :error ->
          derived
      end
    else
      _none -> derived
    end
  end

  defp placed(derived, settings, source, direction, access, target) do
    reads = Reads.analyse(source)
    own = %{in: Settings.own_body(direction), path: nil}
    base = Settings.base(direction)

    body_reads =
      [own]
      |> Enum.filter(fn _own -> Reads.reads_body?(reads, base) or target == own end)
      |> Kernel.++(
        if direction == :response and Reads.reads_body?(reads, "req"),
          do: [%{in: :request_body, path: nil}],
          else: []
      )

    any? = reads_any?(reads, target, direction)

    default =
      if Map.has_key?(settings, "target") or Map.has_key?(settings, "targets"),
        do: [],
        else: [target]

    %{
      derived
      | reads:
          derived.reads ++
            entries(body_reads) ++ if(any?, do: exchange_reads(reads), else: []),
        writes:
          derived.writes ++
            entries(Enum.reject(default, &is_nil/1)) ++ entries(type_write(target, access)),
        reads_any: any?
    }
  end

  defp entries(locations), do: Enum.map(locations, &%{location: &1, at: []})

  # A whole body the script returns may come with its content type: the
  # message's `Content-Type` header (a body step's becomes the body's,
  # `Plugin.CallAdapter`).
  defp type_write(%{in: body, path: nil}, access)
       when body == :request_body or (body == :response_body and access != :request),
       do: [content_type_header(body)]

  defp type_write(_target, _access), do: []

  # A constant name: its lower-case form written out (`Location.header/2`),
  # so no call lower-cases it.
  defp content_type_header(:request_body),
    do: %{in: :request_headers, name: "Content-Type", lower: "content-type"}

  defp content_type_header(:response_body),
    do: %{in: :response_headers, name: "Content-Type", lower: "content-type"}

  # The variables and step outputs the script reads, as reads: a step
  # output it names by its id and output, any other use of `steps` and the
  # variables as their parts.
  defp exchange_reads(reads) do
    steps =
      Enum.flat_map(reads.fields, fn field ->
        case String.split(field, ".", parts: 3) do
          ["steps", id, output] -> [%{location: steps_location(id, output), at: []}]
          ["steps", _id] -> [Signature.part_entry(:steps)]
          _other -> []
        end
      end)

    steps =
      if Map.get(reads, :steps_unknown), do: [Signature.part_entry(:steps) | steps], else: steps

    vars = if "vars" in reads.fields, do: [Signature.part_entry(:vars)], else: []
    Enum.uniq(steps ++ vars)
  end

  defp steps_location(id, output), do: %{in: :steps, id: id, output: output, key: nil, path: nil}

  # The tenant variables and secrets the script names as literals, as
  # references, so a save checks them as it checks a template's. A secret
  # is allowed on both sides: the script only ever gets the reference
  # text, which may feed a Request step's call; toward the client it goes
  # as `{{secret.NAME}}`, without the exchange's token
  # (`Pipelines.WireSecrets`).
  defp name_templates(%{plain: plain, secret: secret}) do
    Enum.map(plain, &"{{#{&1}}}")
    |> Kernel.++(Enum.map(secret, &"{{secret.#{&1}}}"))
    |> Enum.map(&%{text: &1, at: ["source"], secrecy: :secret, label: nil})
  end

  # Whether the script reads more than its own whole body and content
  # type, so its tables hold the exchange: one that writes elsewhere,
  # reads anything else, or reaches its message or the step outputs in a
  # way `Script.Reads` cannot follow.
  defp reads_any?(reads, target, direction) do
    base = Settings.base(direction)
    own_fields = ["#{base}.body", "#{base}.json", "#{base}.content_type"]

    not (target == %{in: Settings.own_body(direction), path: nil} and not reads.unknown and
           not Map.get(reads, :steps_unknown, false) and
           Enum.all?(reads.fields, &(&1 in own_fields)))
  end

  # A Full body script holds its body: it runs once on the whole of it
  # (`Plugin.CallAdapter.streams/2`).
  def stream_hold(%{records: true}), do: nil
  def stream_hold(_opts), do: "Full body mode: the script runs on the whole body"

  @doc """
  Whether a step returns in time wherever it runs (`use Alternera.Plugin`'s
  `inline:`): the script runs in a process of its own that its time left
  ends, but a pipeline it calls runs in the process that asked
  (`Script.Sandbox.run_with_calls/5`), so a source that names `pipeline` at
  all does not. One that does not name it gets no `pipeline.call`
  (`calls/3`), so a name it computes cannot reach one.
  """
  @spec inline?(map()) :: boolean()
  def inline?(%{source: source}) when is_binary(source), do: not names_pipeline?(source)

  def inline?(_opts), do: true

  defp names_pipeline?(source), do: String.contains?(source, "pipeline")

  @impl true
  def call(_inputs, %{source: nil}, _context), do: {:skip, :no_script}

  # A record script (`each`) on its body as it arrives: the filter
  # (`Script.Filter`). Held, it runs on the whole body as any script does,
  # which gives the same records and counts.
  def call(inputs, %{records: true} = opts, context) do
    phase = Map.get(context, :phase)

    if phase in [:request_body, :response_body] and Map.get(context, :body_held?) != true do
      context = Map.put(context, :view, view(inputs, opts))
      state = Filter.new(opts, env(nil, opts, context, :value), context)

      # No room now for what the step's Memory limit or Starting heap would reserve: said
      # here, before the head goes out, the runner holds the body and runs
      # the step on it, which waits for room as any held step does and can
      # fail with a status. A worker that finds none later cuts the body.
      case Filter.room(state) do
        :ok ->
          {:stream, [], {Filter, state}, []}

        {:error, _kind, message} ->
          warn(context, "does not stream: #{message}")
          {:error, :memory_limit, message}
      end
    else
      run(inputs, opts, context)
    end
  end

  def call(inputs, opts, context), do: run(inputs, opts, context)

  # The exchange the script's tables are made of: the view, for a script
  # that reads more than its own body (`reads_any?/3`); nil otherwise, its
  # own side alone.
  defp view(inputs, opts) do
    if reads_any?(reads(opts), target(opts), opts.direction), do: Inputs.view(inputs)
  end

  # Its own whole body, in a body phase; nil in a head phase. A body held
  # in a file comes as its handle (the `own_body_handle: true` trait):
  # `run/3` reads it whole unless the script runs per record from the
  # file.
  defp own_body(inputs, %{direction: direction}, context) do
    own = Settings.own_body(direction)

    if Map.get(context, :phase) == own do
      case Inputs.read(inputs, %{in: own, path: nil}) do
        {:ok, body} when is_binary(body) -> body
        {:ok, {:file, _path, _size} = file} -> file
        _none -> <<>>
      end
    end
  end

  # A body held in a file, read whole for a run that takes it as a string:
  # into the step's view too, where a script that reads the exchange whole
  # finds it.
  defp read_whole({:file, _path, _size} = file, context, direction) do
    body = Body.read(file)

    context =
      case Map.get(context, :view) do
        %{} = view -> Map.put(context, :view, Map.put(view, Settings.own_body(direction), body))
        _none -> context
      end

    {body, context}
  end

  defp read_whole(body, context, _direction), do: {body, context}

  # The JSON documents of the bodies the script reads as `req.json` /
  # `res.json` (`Plugin.Inputs.json_doc/2`: the one an earlier step kept,
  # or one built now, over the file for a body held in one, which is
  # never read whole for it): `:own` for its own body, `:request` for the
  # request body a response script reads. A body that is not there, is
  # empty or is not JSON has none, and the script finds `json` nil.
  defp json_docs(inputs, %{direction: direction} = opts, context, held) do
    reads = reads(opts)
    own = %{in: Settings.own_body(direction), path: nil}

    own_doc =
      if held not in [nil, <<>>] and Reads.reads_json?(reads, Settings.base(direction)),
        do: json_doc(inputs, own, context)

    request_doc =
      if direction == :response and Reads.reads_json?(reads, "req") and
           request_body?(context),
         do: json_doc(inputs, %{in: :request_body, path: nil}, context)

    %{}
    |> then(&if(own_doc, do: Map.put(&1, :own, own_doc), else: &1))
    |> then(&if(request_doc, do: Map.put(&1, :request, request_doc), else: &1))
  end

  defp request_body?(context) do
    case Map.get(context, :view) do
      %{request_body: body} -> body not in [nil, <<>>]
      _none -> false
    end
  end

  # The reasons `Inputs.json_doc/2` answers are what a body may well be
  # (none, empty, not JSON), for which the script finds `json` nil, so
  # they are noted at debug; a body file that cannot be read raises there
  # and fails the step as any other read does.
  defp json_doc(inputs, location, context) do
    case Inputs.json_doc(inputs, location) do
      {:ok, doc} ->
        doc

      {:error, reason} ->
        Logger.debug(
          "Script step #{inspect(Map.get(context, :step_id))}: no JSON document for " <>
            "#{Location.describe(location)}: #{reason}"
        )

        nil
    end
  end

  # The documents in the messages the script reads (`Script.Lua`'s
  # `json`), with whether what it returns is written to its own whole
  # body, where a returned `json` is written as edits; a body a kept
  # document indexes is not validated again by `json.decode`.
  defp with_docs(env, docs, direction, whole_body?) do
    own = own_key(direction)

    env
    |> Map.put(:body_target, whole_body?)
    |> put_doc(own, Map.get(docs, :own))
    |> then(&if(direction == :response, do: put_doc(&1, :req, Map.get(docs, :request)), else: &1))
  end

  defp put_doc(env, _side, nil), do: env

  defp put_doc(env, side, doc) do
    case Map.get(env, side) do
      %{} = message ->
        Map.put(env, side, Map.put(message, :json, doc))

      _none ->
        env
    end
  end

  # A returned `json` table with nothing changed leaves the body as it came,
  # unwritten. One with changes comes as the edited document
  # (`Script.Lua` applied the edits in the script's own process, within its
  # time and memory), which is the body to write (`Plugin.Location.write/3`
  # takes it as `JsonDoc.body/1`, a body edited over its file staying a
  # document the host writes out).
  defp json_edited({:ok, :json_unchanged, content_type}, body), do: {:ok, body, content_type}
  defp json_edited(result, _body), do: result

  # What the script returned, as the step's `body` output: a body edited
  # through its document is that body's text when it is in memory, and
  # none when it is held in a file.
  defp returned_value(result) do
    case returned(result) do
      %JsonDoc{} = doc ->
        case JsonDoc.body(doc) do
          text when is_binary(text) -> text
          _held -> nil
        end

      value ->
        value
    end
  end

  # Whether a Full body script run per record (`Script.AutoStream`) reads
  # its body from the file it is held in and writes its result to a file
  # of its own (`Script.Lua`'s `run_file_records/5`): in a body phase that
  # spools (`context.body_spool`), and for a script that reads no tenant
  # variable, whose secret reference the door would have to resolve or
  # unstamp in a body it sends from a file as it is.
  defp file_run?({:file, _path, _size}, auto, source, context) when auto != nil,
    do: Map.get(context, :body_spool) != nil and not String.contains?(source, "tenant")

  defp file_run?(_body, _auto, _source, _context), do: false

  # The script's own body for this run: `auto`, the Full body script's
  # streaming (set only for one that does not read its body through
  # `json`, never for a record script), the body (a body held in a file is
  # read whole here, in the step's process, unless the script runs per
  # record from the file or reads it only through its document,
  # `req.json` / `res.json`), and the body its message carries: nil for
  # one left in its file for `json` alone, which is no string the script
  # can read.
  defp body_for_run(held, docs, whole_body?, %{source: source} = opts, context) do
    text? = Reads.reads_body_text?(reads(opts), Settings.base(opts.direction))

    auto = auto_stream(held, docs, whole_body?, opts)

    {body, context} =
      cond do
        file_run?(held, auto, source, context) -> {held, context}
        Body.file?(held) and not text? -> {held, context}
        true -> read_whole(held, context, opts.direction)
      end

    env_body = if Body.file?(body) and auto == nil, do: nil, else: body
    {auto, body, env_body, context}
  end

  defp auto_stream(held, docs, whole_body?, opts) do
    auto = Map.get(opts, :auto_stream)

    if auto != nil and whole_body? and not Map.has_key?(docs, :own) and
         (Body.file?(held) or (is_binary(held) and byte_size(held) >= auto.min_bytes)),
       do: auto
  end

  # A record script (`each`) on its own whole body runs per element.
  defp with_records(env, opts, whole_body?) do
    if whole_body? and Map.get(opts, :records, false),
      do:
        env
        |> Map.put(:records, true)
        |> Map.put(:records_at, Map.get(opts, :records_at, []))
        |> Map.put(:hooks, Map.get(opts, :hooks, []))
        |> Map.put(:keep_head, Map.get(opts, :keep_head, false))
        |> Map.put(:records_as, Map.get(opts, :records_as))
        |> Map.put(:omit, Map.get(opts, :omit)),
      else: env
  end

  defp run_limits(context, opts, env) do
    context
    |> Map.get(:script_limits, [])
    |> Keyword.put_new(:claim_factor, claim_factor(opts, env.mode))
    |> Keyword.put_new(:presize_heap, presize_heap(opts, env.mode))
    |> Keyword.put_new(:memory_limit, Map.get(opts, :memory_limit))
    |> Keyword.put_new(:starting_heap_kib, Map.get(opts, :starting_heap_kib))
    # The tenant's script cache keeps the state.
    |> Keyword.put_new(:tenant_id, Map.get(context, :tenant_id))
    |> then(fn limits ->
      case Map.get(context, :time_left_ms) do
        ms when is_integer(ms) and ms > 0 -> Keyword.put_new(limits, :timeout_ms, ms)
        _none -> limits
      end
    end)
  end

  # One run of the script. The step's time left is the sandbox's wall
  # clock; `script_limits` in the context replaces the sandbox's heap and
  # time limits (a test's own).
  defp run(inputs, %{source: source, hash: hash} = opts, context) do
    held = own_body(inputs, opts, context)
    context = Map.put(context, :view, view(inputs, opts))
    target = target(opts)
    whole_body? = target == %{in: Settings.own_body(opts.direction), path: nil}
    docs = json_docs(inputs, opts, context, held)
    {auto, body, env_body, context} = body_for_run(held, docs, whole_body?, opts, context)

    env =
      env_body
      |> env(opts, context, if(string_target?(target), do: :string, else: :value))
      |> with_docs(docs, opts.direction, whole_body?)
      |> with_records(opts, whole_body?)

    limits = run_limits(context, opts, env)
    calls = calls(context, opts, env.mode)
    started = System.monotonic_time(:microsecond)
    {result, calls} = run_source({source, hash}, auto, env, limits, calls, context)
    elapsed = System.monotonic_time(:microsecond) - started

    {secret_read?, result} = split_secret_read(result)
    {values, result} = split_outputs(result)
    {result, counts} = record_counts(result)
    result = json_edited(result, body)

    result
    |> encoded_type(body)
    |> settle(opts, {target, whole_body?, body}, elapsed, limits, context)
    |> put_counts(counts)
    |> put_values(returned_value(result), values)
    |> mark_secret(secret_read?, target, opts)
    |> after_calls(calls)
  end

  # A Full body script that only maps its body's records runs per record
  # (`Script.AutoStream`), with the same result and no record counts; a
  # body that is no JSON array, whose records are large, or on which a
  # record changed what every record shares (`Script.Lua`), runs the
  # script as written, in the time the attempt left.
  #
  # On a body held in a file (`file_run?/4`) the run reads the file and
  # writes its result to a file of its own, and claims a fixed working set
  # instead of its factor times the body (`file_claim_bytes/1`); a record
  # larger than `Lua.record_allowance_bytes/0` claims its own run on top.
  # A run stopped at its time or memory limit leaves its file
  # half-written, removed here (`Plugin.Host.remove_body_spool/2`). When
  # the body does not suit it the body is read whole and the script runs
  # as written.
  defp run_source(original, auto, env, limits, calls, context \\ %{})

  defp run_source({source, hash}, nil, env, limits, calls, _context),
    do: source |> Sandbox.run_with_calls(hash, env, limits, calls) |> at_limit(env, limits)

  defp run_source(original, %{source: source, hash: hash}, env, limits, calls, context) do
    own = Map.get(env, env.own) || %{}
    file = Map.get(own, :body)
    started = System.monotonic_time(:millisecond)

    {records_env, auto_limits, spool} =
      records_run(env, file, limits, Map.get(context, :body_spool))

    ran =
      source
      |> Sandbox.run_with_calls(hash, records_env, auto_limits, calls)
      |> at_limit(records_env, auto_limits)

    case ran do
      {{:skip, _reason}, calls} ->
        spent = System.monotonic_time(:millisecond) - started
        body = if Body.file?(file), do: Body.read(file), else: file
        env = Map.put(env, env.own, Map.put(own, :body, body))
        run_source(original, nil, env, less_time(limits, spent), calls)

      {result, calls} ->
        if spool && not ok?(result), do: Host.remove_body_spool(elem(spool, 0), elem(spool, 1))
        {without_counts(result), calls}
    end
  end

  # A run stopped at its memory limit, with the limit it had: the step's
  # error says it, and a run per record and the script as written have
  # different ones.
  defp at_limit({:memory_limit, calls}, env, limits),
    do:
      {{:memory_limit, Sandbox.limit_bytes(env, limits), Sandbox.automatic_bytes(env, limits)},
       calls}

  defp at_limit(ran, _env, _limits), do: ran

  # The env and limits of a per-record run: on a body in memory at
  # `@record_factor`; on one held in a file with its spool and a fixed
  # claim.
  defp records_run(env, file, limits, spool_opts) do
    records_env =
      Map.merge(env, %{
        records: true,
        records_at: [],
        hooks: [],
        keep_head: false,
        records_as: nil,
        omit: Omit.none(),
        auto: true
      })

    limits = Keyword.put(limits, :presize_heap, false)

    case file do
      {:file, _path, size} ->
        spool = {spool_opts, Integer.to_string(System.unique_integer([:positive]))}
        records_env = Map.merge(records_env, %{body_file: file, body_spool: spool})

        limits =
          limits
          |> Keyword.put(:claim_bytes, file_claim_bytes(size))
          |> Keyword.put_new(:max_heap_words, file_heap_words(env))
          |> Keyword.put(:held_body_bytes, @file_window_bytes)

        {records_env, limits, spool}

      _in_memory ->
        {records_env, Keyword.put(limits, :claim_factor, @record_factor), nil}
    end
  end

  @doc """
  What a Full body script run per record claims on a body of `size`
  bytes held in a file: a fixed working set (a chunk read, the outputs it
  makes and the records of one reset window as tables, each up to
  `Lua.record_allowance_bytes/0`, at `Lua.record_worst_factor/0` times
  their text), never more than `@record_factor` times the body, today's claim
  on a body in memory.
  """
  @spec file_claim_bytes(non_neg_integer()) :: non_neg_integer()
  def file_claim_bytes(size), do: min(size * @record_factor, @file_working_set)

  # The heap limit of a run per record on a body held in a file
  # (`StepHeap.max_words/1`): sized by what the call takes in besides that
  # body (variables, step outputs, the other message's body) and the most
  # of the body it holds at once (`@file_window_bytes`). Sized by the file instead, a 50 MB
  # body would let one run grow to gigabytes on its fixed claim.
  defp file_heap_words(env) do
    without_body = Map.update!(env, env.own, &Map.delete(&1, :body))
    StepHeap.max_words(Sandbox.input_bytes(without_body) + @file_window_bytes)
  end

  defp ok?({:secret_read, result}), do: ok?(result)
  defp ok?({:outputs, _values, result}), do: ok?(result)
  defp ok?({:ok, _value, _type}), do: true
  defp ok?(_result), do: false

  defp less_time(limits, spent) do
    case Keyword.fetch(limits, :timeout_ms) do
      {:ok, ms} -> Keyword.put(limits, :timeout_ms, max(ms - spent, 1))
      :error -> limits
    end
  end

  defp without_counts({:secret_read, result}), do: {:secret_read, without_counts(result)}

  # The largest record of a run from a file stays (`largest_record_bytes`).
  defp without_counts({:ok, {:records, json, %{largest_record_bytes: n}}, content_type}),
    do: {:ok, {:records, json, %{largest_record_bytes: n}}, content_type}

  defp without_counts({:ok, {:records, json, _counts}, content_type}),
    do: {:ok, json, content_type}

  defp without_counts(result), do: result

  # Whether the script read a value from a store marked secret
  # (`Script.StoreApi`), beside its result.
  defp split_secret_read({:secret_read, result}), do: {true, result}
  defp split_secret_read(result), do: {false, result}

  # A script that read from a store marked secret may have put the value
  # anywhere it writes, so its record treats every place as the Store step
  # treats the one it read into (`Plugins.Store`): each variable, context
  # name and Outer pipeline parameter its target and To rows write is marked
  # secret (`header_vars`), and its `body` and `outputs` outputs are too
  # (`header_outputs`), so the execution record, the Changes record and
  # what a viewer, a replay or the assistant reads of it keep the
  # placeholder (`Pipelines.StepVars`). The step itself still gets and
  # writes the value. A header or body it writes is the exchange's, masked
  # by the tenant's rules for it, as a Store step's To row to one is.
  defp mark_secret(result, false, _target, _opts), do: result

  defp mark_secret({:ok, writes, summary}, true, target, opts),
    do: {:ok, writes, secret_summary(summary, target, opts)}

  defp mark_secret({:ok, writes, summary, extra}, true, target, opts),
    do: {:ok, writes, secret_summary(summary, target, opts), extra}

  defp mark_secret(result, true, _target, _opts), do: result

  defp secret_summary(summary, target, opts) do
    mark = Store.secret_mark()

    vars =
      for %{in: kind} = to <- [target | Enum.map(Map.get(opts, :outputs, []), & &1.to)],
          kind in [:vars, :context, :outer],
          into: %{},
          do: {Location.mark_key(to), mark}

    summary
    |> Map.put(:secret_outputs, true)
    |> Map.update(:header_vars, vars, &Map.merge(&1, vars))
    |> Map.put(:header_outputs, %{"body" => mark, "outputs" => mark})
  end

  defp returned({:ok, value, _content_type}), do: value
  defp returned(_result), do: nil

  # The named values the script set in `outputs` (`Script.Lua`), beside
  # what it returned.
  defp split_outputs({:outputs, values, result}), do: {values, result}
  defp split_outputs(result), do: {%{}, result}

  # A record script's result is the joined array plus its counts, which go
  # into the summary.
  defp record_counts({:ok, {:records, json, counts}, content_type}),
    do: {{:ok, json, content_type}, counts}

  defp record_counts(result), do: {result, nil}

  defp put_counts(result, nil), do: result
  defp put_counts({:ok, writes, summary}, counts), do: {:ok, writes, Map.merge(summary, counts)}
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

  # What the script returned, as writes: to its place, unless the settings
  # name it (`target_row?`: the SDK writes the `body` output through the
  # To list), and beside a whole body its content type, from a second
  # return value or from what `json.encode` / `xml.encode` made. A content
  # type goes with a body only: ignored for a header, a query parameter or
  # a variable. An `answer` step (an Implementation of own steps) that
  # writes the response body sets the response's Content-Type the same
  # way. A whole body returned as it came is not written again: a body
  # held in a file stays the file.
  defp settle(
         {:ok, value, content_type},
         opts,
         {target, whole_body?, body},
         elapsed,
         _limits,
         _context
       ) do
    write = returned_write(opts, target, whole_body?, value, body)
    type = type_of(content_type)

    typed? =
      whole_body? or
        (Map.get(opts, :answer?) == true and target == %{in: :response_body, path: nil})

    summary =
      elapsed
      |> settled_summary(target, whole_body?)
      |> typed_summary(content_type, typed?)

    type_write = if typed? and type, do: [{content_type_header(target.in), type}], else: []
    {:ok, write ++ type_write, summary}
  end

  defp settle({:memory_limit, bytes, automatic}, opts, _place, _elapsed, limits, context) do
    mib = MemoryLimit.mib_up(bytes)
    warn(context, "went over its memory limit (#{mib} MiB) and was stopped")
    limit = Keyword.get(limits, :memory_limit)
    mode = Map.get(opts, :mode, :full_body)
    {:error, :script_error, MemoryLimit.stopped(limit, bytes, mode, automatic)}
  end

  defp settle(failure, _opts, _place, _elapsed, limits, context),
    do: settle_failure(failure, limits, context)

  # The write of what the script returned, to its place (`settle/6`).
  # A body edited through `json` (`json_edited/2`) is written here even
  # under a target row: its `body` output is none for a body held in a
  # file (`returned_value/1`), so the row would have nothing to write, and
  # the SDK skips a row whose place the step wrote itself.
  defp returned_write(opts, target, whole_body?, value, body) do
    cond do
      target == nil -> []
      whole_body? and match?(%JsonDoc{}, value) -> [{target, value}]
      Map.get(opts, :target_row?, false) -> []
      whole_body? and value == body -> []
      true -> [{target, value}]
    end
  end

  defp settled_summary(elapsed, target, whole_body?) do
    cond do
      whole_body? -> %{time_us: elapsed}
      target == nil -> %{time_us: elapsed}
      true -> %{time_us: elapsed, target: Location.describe(target)}
    end
  end

  # The content type a typed result sets, and where it came from.
  defp typed_summary(summary, {:encoded, kind, type}, true),
    do: Map.merge(summary, %{content_type: type, content_type_from: "#{kind}.encode"})

  defp typed_summary(summary, type, true) when is_binary(type),
    do: Map.put(summary, :content_type, type)

  defp typed_summary(summary, _none, _typed?), do: summary

  defp type_of({:encoded, _kind, type}), do: type
  defp type_of(type) when is_binary(type), do: type
  defp type_of(_none), do: nil

  # What the script returned and the values it set in `outputs` are the
  # step's `body` and `outputs` (`Plugin.StepOutputs`), whatever its To
  # list takes of them. One that returned nothing but set `outputs` leaves
  # its place as it was and still hands them on. One that set nothing in
  # `outputs` hands on no `outputs`, so a row for all of them writes
  # nothing: an empty table is not a value to put anywhere.
  defp put_values(result, returned, outputs) do
    values =
      %{}
      |> then(&if(is_nil(returned), do: &1, else: Map.put(&1, "body", returned)))
      |> then(&if(outputs == %{}, do: &1, else: Map.put(&1, "outputs", outputs)))

    case result do
      _result when values == %{} -> result
      {:ok, writes, summary} -> {:ok, writes, summary, %{outputs: values}}
      {:skip, _reason} -> {:ok, [], %{}, %{outputs: values}}
      other -> other
    end
  end

  # A refused claim answered as the application answers its own
  # (`Plugin.Host.claim_refusal/2`).
  defp claim_refused(kind, message, phase) do
    {type, extras} = Map.pop!(Host.claim_refusal(kind, phase), :type)
    {:error, type, message, extras}
  end

  # The application had no room for what the call takes in
  # (`Plugin.Host.claim_held_bytes/2`): its load now, 503 with a
  # `Retry-After` for a request, or what the step loads could never fit, or
  # what its Memory limit lets it use could not (`:limit`): the step's own
  # fault, whatever the body, so no status of a body's or of the load's.
  defp settle_failure({:claim_refused, :limit, message}, _limits, context) do
    warn(context, "was not run: #{message}")
    {:error, :memory_limit, message}
  end

  defp settle_failure({:claim_refused, kind, message}, _limits, context) do
    warn(context, "was not run: #{message}")
    claim_refused(kind, message, Map.get(context, :phase))
  end

  defp settle_failure(result, limits, context) do
    case result do
      {:skip, reason} ->
        {:skip, reason}

      :timeout ->
        limit = Keyword.get(limits, :timeout_ms, Sandbox.timeout_ms())
        warn(context, "ran past its #{limit} ms limit and was stopped")
        {:error, :timeout, "the script ran past its #{limit} ms limit and was stopped"}

      # The message is the script's own `error()` text: cut and escaped
      # for the log, whole in the step's error.
      {:error, {kind, message}} when kind in [:lua, :crash] ->
        warn(context, "failed: #{LogText.safe(message)}")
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
      {:error, {:script_fail, type, message, status}} when is_integer(status) ->
        {:error, type, message, %{status: status, on_purpose: true}}

      {:error, {:script_fail, type, message, _no_status}} ->
        {:error, type, message, %{on_purpose: true}}
    end
  end

  # `pipeline.call` (`Script.Sandbox.run_with_calls/5`): the runner's
  # handler (`Plugin.Provisional.Calls`) runs the pipeline on the
  # exchange as the step started it plus what earlier calls wrote, never
  # on the script's own edits to its tables; the script then reads what
  # the call left. Nil when the runner offers none (a test, a preview).
  defp calls(context, opts, mode) do
    handle = if names_pipeline?(opts.source), do: Calls.start(context)
    if handle, do: calls(handle, context, opts, mode)
  end

  defp calls(handle, context, opts, mode) do
    %{
      state: %{inner: handle, called?: false, current: nil, error: nil},
      # The call as `Script.Lua` asks for it, with what the run read from
      # secret stores so far (`StoreApi.scrubbed/1`): the call's failure
      # becomes the step's (`after_calls/2`), scrubbed as the script's own.
      run: fn {name, inputs, scrubbed}, acc, time_left_ms ->
        case Calls.call(acc.inner, {name, inputs}, time_left_ms) do
          {{:ok, %{current: current} = reply}, inner} ->
            body = if is_map(current), do: nil, else: current
            env = env(body, opts, called_context(context, reply), mode)

            env =
              env
              |> Map.take([:req, :res, :vars])
              |> Map.put(:result, Map.get(reply, :result))

            {{:ok, env}, %{acc | inner: inner, called?: true, current: current, error: nil}}

          {{:error, type, message}, inner} ->
            error =
              {SecretReads.scrub_type(type, scrubbed), SecretReads.scrub(message, scrubbed)}

            {{:error, message}, %{acc | inner: inner, called?: true, error: error}}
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

  # What the calls left joins the step's result as `calls`: the runner goes
  # on from the exchange after them, the message or body as the calls left
  # it, with the step's own writes on top (`Plugin.CallAdapter`). A script
  # that stopped on a call's failure fails with the called pipeline's
  # error; one that returned nothing after a call that left something
  # still goes on from it.
  defp after_calls(result, %{called?: true} = calls) do
    case result do
      # The script stopped on the call's failure (a Lua error it did not
      # catch); a limit that stopped it is its own.
      {:error, :script_error, _message} when calls.error != nil ->
        {type, message} = calls.error
        {:error, type, message}

      {:error, _type, _message} = error ->
        error

      {:error, _type, _message, _extra} = error ->
        error

      {:skip, _reason} = skip when calls.current == nil ->
        skip

      {:skip, _reason} ->
        {:ok, [], %{}, %{calls: calls.inner}}

      {:ok, writes, summary} ->
        {:ok, writes, summary, %{calls: calls.inner}}

      {:ok, writes, summary, extra} ->
        {:ok, writes, summary, Map.put(extra, :calls, calls.inner)}
    end
  end

  defp after_calls(result, _calls), do: result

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

  @impl true
  def editor, do: Alternera.Plugins.Script.Editor

  # `script_error`, and the types the source's `fail(...)` calls name: a
  # quoted literal is read from the source (comments left out), any other
  # first argument is a type only the run knows (`:others`).
  @impl true
  def raises(%{"source" => source}) when is_binary(source) do
    calls =
      source
      |> without_comments()
      |> String.replace(~r/function\s+fail\s*\(/, "")
      |> then(&Regex.scan(~r/(?<![\w.:])fail\s*\(\s*(?:(["'])([^"'\n]*)\1\s*[,)])?/, &1))

    types =
      Enum.map(calls, fn
        [_call, _quote, type] -> if Error.valid_type?(type), do: type, else: :others
        [_call] -> :others
      end)

    Enum.uniq(["script_error", "memory_limit", "body_too_large" | types])
  end

  def raises(_settings), do: ["script_error", "memory_limit", "body_too_large"]

  # The literal statuses its `outputs.status = N` lines set (comments left
  # out), and `:others`: a script that writes the response may leave the
  # status alone or compute it. One that makes no response answers none.
  @impl true
  def responses(settings) when is_map(settings) do
    case {produces_response?(settings), Map.get(settings, "source")} do
      {false, _source} ->
        []

      {true, source} when is_binary(source) ->
        literal =
          source
          |> without_comments()
          |> then(&Regex.scan(~r/(?<![\w.:])outputs\.status\s*=\s*(\d{3})(?![\w.])/, &1))
          |> Enum.map(fn [_line, digits] -> String.to_integer(digits) end)
          |> Enum.filter(&(&1 in 100..599))

        Enum.uniq(Enum.sort(literal) ++ [:others])

      {true, _none} ->
        [:others]
    end
  end

  def responses(_settings), do: []

  # A Lua comment (`--` to the line's end, `--[[ … ]]`, `--[==[ … ]==]`)
  # removed; a string literal ('…', "…", `[[ … ]]`) kept whole, so a `--`
  # inside one starts no comment.
  @lua_comment_or_string ~r/("(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*'|\[(=*)\[.*?\]\2\])|--\[(=*)\[.*?\]\3\]|--[^\n]*/s

  defp without_comments(source) do
    Regex.replace(@lua_comment_or_string, source, fn
      whole, string, _string_level, _comment_level when string != "" -> whole
      _comment, _string, _string_level, _comment_level -> ""
    end)
  end

  @impl true
  def describe(settings), do: Settings.describe(settings)

  @impl true
  def installation_schema, do: [MemoryLimit.installation_field()]

  @impl true
  def settings_schema do
    [
      %{
        key: "direction",
        type: :direction,
        required: true,
        allows: [:request, :response, :answer],
        description:
          "When the script runs: on the request, where it reads the request and the variables, or on the response, where it reads the response too. An Implementation's (answer) runs on the request, and its returned value goes to the response its flow makes."
      },
      %{
        key: "language",
        configurable: false,
        type: :enum,
        required: false,
        default: "lua",
        values: Settings.languages(),
        description: "The script's language; `lua` (Lua 5.3) when absent."
      },
      %{
        key: "source",
        configurable: false,
        type: :string,
        required: false,
        max_length: Settings.max_source_bytes(),
        description:
          "The script, at most #{div(Settings.max_source_bytes(), 1024)} KiB; it must compile. It reads `req`, the request, and in After `res`, the response: each has `headers` (lower-case names), `body` (a string, nil when not held) and `content_type`, and `req` has `query` and the request facts a template reads: `path` (`${path}`, no query, after any earlier Rewrite), `method`, `request_id`, `timestamp` (Unix seconds, a number), `client_ip` and `client_cert` (a reverse site's verified client certificate, a table of `subject`, `issuer`, `common_name`, `sans`, `serial`, `fingerprint` and `not_after`, nil without one) and `caller` (the signed-in caller, a table of `id`, `name`, `method`, `subject`, `issuer`, `groups` and `scopes`, each left out when it has none, nil for an anonymous caller); assigning to any of these changes nothing; `vars` holds this pipeline's variables (each pipeline has its own), and in a catch or On error `err` the error it handles; it may set named values in its global `outputs` table (`outputs.order_id = 42`) for `targets` outputs rows. It returns what goes to `target`: a string for a body, a header or a query parameter, any JSON value for a variable; nil leaves it unchanged, anything else fails the step. A body target is the whole body, never a path in it. For a body target, a second return value, a string, replaces the Content-Type header (`return json.encode(v), \"application/json\"`); without one the header stays, unless the body is exactly what `json.encode` or `xml.encode` returned: it then becomes application/json or application/xml, when the header is not already of that kind; for any other target it is ignored. The bodies the step holds follow from what its text reads. JSON goes through `json.decode(req.body)` and `json.encode(value)`, XML through `xml.decode(res.body)` (an element tree of name, attrs and children; a DOCTYPE is refused) and `xml.encode(tree)`, with `xml.find`, `xml.findall`, `xml.text`, `xml.attr`, `xml.element` and `xml.totable`. `pipeline.call(\"<name>\", inputs)` runs another pipeline of the tenant on the exchange, with `inputs` (an optional table) as its `input`, and returns its result (what its Return step names, or what its last producing step made), or true when it has none; its failure is the step's. In a called pipeline the global `input` holds the inputs its caller passed. Each call has the step's timeout (default 10 s) and a memory limit (`memory_limit`); an error or a limit fails the step. Without a source the step does nothing."
      },
      %{
        key: "mode",
        configurable: false,
        type: :enum,
        required: false,
        values: Settings.modes(),
        description:
          "`stream`: a record script, whose `each` is called per element of the body's array as it arrives, so the body is never held whole; `full_body`: the script runs once on the whole body, held for it. Absent, the source's: `stream` when it defines `each`. A source that does not match its mode is refused."
      },
      MemoryLimit.schema_field(),
      StartingHeap.schema_field(),
      %{
        key: "outputs",
        configurable: false,
        type: :list,
        required: false,
        max_items: DeclaredOutputs.max(),
        item_label: "entry",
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
      store: store_access(context),
      # `resources.get`: the exchange's own tenant (`Script.ResourcesApi`).
      resources: resources_access(context)
    }
    |> Map.merge(exchange_tables(view))
  end

  # A pipeline test run's script uses the run's private store, and writes
  # to it (`store_private?`); a request in an environment uses that
  # environment's stores (`store_tenant`); a preview or a dry run writes
  # nothing.
  defp store_access(context) do
    private? = Map.get(context, :store_private?) == true

    case Map.get(context, :store_tenant) || Map.get(context, :tenant_id) do
      tenant when is_binary(tenant) ->
        %{tenant_id: tenant, dry_run?: Map.get(context, :dry_run?) == true and not private?}

      _none ->
        nil
    end
  end

  defp resources_access(context) do
    case Map.get(context, :tenant_id) do
      tenant when is_binary(tenant) ->
        %{tenant_id: tenant, dry_run?: Map.get(context, :dry_run?) == true}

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
  # `${client.…}`), read from the same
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
