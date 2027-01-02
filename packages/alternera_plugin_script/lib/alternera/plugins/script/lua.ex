defmodule Alternera.Plugins.Script.Lua do
  @moduledoc """
  The Lua side of the Script plugin, on Luerl (Lua 5.3 in pure Erlang):
  the prepared state a script runs in, the helpers it gets, and the
  conversion of JSON into Lua values and back behind `json.decode` and
  `json.encode`.

  ## The prepared state

  `prepare/1` builds, once per script (`Script.Cache` keeps it):
  `:luerl.init/0`, the globals removed (`removed_globals/0`), the helpers
  installed, and the script's chunk loaded. A Luerl state is an immutable
  term, so every call starts from the prepared one and the state a call
  leaves behind is dropped with the process that ran it: a global one call
  sets is gone for the next, and one tenant's data is never in another's
  state.

  ## What a call gets and gives back

  `run/3` sets three globals before the chunk runs, from the exchange the
  step sees (`t:env/0`): `req`, the request, and `res`, the response (nil
  in a request step), each a table of `headers` (names in lower case, a
  repeated header's values joined with ", "), `body` (a Lua string, nil
  when the body is not held), `content_type` (or nil) and, for `req`,
  `query` (parameters by name, repeated ones joined) and `json`, the body
  read through its document when the message carries one (`json_root/4`:
  lazy tables over the document's text, a returned own `json` written as
  edits by `Script.JsonEdits`); and `vars`, the
  pipeline's own variables as JSON values; and `steps`, the outputs the
  earlier steps of the pipeline left (`Plugin.StepOutputs`), read only:
  `steps["id"].body`, `.status`, `.headers[name]`, `.outputs[name]`, nil
  for a step that did not run. Luerl strings are Erlang binaries,
  so a body's bytes go through unchanged, and it is never decoded for the
  script: JSON is the script's own business, through `json.decode` and
  `json.encode`, and XML through the `xml` table. A script changes none of
  them: what it returns is what is written.

  For a string target (`:string`: a whole body, a header, a query
  parameter) the chunk must return a string, written byte for byte, or
  nothing; a second value, a string, is the message's new `Content-Type`
  (`return json.encode(v), "application/json"`). For a value target
  (`:value`: a variable) it may return any value JSON holds,
  read back with `from_lua/4`. Either way a second value, a string, is
  handed back as a content type; `Plugins.Script` uses it for a body
  target and ignores it for any other.

  ## JSON in Lua

  | JSON | Lua |
  |---|---|
  | object | table with string keys, metatable `json.object` |
  | array | table with keys 1..n, metatable `json.array` |
  | string, number, true, false | string, number (64-bit integer or float), boolean |
  | null | `json.null`, a sentinel table that is not nil |

  The metatables mark what a table was, so `{}` and `[]` survive the round
  trip. Key order is not kept by Lua tables, so the order of every object
  this module builds (from `json.decode`, from `obj`) is
  kept beside the state (`:luerl.put_private/3`, keyed by the table) and
  written back first; keys a script adds come after, in Luerl's order. A
  key that appears twice in a JSON object keeps its first value. Luerl
  collects garbage only when asked, and `collectgarbage` is removed, so a
  table reference stays the same table for the whole call.

  A table without a marker (a plain Lua constructor) is an array when its
  keys are exactly 1..n, and an object otherwise; an empty one is an
  object. Number keys of an object are written as strings. One written
  with constant names only, `{ id = 1, note = nil }`, keeps them in
  written order, and JSON gets null for a name without a value
  (`written_tables/2`).

  ## Helpers

    * `obj(k1, v1, k2, v2, ...)`: an object, keys in argument order; a nil
      value is JSON null and its key is kept, an `omit_blank` one leaves
      the key out.
    * `arr(...)`: an array of the arguments (nil is null, `omit_blank`
      left out); `arr()` is `[]`.
    * `blank(v)`: true for nil, `json.null` and a string that is empty or
      only whitespace (space, tab, CR, LF, FF, VT).
    * `omit_blank(v)`: `v`, or for a blank one a marker `obj`, `arr` and a
      table written with names leave out; anywhere else it is an error, so it never turns into a
      value by accident.
    * `map(list, fn)`: an array of `fn(element, index)` over 1..n of
      `list`; an element for which `fn` returns nil is left out.
    * `fail(type, message, status)`: ends the script and fails its step
      with that error, as a Fail step does (`Plugins.Fail`): `type` a
      slug (`Plugin.Error.valid_type?/1`, `failed` when nil), `message`
      text of at most 2000 bytes (`failed on purpose` when nil), `status`
      a number in 100..599 or nil. It raises `{:script_fail, type,
      message, status}`, which `run/3` and the record calls return as
      `{:error, {:script_fail, ...}}`; arguments it cannot take are an
      ordinary error in the script.
    * `json.null`, `json.decode(s)`, `json.encode(v)`.
    * `xml.decode(s)`, `xml.encode(node, opts)`, `xml.element(name, attrs,
      children)`, `xml.find(node, path)`, `xml.findall(node, path)`,
      `xml.text(node)`, `xml.attr(node, name)`, `xml.totable(node, opts)`.
      An element is an object of `name`, `attrs` (an object, attribute
      order kept like `obj`'s) and `children` (an array of elements and
      strings), built by `to_lua/3` from `Script.Xml.decode/1`'s tree; the
      writer, `xml.text` and `xml.totable` read it back with `from_lua/4`
      (its string budget is the string cap) and hand it to `Script.Xml`.
      `find` and `findall` walk the tables themselves, so what they return
      is part of the tree, and a change to it is a change to the tree.

  Luerl and the helpers return 64-bit integers and floats as Erlang
  integers and floats, and strings as binaries, so numbers and strings are
  handed to `Jason` unchanged.
  """

  require Logger
  require Record

  alias Alternera.Plugin.Body
  alias Alternera.Plugin.Error, as: PluginError
  alias Alternera.Plugin.Host
  alias Alternera.Plugin.JsonArrayStream
  alias Alternera.Plugin.JsonDoc
  alias Alternera.Plugin.JsonPath
  alias Alternera.Plugin.Location
  alias Alternera.Plugin.Provisional.Reads
  alias Alternera.Plugin.Variables
  alias Alternera.Plugins.Script.Helpers
  alias Alternera.Plugins.Script.JsonEdits
  alias Alternera.Plugins.Script.JsonLevel
  alias Alternera.Plugins.Script.JsonPathSeek
  alias Alternera.Plugins.Script.Limits
  alias Alternera.Plugins.Script.Omit
  alias Alternera.Plugins.Script.ResourcesApi
  alias Alternera.Plugins.Script.StoreApi
  alias Alternera.Plugins.Script.Xml
  alias Alternera.Plugins.Script.XmlRecordStream
  alias Jason.OrderedObject

  # A record script's state goes back to the one after its setup every
  # this many records (`records_per_reset/0`): few enough that the store
  # of tables Luerl never frees stays small for the collector to copy,
  # many enough that the reset, a map swap, costs nothing beside them.
  @records_per_reset 50

  # ... or once this much record text has gone through it since the last
  # reset (`reset_bytes/0`), whichever comes first: a record's tables, and
  # the garbage its run leaves, are some multiple of its text, so a count
  # alone lets fifty large records pile up fifty times what one costs.
  @reset_bytes 64 * 1024

  # A Full body script run per record (`Script.AutoStream`) runs whole
  # instead when the elements in the first `@auto_sample_bytes` of its
  # body average more than this many bytes: on large records a lazy
  # `json.decode` builds only the parts the script reads, which a record
  # handed to `each` whole does not.
  @auto_max_record_bytes 1_024
  @auto_sample_bytes 64 * 1024

  # A body held in a file is read in chunks of this size by a script run
  # per record (`run_file_records/5`), and a record over the ceiling runs
  # the script as written (`Plugins.Script`'s claim covers the records up
  # to it, `record_ceiling_bytes/0`).
  @file_chunk_bytes 64 * 1024
  @record_ceiling_bytes 256 * 1024

  # What one record's run costs, at most, in times its text: measured with
  # `Plugin.Provisional.HeapPeak` on 64 KB records, nested objects a
  # script reads all of came to 70 (eager or lazy alike), wide flat ones
  # to 47, one mostly a single string to 6. A record over the allowance
  # claims its own run at this factor beside the step's fixed claim
  # (`Plugins.Script`'s `file_claim_bytes/1`), and gives it back after.
  @record_worst_factor 70
  @record_allowance_bytes 64 * 1024

  Record.defrecordp(:table, Record.extract(:table, from_lib: "luerl/include/luerl.hrl"))
  Record.defrecordp(:luerl, Record.extract(:luerl, from_lib: "luerl/include/luerl.hrl"))
  Record.defrecordp(:tstruct, Record.extract(:tstruct, from_lib: "luerl/include/luerl.hrl"))

  # The globals a script does not get: luerl_sandbox's list (io, file, os,
  # package, require, load, loadfile, loadstring, dofile) plus what can
  # print to the node's console, inspect or change the VM, or serialize a
  # function. `string.dump` goes with the `string` table every string's
  # metatable points at, so `("x"):dump()` is gone too.
  # `os` goes whole, and `Script.LuaOs` (through `Helpers.install/1`) sets
  # a new one holding only `date`, `time`, `difftime` and `clock`.
  @removed_globals [
    ["io"],
    ["file"],
    ["os"],
    ["package"],
    ["require"],
    ["load"],
    ["loadfile"],
    ["loadstring"],
    ["dofile"],
    ["print"],
    # Luerl's own: writes its arguments to the node's standard output.
    ["eprint"],
    ["debug"],
    ["collectgarbage"],
    ["string", "dump"]
  ]

  # Deeper than this, a table is taken to contain itself.
  @max_depth 512

  # How deep `json.decode(s, {lazy = false})` builds tables; half of the
  # above, so a script can put what it read inside tables of its own.
  @eager_max_depth 256

  # The `xml` table: `Script.Xml` does the parsing and writing.
  @xml_helpers [
    {"decode", &__MODULE__.lua_xml_decode/2},
    {"encode", &__MODULE__.lua_xml_encode/2},
    {"element", &__MODULE__.lua_xml_element/2},
    {"find", &__MODULE__.lua_xml_find/2},
    {"findall", &__MODULE__.lua_xml_findall/2},
    {"text", &__MODULE__.lua_xml_text/2},
    {"attr", &__MODULE__.lua_xml_attr/2},
    {"totable", &__MODULE__.lua_xml_totable/2}
  ]

  @markers :json_markers
  @lazy :json_lazy
  @shared :json_shared
  @order :json_order
  # The arrays of small records built a record at a time until they are
  # touched often enough to build whole (`touch_batch/5`).
  @batches :json_batches
  # `req.json` / `res.json` (`json_root/4`): the body documents by side,
  # the tables built from a document's text with where they came from
  # (`Script.JsonEdits` reads them back to write only what changed), each
  # side's root table, and the body texts a document already validated,
  # which `json.decode` does not check again.
  @docs :json_docs
  @origins :json_origins
  # The positions a level built from a document found: an object's members
  # `[{key, span}]`, an array's element spans, by table, so the diff walks
  # no level a second time (`level_spans/2`).
  @level_spans :json_level_spans
  # The large arrays of a document built an element at a time
  # (`partial_index/4`): by table, `{side, start, length, count}` and the
  # elements built so far by index.
  @partial :json_partial
  @roots :json_roots
  @validated :json_validated
  # Whether what the call returns is written to its own whole body, the
  # one place a returned `json` table is written as edits of its document.
  @body_target :json_body_target
  @pipeline_call :pipeline_call
  @encoded :encoded
  @own :own_message
  @incoming :incoming_content_type
  @tenant_vars :tenant_vars

  # The strings `json.encode` and `xml.encode` returned last in a call, so
  # a body returned without a content type can be told apart from one the
  # script wrote itself (`encoded_by/2`).
  @max_encoded 8

  @typedoc "A script ready to run: plain Erlang terms, safe to keep in ETS."
  @type prepared :: %{state: tuple(), chunk: term(), markers: markers()}

  @type markers :: %{
          null: tuple(),
          omit: tuple(),
          object_mt: tuple(),
          array_mt: tuple(),
          lazy_object_mt: tuple(),
          lazy_array_mt: tuple()
        }

  @typedoc """
  A message a script reads: headers and query parameters by name (strings),
  the body and its content type, each nil when there is none. The request
  also carries the facts a template resolves (`path`, `method`,
  `request_id`, `timestamp`, `client_ip`; `Variables.request_fact/2`),
  the values of the pipeline's path template (`path_params`,
  `Pipelines.PathParams`) and, when the script reads it, `allowed_methods`
  (`Pipelines.AllowedMethods`). A mock's response script reads its
  stored response with its `status` (`Testing.MockScript`).
  """
  @type message :: %{
          optional(:headers) => %{String.t() => String.t()},
          optional(:query) => %{String.t() => String.t()},
          optional(:body) => binary() | nil,
          optional(:content_type) => String.t() | nil,
          optional(:status) => 100..599,
          optional(:path) => String.t(),
          optional(:method) => String.t(),
          optional(:request_id) => String.t(),
          optional(:timestamp) => integer(),
          optional(:client_ip) => String.t(),
          optional(:client_cert) => map(),
          optional(:caller) => map(),
          optional(:path_params) => %{String.t() => String.t()},
          optional(:allowed_methods) => [String.t()]
        }

  @typedoc """
  What a call gets: the request, the response (nil before there is one),
  the variables, whether the result is a string (`:string`) or any
  JSON value (`:value`), and which message is the step's own (`own`,
  whose content type an encoded body is compared with).
  """
  @type env :: %{
          required(:req) => message(),
          required(:res) => message() | nil,
          required(:vars) => map(),
          required(:mode) => :string | :value | :response,
          optional(:own) => :req | :res,
          optional(:error) => map() | nil,
          optional(:steps) => map(),
          optional(:input) => map(),
          optional(:context) => map(),
          optional(:call) => %{pid: pid(), ref: reference()} | nil,
          optional(:tenant_vars) => TenantVars.scope() | nil,
          optional(:allow_secret?) => boolean(),
          optional(:records) => true | :xml,
          optional(:records_at) => [String.t()],
          optional(:hooks) => [String.t()],
          optional(:keep_head) => boolean(),
          optional(:records_as) => nil | String.t() | :root,
          optional(:auto) => boolean(),
          optional(:head_object) => OrderedObject.t()
        }

  @doc "The global paths a script's state does not have."
  @spec removed_globals() :: [[String.t()]]
  def removed_globals, do: @removed_globals

  @doc """
  Parses `source` without running it. `:ok`, or `{:error, message}` naming
  the line (`line 3: syntax error before: end`).
  """
  @spec check(String.t()) :: :ok | {:error, String.t()}
  def check(source) when is_binary(source) do
    case compile(source) do
      {:ok, _chunk} -> :ok
      {:error, errors, _warnings} -> {:error, compile_message(errors)}
    end
  end

  @doc "Builds the prepared state for `source`: sandboxed, helpers in, chunk loaded."
  @spec prepare(String.t()) :: {:ok, prepared()} | {:error, String.t()}
  def prepare(source) when is_binary(source) do
    st = Enum.reduce(@removed_globals, :luerl.init(), &remove_global/2)

    st =
      Enum.reduce(Limits.guarded(), st, fn {path, guard}, st ->
        {guard, st} = :luerl.encode(guard, st)
        {:ok, st} = :luerl.set_table_keys(path, guard, st)
        st
      end)

    {gmatch, st} = :luerl.encode(&__MODULE__.lua_gmatch/2, st)
    {:ok, st} = :luerl.set_table_keys(["string", "gmatch"], gmatch, st)

    {null, st} = :luerl_heap.alloc_table([{"__name", "json.null"}], st)
    {null_mt, st} = :luerl_heap.alloc_table([{"__name", "json.null"}], st)
    {tostring, st} = :luerl.encode(&__MODULE__.lua_null_tostring/2, st)
    {:ok, st} = :luerl.set_table_key(null_mt, "__tostring", tostring, st)
    st = :luerl_heap.set_metatable(null, null_mt, st)
    {object_mt, st} = :luerl_heap.alloc_table([{"__name", "json.object"}], st)
    {array_mt, st} = :luerl_heap.alloc_table([{"__name", "json.array"}], st)
    # What a lazily decoded table has until it is built (`decode_lazy/3`):
    # the marker's name and the hooks that build it.
    {hooks, st} = lazy_hooks(st)
    {lazy_object_mt, st} = :luerl_heap.alloc_table([{"__name", "json.object"} | hooks], st)
    {lazy_array_mt, st} = :luerl_heap.alloc_table([{"__name", "json.array"} | hooks], st)
    # What `omit_blank` returns for a blank value: `obj` and `arr` leave it
    # out, and reading it anywhere else is an error (`decode/4`).
    {omit, st} = :luerl_heap.alloc_table([{"__name", "omit_blank"}], st)

    markers = %{
      null: null,
      omit: omit,
      object_mt: object_mt,
      array_mt: array_mt,
      lazy_object_mt: lazy_object_mt,
      lazy_array_mt: lazy_array_mt
    }

    {decode, st} = :luerl.encode(&__MODULE__.lua_json_decode/2, st)
    {encode, st} = :luerl.encode(&__MODULE__.lua_json_encode/2, st)

    {json, st} =
      :luerl_heap.alloc_table(
        [{"null", null}, {"decode", decode}, {"encode", encode}, {"object", object_mt}] ++
          [{"array", array_mt}],
        st
      )

    {xml, st} =
      Enum.reduce(@xml_helpers, {[], st}, fn {name, fun}, {entries, st} ->
        {fun, st} = :luerl.encode(fun, st)
        {[{name, fun} | entries], st}
      end)

    {xml, st} = :luerl_heap.alloc_table(Enum.reverse(xml), st)

    {call, st} = :luerl.encode(&__MODULE__.lua_pipeline_call/2, st)
    {pipeline, st} = :luerl_heap.alloc_table([{"call", call}], st)

    {tenant_var, st} = :luerl.encode(&__MODULE__.lua_tenant_var/2, st)
    {tenant_secret, st} = :luerl.encode(&__MODULE__.lua_tenant_secret/2, st)
    {tenant, st} = :luerl_heap.alloc_table([{"var", tenant_var}, {"secret", tenant_secret}], st)

    st =
      [
        {"json", json},
        {"xml", xml},
        {"pipeline", pipeline},
        {"tenant", tenant},
        {"obj", &__MODULE__.lua_obj/2},
        {"arr", &__MODULE__.lua_arr/2},
        {"map", &__MODULE__.lua_map/2},
        {"stream", &__MODULE__.lua_stream/2},
        {"merge", &__MODULE__.lua_merge/2},
        {"blank", &__MODULE__.lua_blank/2},
        {"omit_blank", &__MODULE__.lua_omit_blank/2},
        {"fail", &__MODULE__.lua_fail/2}
      ]
      |> Enum.reduce(st, fn {name, value}, st ->
        {value, st} = if is_function(value), do: :luerl.encode(value, st), else: {value, st}
        {:ok, st} = :luerl.set_table_keys([name], value, st)
        st
      end)
      |> then(&:luerl.put_private(@markers, markers, &1))
      |> then(&:luerl.put_private(@order, %{}, &1))
      |> then(&:luerl.put_private(@pipeline_call, nil, &1))
      |> then(&:luerl.put_private(@encoded, [], &1))
      |> then(&:luerl.put_private(@own, nil, &1))
      |> then(&:luerl.put_private(@incoming, nil, &1))
      |> then(&:luerl.put_private(@tenant_vars, nil, &1))
      |> then(&:luerl.put_private(@lazy, %{}, &1))
      |> then(&:luerl.put_private(@docs, %{}, &1))
      |> then(&:luerl.put_private(@origins, %{}, &1))
      |> then(&:luerl.put_private(@level_spans, %{}, &1))
      |> then(&:luerl.put_private(@partial, %{}, &1))
      |> then(&:luerl.put_private(@roots, %{}, &1))
      |> then(&:luerl.put_private(@validated, [], &1))
      |> then(&:luerl.put_private(@batches, %{parents: %{}, of: %{}}, &1))
      |> then(&:luerl.put_private(@shared, new_shared(), &1))
      |> StoreApi.install()
      |> ResourcesApi.install()
      |> Helpers.install()
      |> wrap_raw_functions()

    case compile(source) do
      {:ok, compiled} ->
        {chunk, st} = :luerl_emul.load_chunk(compiled, st)
        {:ok, %{state: st, chunk: chunk, markers: markers}}

      {:error, errors, _warnings} ->
        {:error, compile_message(errors)}
    end
  end

  # Luerl 1.5.1 compiles `local function f() … end` as `local f = nil;
  # local f = function() … end`: the second `local` declares a new `f`, so
  # inside the body `f` is the first one, nil, and a recursive call fails
  # with "attempt to call a nil value". Lua defines it as `local f; f =
  # function() … end`, so the parse tree is rewritten to that before the
  # rest of the compiler sees it (`local_functions/1`).
  #
  # Luerl parses `goto` and `::label::` but its normaliser has no clause for
  # them and raises, so a source holding either is refused with its line
  # before it gets there (`goto_line/1`). Any other raise in the compiler
  # is a refusal too, logged, never a crash of the step's save.
  defp compile(source) do
    with {:ok, parsed} <- :luerl_comp.string(source, [:to_parse, :return]) do
      case goto_line(parsed) do
        nil -> compile_tree(parsed)
        line -> {:error, [{line, __MODULE__, :goto}], []}
      end
    end
  end

  defp compile_tree(parsed) do
    {tree, _count} = parsed |> local_functions() |> written_tables(0)
    :luerl_comp.chunk(tree, [:return])
  rescue
    error ->
      Logger.warning("Script: Luerl could not compile a script: #{Exception.message(error)}")
      {:error, [{1, __MODULE__, :compiler}], []}
  end

  # The line of the first `goto` or label in the parse tree, or nil.
  defp goto_line({kind, line, {:NAME, _, _}}) when kind in [:goto, :label], do: line
  defp goto_line(nodes) when is_list(nodes), do: Enum.find_value(nodes, &goto_line/1)
  defp goto_line(node) when is_tuple(node), do: node |> Tuple.to_list() |> goto_line()
  defp goto_line(_leaf), do: nil

  @doc false
  # The text of the compile errors `compile/1` adds (`compile_message/1`).
  def format_error(:goto), do: "goto and labels are not supported"
  def format_error(:compiler), do: "the script could not be compiled"

  defp local_functions(nodes) when is_list(nodes) do
    Enum.flat_map(nodes, fn
      {:local, line, {:functiondef, fline, name, params, body}} ->
        [
          {:local, line, {:assign, line, [name], [{nil, line}]}},
          {:assign, fline, [name], [{:functiondef, fline, params, local_functions(body)}]}
        ]

      node ->
        [local_functions(node)]
    end)
  end

  defp local_functions(node) when is_tuple(node),
    do: node |> Tuple.to_list() |> Enum.map(&local_functions/1) |> List.to_tuple()

  defp local_functions(leaf), do: leaf

  # Each `{ name = value, … }` of the parse tree with only constant,
  # distinct names, as a call of `lua_written/3` with its values: the key
  # order as written is gone once Luerl has built a table, so the table is
  # built here instead, from a tree made once (`written_shape/2`). The
  # function is a literal in the code, not a global a script could see or
  # replace. `count` numbers them. Any other constructor (a list, one
  # with a computed key, a repeated one or a list item) stays Luerl's.
  # A metatable written this way works as any: Luerl reads its keys.
  defp written_tables(nodes, count) when is_list(nodes),
    do: Enum.map_reduce(nodes, count, &written_tables/2)

  defp written_tables({:table, line, [_ | _] = fields}, count) do
    names = Enum.map(fields, &written_name/1)

    if Enum.all?(names, &is_binary/1) and names == Enum.uniq(names) do
      {values, next} = fields |> Enum.map(&elem(&1, 3)) |> written_tables(count + 1)
      shape = written_shape(names, 0)
      fun = {:erl_mfa, __MODULE__, :lua_written, {count, shape}}
      call = {:functioncall, line, one_value_each(values, line)}
      {{:., line, {:single, line, {:NUMERAL, line, fun}}, call}, next}
    else
      {fields, count} = written_tables(fields, count)
      {{:table, line, fields}, count}
    end
  end

  defp written_tables(node, count) when is_tuple(node) do
    {nodes, count} = node |> Tuple.to_list() |> written_tables(count)
    {List.to_tuple(nodes), count}
  end

  defp written_tables(leaf, count), do: {leaf, count}

  defp written_name({:name_field, _line, {:NAME, _, name}, _value}), do: name
  defp written_name({:key_field, _line, {:LITERALSTRING, _, name}, _value}), do: name
  defp written_name(_field), do: nil

  # A call as the last argument would pass on all its results: one here,
  # as in a constructor.
  defp one_value_each(values, line) do
    {first, [last]} = Enum.split(values, -1)
    first ++ [{:single, line, last}]
  end

  defp remove_global(path, st) do
    {:ok, st} = :luerl.set_table_keys_dec(path, nil, st)
    st
  end

  @doc """
  Runs a prepared script within `env` (see the module doc), building no
  string larger than `max_string_bytes` (`Script.Limits`).

  `{:ok, value, content_type}`: what the script returned (a string for a
  `:string` env, as it is; any JSON value for a `:value` env) and its
  second value, a new `Content-Type` (a string), or nil when it returned
  none. A string returned without one that is, byte for byte, what
  `json.encode` or `xml.encode` returned in the call comes back with
  `{:encoded, :json | :xml, incoming}` in its place: what made the body
  and the content type of the step's own message (`env.own`) when the
  script returned, after any `pipeline.call`; not a header value, for the
  step to turn into one (`Plugins.Script`); `{:skip, :no_result}` when it returned nothing or nil;
  `:memory_limit` when a string is larger than the cap;
  `{:error, {:lua, message}}` for an error in the script, with its line;
  `{:error, {:result, message}}` when it returned what the target cannot
  take (for a string target anything but a string: a table, a number, a
  boolean, `json.null`, a function; for a value target a function or
  userdata), a second value that is neither a string nor nil, or a
  content type without a value. Whether the content type is a valid
  header value is the runner's check
  (`Alternera.Plugin.check_content_type/1`).

  The script also gets an empty global table `outputs` to set named
  values in (`outputs.order_id = 42`). When it set any, the result comes
  back wrapped as `{:outputs, values, result}`, `values` a map of name to
  JSON value (converted as a `:value` env's return value is), so a step
  whose To list maps them can write them (`Plugins.Script`); a value JSON
  cannot hold is `{:error, {:result, message}}`. A failed run carries
  none.

  A run that read a value from a store the tenant marked secret
  (`Script.StoreApi`) comes back wrapped once more, outermost, as
  `{:secret_read, result}`.
  """
  @spec run(prepared(), env(), pos_integer()) ::
          {:ok, term(), String.t() | {:encoded, :json | :xml, String.t() | nil} | nil}
          | {:skip, :no_result}
          | {:outputs, %{String.t() => term()}, term()}
          | {:secret_read, term()}
          | :memory_limit
          | {:error, {:lua | :result, String.t()}}
  def run(%{state: st, chunk: chunk, markers: markers}, env, max_string_bytes) do
    st = env_state(st, env, markers, max_string_bytes)
    call(chunk, st, markers, Map.get(env, :mode, :string), max_string_bytes)
  end

  # The state a call runs in: the cap, `req`, `res`, `vars`, `err` and the
  # private values the helpers read, set from `env`.
  defp env_state(st, env, markers, max_string_bytes) do
    st = Limits.put_cap(st, max_string_bytes)
    st = reset_json(st)
    st = :luerl.put_private(@body_target, Map.get(env, :body_target, false), st)
    {req, st} = message_table(env.req, st, markers)
    st = put_json(req, env.req, :req, st, markers)
    {:ok, st} = :luerl.set_table_keys(["req"], req, st)
    {res, st} = if env.res, do: message_table(env.res, st, markers), else: {nil, st}
    st = if env.res, do: put_json(res, env.res, :res, st, markers), else: st
    {:ok, st} = :luerl.set_table_keys(["res"], res, st)
    {vars, st} = to_lua(json_object(env.vars), st, markers)
    {:ok, st} = :luerl.set_table_keys(["vars"], vars, st)
    # `recorded`: in a simulation's run, the request and the answer that were
    # recorded for the request the pipeline runs on (`vars.recorded`).
    {:ok, recorded, st} = :luerl.get_table_keys(["vars", "recorded"], st)
    {:ok, st} = :luerl.set_table_keys(["recorded"], recorded, st)
    {steps, st} = steps_table(Map.get(env, :steps) || %{}, st, markers)
    {:ok, st} = :luerl.set_table_keys(["steps"], steps, st)
    # `input`: the inputs of the call the pipeline runs in
    # (`Pipelines.CallInputs`), or a wrapper's inner parameters; empty
    # when none.
    {input, st} = to_lua(json_object(Map.get(env, :input) || %{}), st, markers)
    {:ok, st} = :luerl.set_table_keys(["input"], input, st)
    # `context`: the context values the pipeline sees (spec 063), a copy:
    # nothing a script does to it reaches the context.
    {context, st} = to_lua(json_object(Map.get(env, :context) || %{}), st, markers)
    {:ok, st} = :luerl.set_table_keys(["context"], context, st)

    # The error a catch or On error handles; `error` is Lua's own function.
    {err, st} =
      case Map.get(env, :error) do
        nil -> {nil, st}
        error -> to_lua(json_object(error), st, markers)
      end

    {:ok, st} = :luerl.set_table_keys(["err"], err, st)
    {outputs, st} = to_lua(json_object(%{}), st, markers)
    {:ok, st} = :luerl.set_table_keys(["outputs"], outputs, st)
    st = :luerl.put_private(@pipeline_call, Map.get(env, :call), st)
    st = :luerl.put_private(@encoded, [], st)
    st = :luerl.put_private(@own, Map.get(env, :own), st)
    st = put_incoming(env, st)

    st =
      :luerl.put_private(
        @tenant_vars,
        %{scope: Map.get(env, :tenant_vars), allow_secret?: Map.get(env, :allow_secret?, false)},
        st
      )

    # `store.*`: the tenant and whether this run may write (`StoreApi`);
    # `random.*` unseeded again (`Helpers`).
    st
    |> StoreApi.put_access(Map.get(env, :store))
    |> ResourcesApi.put_access(Map.get(env, :resources))
    |> Helpers.put_call()
  end

  @doc false
  # The JSON markers of a prepared state, for helpers outside this module
  # that convert values (`Script.StoreApi`).
  @spec markers(tuple()) :: markers()
  def markers(st), do: :luerl.get_private(@markers, st)

  # `steps`: the outputs the earlier steps of the pipeline left
  # (`Plugin.StepOutputs`), by step id, each step's outputs by name.
  # Read only, at the top and in each step's entry: each is an empty table
  # whose metatable reads from the data and refuses a write.
  defp steps_table(steps, st, markers) do
    {entries, st} =
      Enum.map_reduce(steps, st, fn {id, values}, st ->
        {data, st} = to_lua(json_object(values), st, markers)
        {entry, st} = read_only(data, st)
        {{id, entry}, st}
      end)

    {data, st} = :luerl_heap.alloc_table(entries, st)
    read_only(data, st)
  end

  defp read_only(data, st) do
    {refuse, st} = :luerl.encode(&__MODULE__.lua_read_only/2, st)
    {mt, st} = :luerl_heap.alloc_table([{"__index", data}, {"__newindex", refuse}], st)
    {table, st} = :luerl_heap.alloc_table([], st)
    {table, :luerl_heap.set_metatable(table, mt, st)}
  end

  @doc false
  # A write to `steps` or a step's entry in it.
  def lua_read_only(_args, st),
    do: lua_error("steps is read only: it holds what the earlier steps left", st)

  @typedoc """
  A record script's state between batches (`setup_records/3`): `tail`
  its `tail` function (or nil), `head_out` what its `head` made of
  the keys before the array (`:drop` for nil or none).
  """
  @type records :: %{
          st: tuple(),
          each: term(),
          tail: term() | nil,
          head_out: :drop | term(),
          head_object: term() | nil,
          omit: Omit.t(),
          path: [String.t()],
          markers: markers(),
          max: pos_integer(),
          format: :json | :xml
        }

  @doc """
  A record script (046 3c) set up: its top-level code run once in the env
  (the heads and `vars` readable, `req.body` / `res.body` nil), and its
  global `each` found. With `env.head_object`, the keys before a
  array inside the body (`JsonPathSeek.head_object/2`), its `head`
  function is called on them, still in the setup, so what it sets is part
  of the state the worker goes back to; what it returns is `head_out`
  (`:drop` for nil or no `head`: the keys are left out). `{:ok, records}`, or the error the
  code raised, or `{:error, {:result, _}}` when it defines no `each`
  function after all or `head` returns what JSON cannot hold.
  `env.records` names the body's format: `:xml` for the child elements of
  an XML root, anything else for the elements of a JSON array.
  """
  @spec setup_records(prepared(), env(), pos_integer()) ::
          {:ok, records()} | {:error, {:lua | :result, String.t()}} | :memory_limit
  def setup_records(%{state: st, chunk: chunk, markers: markers}, env, max_string_bytes) do
    st = env_state(st, env, markers, max_string_bytes)

    # `head` and `tail` are the hooks the step declared (`Settings`'s
    # `hooks`, functions the source defines); a global of that name the
    # script uses for something else is never called.
    hooks = Map.get(env, :hooks, [])

    with {:ok, st} <- run_setup(chunk, st),
         {:ok, each, st} <- function(st, "each"),
         {:ok, head_fn, st} <- hook_function(st, "head", hooks),
         {:ok, tail_fn, st} <- hook_function(st, "tail", hooks) do
      records = %{
        st: st,
        each: each,
        tail: tail_fn,
        head_out: :drop,
        head_object: Map.get(env, :head_object),
        omit: Map.get(env, :omit) || Omit.none(),
        path: Map.get(env, :records_at, []),
        markers: markers,
        max: max_string_bytes,
        format: if(Map.get(env, :records) == :xml, do: :xml, else: :json)
      }

      cond do
        each == nil -> {:error, {:result, "the script defines no function each"}}
        head_fn && records.head_object -> run_head(records, head_fn, records.head_object)
        true -> {:ok, records}
      end
    end
  catch
    {:too_large, _cap} -> :memory_limit
  end

  defp run_setup(chunk, st) do
    case :luerl.call_function(chunk, [], st) do
      {:ok, _returned, st} -> {:ok, st}
      {:lua_error, error, st} -> {:error, {:lua, error_message(error, st)}}
    end
  end

  defp hook_function(st, name, hooks) do
    if name in hooks do
      case function(st, name) do
        {:ok, value, st} -> {:ok, if(lua_function?(value), do: value), st}
      end
    else
      {:ok, nil, st}
    end
  end

  defp lua_function?({kind, _, _}) when kind in [:funref, :erl_func, :erl_mfa], do: true
  defp lua_function?({kind, _}) when kind in [:funref, :erl_func, :erl_mfa], do: true
  defp lua_function?({kind, _, _, _}) when kind in [:funref, :erl_func, :erl_mfa], do: true
  defp lua_function?(_value), do: false

  defp function(st, name) do
    case :luerl.get_table_keys([name], st) do
      {:ok, value, st} -> {:ok, value, st}
      _none -> {:ok, nil, st}
    end
  end

  @doc """
  A record script's `tail` called on the keys after its array
  (`JsonPathSeek.tail_object/2`) and `stats`, `%{"records" => n,
  "dropped" => d}`, and the keys before the array (`head_object`) when
  the setup had them: `{:ok, out}`, `out` the JSON terms it returned or
  `:drop` for nil or no `tail` (the keys are left out); an error as `call_each/2`'s.
  """
  @spec call_tail(records(), term(), map()) ::
          {:ok, :drop | term()} | {:error, {atom(), String.t()}} | :memory_limit
  def call_tail(records, object, stats) do
    with {:ok, out, _st} <- run_tail(records, object, stats), do: {:ok, out}
  end

  # `call_tail/3` with the state after it.
  defp run_tail(%{tail: nil} = records, _object, _stats), do: {:ok, :drop, records.st}

  defp run_tail(%{tail: tail_fn} = records, object, stats) do
    # The keys before the array, as `head` got them, when the setup had
    # them: a third argument a script may take.
    args = [object, json_object(stats)] ++ List.wrap(records.head_object)

    with {:ok, out, st} <- call_hook(records, tail_fn, "tail", args),
         do: {:ok, omitted(out, records), st}
  catch
    {:too_large, _cap} -> :memory_limit
  end

  defp run_head(records, head_fn, object) do
    with {:ok, out, st} <- call_hook(records, head_fn, "head", [object]),
         do: {:ok, %{records | st: st, head_out: omitted(out, records)}}
  end

  # What the stream line omits, left out of what `head` or `tail` returned;
  # the objects on the way to the array stay (`Omit.prune_frame/3`).
  defp omitted(:drop, _records), do: :drop
  defp omitted(out, %{path: []}), do: out
  defp omitted(out, %{path: path, omit: omit}), do: Omit.prune_frame(out, path, omit)

  # `head` or `tail` on its arguments: `{:ok, out, st}`, `out` what it
  # returned as JSON terms, `:drop` for nil or nothing.
  defp call_hook(%{st: st, markers: markers, max: max}, function, name, args) do
    {args, st} = Enum.map_reduce(args, st, &to_lua(&1, &2, markers))

    case :luerl.call_function(function, args, st) do
      {:ok, [value | _rest], st} when value != nil ->
        hook_output(name, value, st, markers, max)

      {:ok, _nothing, st} ->
        {:ok, :drop, st}

      {:lua_error, {:unresolved_variable, message}, st} ->
        {:error, {:unresolved_variable, StoreApi.scrub(message, st)}}

      {:lua_error, {:script_fail, type, message, status}, st} ->
        {:error,
         {:script_fail, StoreApi.scrub_type(type, st), StoreApi.scrub(message, st), status}}

      {:lua_error, {:store_error, type, message}, st} ->
        {:error, {:store_error, type, StoreApi.scrub(message, st)}}

      # `resources.get` raises its type as a store failure does (`ResourcesApi`).
      {:lua_error, {:resource_error, type, message}, st} ->
        {:error, {:store_error, type, StoreApi.scrub(message, st)}}

      {:lua_error, error, st} ->
        {:error, {:lua, error_message(error, st)}}
    end
  end

  # What `head` or `tail` returned, checked here, in the call process and
  # with the state after the call, for what JSON cannot write (a string
  # that is not UTF-8): the frame around the array is written later
  # (`framed/5`), by a streamed body's filter in the process that runs the
  # step, which has no state to scrub a message with.
  defp hook_output(name, value, st, markers, max) do
    out = from_lua(value, st, markers, max, nulls: true)

    case Jason.encode_to_iodata(out) do
      {:ok, _iodata} -> {:ok, out, st}
      {:error, error} -> hook_failure(name, error, st)
    end
  rescue
    error in [ArgumentError, Protocol.UndefinedError] -> hook_failure(name, error, st)
  end

  defp hook_failure(name, error, st),
    do:
      {:error, {:result, "#{name} returned what JSON cannot hold: " <> encode_failure(error, st)}}

  @doc """
  A record script on a whole held body: the body (the step's own message's,
  `env.own`) split into its elements' texts, the setup run without it,
  `each` called on every element as it is decoded, the state back to the
  one after setup as `reset?/2` says, the outputs joined
  into a JSON array.
  `{:ok, {:records, json, counts}, {:encoded, :json, incoming}}` (`counts`
  the summary's `records` and `dropped`, and `keys_after_left_out` when a
  script without `tail` left keys after its array out), so
  the step's content type follows `json.encode`'s rule; `{:skip,
  :not_json}` or `{:skip, :each_not_an_array}` for a body that is not one.
  An XML body (`XmlRecordStream`) is split into its root's child elements
  instead, mapped as elements, and the result marked `{:encoded, :xml, _}`;
  `{:skip, :not_xml}` for one that is not well-formed. With
  `env.records_at` (the `stream` line's `from`, object keys) the array is the one there,
  found and split as a streamed body is (`JsonPathSeek`,
  `JsonArrayStream`), so the two give the same bytes: everything around
  the array as it came, the array mapped; `{:skip, :records_not_found}`
  without it.
  """
  @spec run_records(prepared(), env(), pos_integer()) :: term()
  def run_records(prepared, env, max_string_bytes) do
    own = Map.get(env, :own, :res)
    message = Map.get(env, own) || %{}

    case Map.get(env, :records_at, []) do
      [] -> run_root_records(prepared, env, max_string_bytes, own, message)
      path -> run_records_at(prepared, env, max_string_bytes, own, message, path)
    end
  end

  # A Full body script run per record (`Script.AutoStream`) maps a JSON
  # array only: anything else runs the script as written. A body held in
  # a file (`env.body_file`) is read from it and the result written to a
  # file of the step's own (`run_file_records/5`).
  defp run_root_records(
         prepared,
         %{auto: true, body_file: {:file, _, _}} = env,
         max,
         own,
         message
       ),
       do: run_file_records(prepared, env, max, own, message)

  defp run_root_records(prepared, %{auto: true} = env, max_string_bytes, own, message),
    do: run_json_records(prepared, env, max_string_bytes, own, message)

  defp run_root_records(prepared, env, max_string_bytes, own, message) do
    case held_xml(Map.get(message, :body)) do
      {:ok, pieces} ->
        env = env |> Map.put(:records, :xml) |> Map.put(own, Map.put(message, :body, nil))
        run_xml_records(prepared, env, max_string_bytes, pieces, Map.get(message, :content_type))

      :not_xml ->
        run_json_records(prepared, env, max_string_bytes, own, message)

      {:skip, _reason} = skip ->
        skip
    end
  end

  defp run_json_records(prepared, env, max_string_bytes, own, message) do
    with :ok <- small_records(env, Map.get(message, :body)),
         {:ok, texts} <- held_array(Map.get(message, :body)),
         env = Map.put(env, own, Map.put(message, :body, nil)),
         {:ok, records} <- setup_records(prepared, env, max_string_bytes),
         records = guarded(records, Map.get(env, :auto, false)),
         {:ok, outputs, records} <- each_held(records, texts) do
      kept = Enum.reject(outputs, &(&1 == :dropped))
      json = IO.iodata_to_binary(["[", Enum.intersperse(kept, ","), "]"])

      {:ok,
       {:records, json, %{records: length(outputs), dropped: length(outputs) - length(kept)}},
       {:encoded, :json, Map.get(message, :content_type)}}
      |> with_secret_read(records.st)
    end
  end

  # A Full body script run per record (`Script.AutoStream`) on a body held
  # in a file (`env.body_file`, the runner's handle, `Plugin.Body`): the
  # file read in chunks of `@file_chunk_bytes` through `JsonArrayStream`,
  # never whole, each record mapped as it completes, and the outputs of a
  # chunk written to a spool of the step's own as they come
  # (`Plugin.Host.open_body_spool/2`, `env.body_spool`), never joined in
  # memory: the step's result is that spool's body, a file over the spool
  # threshold. So what the run holds is a chunk, the records of one reset
  # window as tables, and the outputs of one chunk, whatever the body's
  # size. The same skips as a body in memory (no array, not JSON, records
  # that average over `@auto_max_record_bytes` in the first
  # `@auto_sample_bytes`, a record that changed what every record shares),
  # and one more: a record over `@record_ceiling_bytes` (`:large_records`);
  # the spool is given up on any of them. A spool the disk budget has no
  # room for fails the run as the instance's load (`{:claim_refused, :busy,
  # message}`), never in memory.
  defp run_file_records(prepared, env, max_string_bytes, own, message) do
    file = env.body_file
    {spool_opts, name} = env.body_spool

    with :ok <- small_records(env, Body.read_prefix(file, @auto_sample_bytes)),
         env = Map.put(env, own, Map.put(message, :body, nil)),
         {:ok, records} <- setup_records(prepared, env, max_string_bytes),
         records = guarded(records, true),
         {:ok, spool} <- open_spool(spool_opts, name) do
      case each_file(records, file, spool) do
        {:ok, spool, counts, records} ->
          case Host.close_body_spool(spool) do
            {:ok, body} ->
              {:ok, {:records, file_result(body), Map.delete(counts, :largest)},
               {:encoded, :json, Map.get(message, :content_type)}}
              |> with_secret_read(records.st)
              |> with_largest(counts.largest)

            {:error, _cause, message} ->
              {:claim_refused, :busy, message}
          end

        other ->
          other
      end
    end
  end

  # A spool the host cannot open (no body phase that spools) runs the
  # script as written.
  defp open_spool(opts, name) do
    case Host.open_body_spool(opts, name) do
      {:ok, spool} ->
        {:ok, spool}

      {:error, message} ->
        Logger.warning(
          "Script per-record run: no spool for its result (#{message}); runs as written"
        )

        {:skip, :no_spool}
    end
  end

  defp file_result({:inline, bytes}), do: bytes
  defp file_result({:file, _path, _size} = file), do: file

  # The largest record's text, beside a result (`Plugins.Script`'s
  # `largest_record_bytes`).
  defp with_largest({:secret_read, result}, largest),
    do: {:secret_read, with_largest(result, largest)}

  defp with_largest({:ok, {:records, json, counts}, type}, largest),
    do: {:ok, {:records, json, Map.put(counts, :largest_record_bytes, largest)}, type}

  defp with_largest(result, _largest), do: result

  # The file's chunks through the scanner, each chunk's records mapped
  # and its outputs written; `{:ok, spool, counts, records}`, or a skip or
  # an error with the spool given up.
  defp each_file(records, file, spool) do
    scan = JsonArrayStream.new(max_element_bytes: @record_ceiling_bytes)

    acc = %{
      records: records,
      snapshot: records.st,
      since: {0, 0},
      spool: spool,
      first?: true,
      counts: %{records: 0, dropped: 0, largest: 0},
      scan: scan
    }

    result =
      file
      |> Body.stream(@file_chunk_bytes)
      |> Enum.reduce_while({:ok, acc}, fn chunk, {:ok, acc} ->
        case file_chunk(acc, chunk) do
          {:ok, acc} -> {:cont, {:ok, acc}}
          other -> {:halt, other}
        end
      end)

    with {:ok, acc} <- result,
         true <- JsonArrayStream.closed?(acc.scan) || {:skip, :not_json},
         {:ok, spool} <- write_spool(acc.spool, if(acc.first?, do: "[]", else: "]")) do
      {:ok, spool, acc.counts, acc.records}
    else
      other ->
        give_up(acc_spool(result, spool), whole_or_skip(other, file))
    end
  end

  # A record's error stands only for a body the run would have taken
  # whole: in memory the body is split before any record runs, so a body
  # that turns out not to be an array, or to hold a record over the
  # ceiling, runs the script as written instead. The rest of the file is
  # scanned for that, without the script.
  defp whole_or_skip({:failed, spool, {:error, _} = error}, file),
    do: {:failed, spool, whole_or_skip(error, file)}

  defp whole_or_skip({:error, _} = error, file) do
    scan = JsonArrayStream.new(max_element_bytes: @record_ceiling_bytes)

    file
    |> Body.stream(@file_chunk_bytes)
    |> Enum.reduce_while(scan, fn chunk, scan ->
      case JsonArrayStream.feed(scan, chunk) do
        {:ok, _texts, scan} -> {:cont, scan}
        _other -> {:halt, nil}
      end
    end)
    |> case do
      nil -> {:skip, :not_json}
      scan -> if JsonArrayStream.closed?(scan), do: error, else: {:skip, :not_json}
    end
  end

  defp whole_or_skip(other, _file), do: other

  defp acc_spool({:ok, acc}, _spool), do: acc.spool
  defp acc_spool({:failed, spool, _other}, _spool), do: spool
  defp acc_spool(_other, spool), do: spool

  # A write that failed spent the spool already (`write_spool/2`'s
  # `{:spent, refused}`); every other failure, a record's refused claim
  # included, leaves it open with its file and disk claim, and discards it.
  defp give_up(_spool, {:spent, refused}), do: refused
  defp give_up(spool, {:failed, _spool, other}), do: give_up(spool, other)

  defp give_up(spool, other) do
    Host.discard_body_spool(spool)
    other
  end

  defp file_chunk(acc, chunk) do
    case JsonArrayStream.feed(acc.scan, chunk) do
      {:ok, texts, scan} ->
        with {:ok, outputs, acc} <- file_texts(%{acc | scan: scan}, texts, []) do
          write_outputs(acc, outputs)
        end

      {:not_array, _bytes} ->
        {:failed, acc.spool, {:skip, :not_json}}

      {:error, :element_too_large} ->
        {:failed, acc.spool, {:skip, :large_records}}

      {:error, _reason} ->
        {:failed, acc.spool, {:skip, :not_json}}
    end
  end

  # Each record of a chunk mapped, the state reset as `reset?/2` says
  # (the last record of the body is not known here, so a reset may come
  # after it: harmless).
  defp file_texts(acc, [], outputs), do: {:ok, Enum.reverse(outputs), acc}

  defp file_texts(acc, [text | rest], outputs) do
    size = byte_size(text)

    with {:ok, [output], records} <- outlier_each(acc.records, text, size),
         {:ok, records, since} <- after_record(records, acc.snapshot, acc.since, size, true) do
      counts = acc.counts

      counts = %{
        counts
        | records: counts.records + 1,
          dropped: counts.dropped + if(output == :dropped, do: 1, else: 0),
          largest: max(counts.largest, size)
      }

      file_texts(%{acc | records: records, since: since, counts: counts}, rest, [output | outputs])
    else
      other -> {:failed, acc.spool, other}
    end
  end

  # A record over the allowance claims its own run (`record_worst_factor/0`
  # times its text) and gives it back after; one the budget has no room
  # for fails the run as the instance's load.
  defp outlier_each(records, text, size) when size <= @record_allowance_bytes,
    do: call_each(records, [{:text, text}])

  defp outlier_each(records, text, size) do
    case Host.claim_held_bytes(size, @record_worst_factor) do
      {:ok, claim} ->
        try do
          call_each(records, [{:text, text}])
        after
          Host.release_held_bytes(claim)
        end

      {:error, kind, message} ->
        {:claim_refused, kind, message}
    end
  end

  defp write_outputs(acc, outputs) do
    {iodata, first?} =
      Enum.reduce(outputs, {[], acc.first?}, fn
        :dropped, state -> state
        output, {iodata, true} -> {[iodata, "[", output], false}
        output, {iodata, false} -> {[iodata, ",", output], false}
      end)

    case write_spool(acc.spool, iodata) do
      {:ok, spool} -> {:ok, %{acc | spool: spool, first?: first?}}
      {:spent, _refused} = spent -> spent
    end
  end

  defp write_spool(spool, []), do: {:ok, spool}

  defp write_spool(spool, iodata) do
    case Host.write_body_spool(spool, iodata) do
      {:ok, spool} -> {:ok, spool}
      {:error, _cause, message} -> {:spent, {:claim_refused, :busy, message}}
    end
  end

  # Whether a body for a script run per record (`Script.AutoStream`) is
  # an array of small records, judged by the elements whole in its first
  # `@auto_sample_bytes` before the whole body is split: none whole there
  # is one large record. Anything but an array skips at once, the script
  # as written telling a body that is no JSON from one that is no array.
  defp small_records(%{auto: true}, body) when is_binary(body) do
    sample = binary_part(body, 0, min(byte_size(body), @auto_sample_bytes))
    scan = JsonArrayStream.new(max_element_bytes: byte_size(body))

    case JsonArrayStream.feed(scan, sample) do
      {:ok, [], scan} ->
        if JsonArrayStream.closed?(scan), do: :ok, else: {:skip, :large_records}

      {:ok, texts, _scan} ->
        bytes = Enum.reduce(texts, 0, &(byte_size(&1) + &2))

        if bytes > @auto_max_record_bytes * length(texts),
          do: {:skip, :large_records},
          else: :ok

      _not_an_array ->
        {:skip, :not_json}
    end
  end

  defp small_records(_env, _body), do: :ok

  # A script run per record (`Script.AutoStream`) has its result only if
  # no record leaves anything for a later one: the state goes back to the
  # one after setup every few records (`reset?/2`), which a script run
  # once never does. Its walk refuses globals and upvalues, but a record
  # can still write into a table every record shares (`json.null`, a field
  # of `string`, a metatable), so before each reset every table and
  # function environment that existed after setup is compared with what
  # it is now (`changed_since_setup?/2`); a change runs the script as
  # written. Tables a record made are new and not compared.
  defp guarded(records, false), do: records

  defp guarded(records, true) do
    luerl(tabs: tabs, envs: envs) = records.st
    Map.put(records, :setup_shape, {tstruct(tabs, :data), tstruct(envs, :data)})
  end

  defp changed_since_setup?(%{setup_shape: {tabs, envs}, st: st}) do
    luerl(tabs: now_tabs, envs: now_envs) = st
    changed?(tabs, tstruct(now_tabs, :data)) or changed?(envs, tstruct(now_envs, :data))
  end

  defp changed_since_setup?(_records), do: false

  defp changed?(setup, now) when is_map(setup) and is_map(now),
    do: Enum.any?(setup, fn {key, value} -> Map.get(now, key) !== value end)

  defp changed?(setup, now), do: setup !== now

  # The same steps as a streamed body (`Plugins.Script`): `head` on the
  # keys before the array in the setup, `each` on its elements, `tail` on
  # the keys after it with the counts; text a hook did not take goes out
  # as it came.
  defp run_records_at(prepared, env, max_string_bytes, own, message, path) do
    hooks = Map.get(env, :hooks, [])

    with {:ok, prefix, elements, tail} <- held_array_at(Map.get(message, :body), path),
         {:ok, env} <-
           hook_object(env, Map.get(env, :keep_head, false), :head_object, prefix, path),
         env = Map.put(env, own, Map.put(message, :body, nil)),
         {:ok, records} <- setup_records(prepared, env, max_string_bytes),
         {:ok, outputs, records} <- each_held(records, elements),
         kept = Enum.reject(outputs, &(&1 == :dropped)),
         stats = %{"records" => length(outputs), "dropped" => length(outputs) - length(kept)},
         {:ok, tail_out, st} <- held_tail(records, "tail" in hooks, tail, path, stats),
         as = Map.get(env, :records_as),
         {:ok, head} <- framed(records.head_out, prefix, path, :head, as),
         {:ok, foot} <- framed(tail_out, tail, path, :tail, as) do
      json = IO.iodata_to_binary([head, "[", Enum.intersperse(kept, ","), "]", foot])

      counts = %{records: stats["records"], dropped: stats["dropped"]}

      # Without `tail` the keys after the array are left out: a comma
      # after the `]` can only begin one.
      counts =
        if "tail" not in hooks and :binary.match(tail, ",") != :nomatch,
          do: Map.put(counts, :keys_after_left_out, true),
          else: counts

      {:ok, {:records, json, counts}, {:encoded, :json, Map.get(message, :content_type)}}
      |> with_secret_read(st)
    end
  end

  defp hook_object(env, false, _key, _text, _path), do: {:ok, env}

  defp hook_object(env, true, key, text, path) do
    decoded =
      case key do
        :head_object -> JsonPathSeek.head_object(text, path)
        :tail_object -> JsonPathSeek.tail_object(text, path)
      end

    case decoded do
      {:ok, object} -> {:ok, Map.put(env, key, object)}
      :error -> {:skip, :not_json}
    end
  end

  # `{:ok, out, st}`: the state after `tail`, which may have read a store.
  defp held_tail(records, false, _tail, _path, _stats), do: {:ok, :drop, records.st}

  defp held_tail(records, true, tail, path, stats) do
    with {:ok, %{tail_object: object}} <- hook_object(%{}, true, :tail_object, tail, path),
         do: run_tail(records, object, stats)
  end

  @doc """
  The text around an array inside the body for what a script made of it:
  what `head` or `tail` returned, encoded (`JsonPathSeek.encode_head/3`,
  `encode_tail/2`), or for `:drop` (nil, or no such function) nothing of
  those keys, only the objects on the way to the array
  (`JsonPathSeek.skeleton/1`). With `as = "$"` (`:root`) nothing goes out
  around the array, and `head` must return nil. `{:error, {:result,
  message}}` for a result that does not fit.
  """
  @spec framed(
          :drop | term(),
          binary(),
          [String.t(), ...],
          :head | :tail,
          nil | String.t() | :root
        ) ::
          {:ok, iodata()} | {:error, {:result, String.t()}}
  def framed(out, text, path, side, as \\ nil)

  def framed(:drop, _text, _path, _side, :root), do: {:ok, []}

  def framed(_out, _text, _path, :head, :root),
    do: {:error, {:result, "head returns nil when the array is sent alone (stream's as = \"$\")"}}

  def framed(:drop, text, path, side, as),
    do: framed(JsonPathSeek.skeleton(path), text, path, side, as)

  def framed(out, _text, path, side, as) do
    result =
      case side do
        :head -> JsonPathSeek.encode_head(out, path, as)
        :tail -> JsonPathSeek.encode_tail(out, path)
      end

    case result do
      {:ok, iodata} -> {:ok, iodata}
      {:error, message} -> {:error, {:result, message}}
    end
  end

  # The bytes before the array at `path`, its elements decoded, and the
  # bytes after it.
  defp held_array_at(body, path) when is_binary(body) do
    with {:found, at} <- JsonPathSeek.feed(JsonPathSeek.new(path), body),
         # As the streamed path does: an array that begins past the most
         # it holds before one is not looked for.
         true <- at <= JsonPathSeek.max_head_bytes() || {:skip, :records_not_found},
         <<prefix::binary-size(^at), ?[, rest::binary>> = body,
         {:ok, texts, scan} <- JsonArrayStream.feed(array_scan(), rest),
         true <- JsonArrayStream.closed?(scan) || {:skip, :not_json} do
      {tail, _scan} = JsonArrayStream.take_tail(scan)
      {:ok, prefix, texts, tail}
    else
      {:more, _seek} -> {:skip, :records_not_found}
      :absent -> {:skip, :records_not_found}
      {:skip, _reason} = skip -> skip
      {:error, _reason} -> {:skip, :not_json}
    end
  end

  defp held_array_at(_body, _path), do: {:skip, :records_not_found}

  defp array_scan, do: JsonArrayStream.new(opened: true, trailing: :pass)

  # `each` on a held body's elements, each decoded as its turn comes
  # (`held_array/1` and `held_array_at/2` give their texts, `call_each/2`
  # decodes one lazily), so the body is never all Lua tables at once; and,
  # as the record worker does with a streamed body
  # (`Sandbox.start_records/4`), the state put back to the one after setup
  # every `@records_per_reset` records or `@reset_bytes` of their text
  # (`reset?/2`), so the tables each call leaves are let go. What the run read from secret stores goes over to the
  # state put back (`StoreApi.carry_secrets/2`): the result is scrubbed of
  # it at the end. An element that is not JSON skips the step, after `each`
  # ran on the ones before it, as on a streamed body.
  defp each_held(records, texts), do: each_held(records, records.st, texts, {0, 0}, [])

  defp each_held(records, _snapshot, [], _since, outputs),
    do: {:ok, Enum.reverse(outputs), records}

  defp each_held(records, snapshot, [text | rest], since, outputs) do
    with {:ok, [output], records} <- call_each(records, [{:text, text}]),
         {:ok, records, since} <-
           after_record(records, snapshot, since, byte_size(text), rest != []) do
      each_held(records, snapshot, rest, since, [output | outputs])
    end
  end

  @doc false
  # The state put back after a record once `@records_per_reset` records or
  # `@reset_bytes` of their text went through it since the last reset
  # (`since`, `{records, bytes}`), unless the records ran out (`more?`
  # false: nothing to reset for) or one changed what setup left
  # (`guarded/2`): `{:ok, records, since}` or `{:skip, :shared_state}`.
  @spec after_record(
          records(),
          tuple(),
          {non_neg_integer(), non_neg_integer()},
          non_neg_integer(),
          boolean()
        ) ::
          {:ok, records(), {non_neg_integer(), non_neg_integer()}} | {:skip, :shared_state}
  def after_record(records, _snapshot, {count, bytes}, size, false),
    do: {:ok, records, {count + 1, bytes + size}}

  def after_record(records, snapshot, {count, bytes}, size, true) do
    if reset?(count + 1, bytes + size) do
      if changed_since_setup?(records),
        do: {:skip, :shared_state},
        else: {:ok, %{records | st: StoreApi.carry_secrets(records.st, snapshot)}, {0, 0}}
    else
      {:ok, records, {count + 1, bytes + size}}
    end
  end

  @doc """
  Whether a record script's state goes back to the one after setup, after
  `count` records and `bytes` of their text since the last reset: at
  `@records_per_reset` records or `@reset_bytes` bytes, whichever comes
  first. The held run and the record worker (`Script.Sandbox`) both ask.
  """
  @spec reset?(non_neg_integer(), non_neg_integer()) :: boolean()
  def reset?(count, bytes), do: count >= @records_per_reset or bytes >= @reset_bytes

  @doc """
  The largest record a Full body script run per record on a body held in
  a file maps (`run_file_records/5`); a larger one runs the script as
  written.
  """
  @spec record_ceiling_bytes() :: pos_integer()
  def record_ceiling_bytes, do: @record_ceiling_bytes

  @doc """
  The record text a Full body script run per record on a body held in a
  file maps within the step's fixed claim; a larger one claims its own
  run (`record_worst_factor/0` times its text) while it runs.
  """
  @spec record_allowance_bytes() :: pos_integer()
  def record_allowance_bytes, do: @record_allowance_bytes

  @doc "The most one record's run costs, in times its text (`record_allowance_bytes/0`)."
  @spec record_worst_factor() :: pos_integer()
  def record_worst_factor, do: @record_worst_factor

  @doc "The chunk a Full body script run per record reads a body held in a file in."
  @spec file_chunk_bytes() :: pos_integer()
  def file_chunk_bytes, do: @file_chunk_bytes

  @doc "The record text after which a record script's state is reset (`reset?/2`)."
  @spec reset_bytes() :: pos_integer()
  def reset_bytes, do: @reset_bytes

  @doc """
  The records a record script's state goes back to the one after its
  setup after, on a held body here and in the record worker on a streamed
  one (`Script.Sandbox`).
  """
  @spec records_per_reset() :: pos_integer()
  def records_per_reset, do: @records_per_reset

  # A held XML body split as a streamed one is (`XmlRecordStream`), so the
  # two give the same bytes: the records mapped, everything else as it came.
  defp run_xml_records(prepared, env, max_string_bytes, pieces, content_type) do
    with {:ok, elements} <- xml_records(pieces),
         {:ok, records} <- setup_records(prepared, env, max_string_bytes),
         {:ok, outputs, records} <- call_each(records, elements) do
      xml = pieces |> splice_records(outputs) |> IO.iodata_to_binary()
      dropped = Enum.count(outputs, &(&1 == :dropped))

      {:ok, {:records, xml, %{records: length(outputs), dropped: dropped}},
       {:encoded, :xml, content_type}}
      |> with_secret_read(records.st)
    end
  end

  defp held_xml(body) when is_binary(body) do
    with {:ok, pieces, scan} <- XmlRecordStream.feed(XmlRecordStream.new(), body),
         {:ok, more} <- XmlRecordStream.finish(scan) do
      {:ok, pieces ++ more}
    else
      {:not_xml, _seen} -> :not_xml
      :not_xml -> :not_xml
      {:error, _reason} -> {:skip, :not_xml}
    end
  end

  defp held_xml(_body), do: :not_xml

  @doc """
  The records of `XmlRecordStream` pieces decoded (`Script.Xml.decode/1`),
  in order: `{:ok, elements}` or `{:skip, :not_xml}` for one that is not
  well-formed.
  """
  @spec xml_records([XmlRecordStream.piece()]) :: {:ok, [term()]} | {:skip, :not_xml}
  def xml_records(pieces) do
    Enum.reduce_while(pieces, {:ok, []}, fn
      {:record, text}, {:ok, acc} ->
        case Xml.decode(text) do
          {:ok, element} -> {:cont, {:ok, [element | acc]}}
          {:error, _message} -> {:halt, {:skip, :not_xml}}
        end

      {:text, _text}, acc ->
        {:cont, acc}
    end)
    |> then(fn
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      skip -> skip
    end)
  end

  @doc """
  `XmlRecordStream` pieces with each record replaced by its output in turn
  (a dropped one by nothing), the text around them as it came.
  """
  @spec splice_records([XmlRecordStream.piece()], [binary() | :dropped]) :: iodata()
  def splice_records(pieces, outputs) do
    {out, []} =
      Enum.map_reduce(pieces, outputs, fn
        {:text, text}, outputs -> {text, outputs}
        {:record, _text}, [:dropped | rest] -> {[], rest}
        {:record, _text}, [output | rest] -> {output, rest}
      end)

    out
  end

  # The texts of a held JSON array's elements, split as a streamed body's
  # are (`JsonArrayStream`), none decoded yet (`each_held/2`); anything else
  # decoded once to tell a body that is not an array from one that is not
  # JSON.
  defp held_array(body) when is_binary(body) do
    scan = JsonArrayStream.new(max_element_bytes: byte_size(body))

    case JsonArrayStream.feed(scan, body) do
      {:ok, texts, scan} ->
        if JsonArrayStream.closed?(scan), do: {:ok, texts}, else: {:skip, :not_json}

      _not_an_array ->
        case JsonPath.decode(body) do
          {:ok, _other} -> {:skip, :each_not_an_array}
          {:error, _reason} -> {:skip, :not_json}
        end
    end
  end

  defp held_array(_body), do: {:skip, :not_json}

  @doc """
  `each` called on each element in order: `{:ok, outputs, records}`, each
  output the JSON text of what `each` returned or `:dropped` for nil (or
  nothing). An error in a record stops the batch. An element is a decoded
  JSON term, or `{:text, text}`, a JSON record's text as `JsonArrayStream`
  cut it, which reaches `each` as `json.decode` would give it
  (`decode_lazy/3`): a record under `@lazy_min_bytes` built at once,
  straight into tables, a larger one level by level as `each` touches it,
  its untouched parts written back as their text. Such a text that is not
  JSON is `{:skip, :not_json}`, after `each` ran on the ones before it.
  """
  @spec call_each(records(), [term() | {:text, binary()}]) ::
          {:ok, [binary() | :dropped], records()}
          | {:error, {:lua | :result, String.t()}}
          | {:skip, :not_json}
          | :memory_limit
  def call_each(records, elements), do: call_each(records, elements, [])

  defp call_each(records, [], outputs), do: {:ok, Enum.reverse(outputs), records}

  defp call_each(%{st: st, markers: markers} = records, [{:text, text} | rest], outputs) do
    case decode_lazy(text, st, markers) do
      {:ok, arg, st} -> call_record(%{records | st: st}, arg, rest, outputs)
      {:error, _message} -> {:skip, :not_json}
    end
  catch
    {:too_large, _cap} -> :memory_limit
  end

  defp call_each(%{st: st, markers: markers} = records, [element | rest], outputs) do
    {arg, st} = to_lua(element, st, markers)
    call_record(%{records | st: st}, arg, rest, outputs)
  catch
    {:too_large, _cap} -> :memory_limit
  end

  defp call_record(%{st: st, each: each} = records, arg, rest, outputs) do
    case :luerl.call_function(each, [arg], st) do
      {:ok, [], st} ->
        call_each(%{records | st: st}, rest, [:dropped | outputs])

      {:ok, [nil | _rest], st} ->
        call_each(%{records | st: st}, rest, [:dropped | outputs])

      {:ok, [value | _rest], st} ->
        case record_output(records, value, st) do
          {:error, _reason} = error -> error
          :memory_limit -> :memory_limit
          output -> call_each(%{records | st: st}, rest, [output | outputs])
        end

      {:lua_error, error, st} ->
        each_error(error, st)
    end
  catch
    {:too_large, _cap} -> :memory_limit
  end

  # An error `each` raised, scrubbed of what the call read from a secret
  # store.
  defp each_error({:unresolved_variable, message}, st),
    do: {:error, {:unresolved_variable, StoreApi.scrub(message, st)}}

  defp each_error({:script_fail, type, message, status}, st),
    do:
      {:error, {:script_fail, StoreApi.scrub_type(type, st), StoreApi.scrub(message, st), status}}

  defp each_error({:store_error, type, message}, st),
    do: {:error, {:store_error, type, StoreApi.scrub(message, st)}}

  defp each_error({:resource_error, type, message}, st),
    do: {:error, {:store_error, type, StoreApi.scrub(message, st)}}

  defp each_error(error, st), do: {:error, {:lua, error_message(error, st)}}

  # What `each` returned as the record's output (`encode_record/6`), or the
  # failure to write it, told in the state after the call, so it is
  # scrubbed of what that call read from a secret store too.
  defp record_output(%{markers: markers, max: max} = records, value, st) do
    encode_record(records.format, value, st, markers, max, records.omit)
  rescue
    error in [ArgumentError, Jason.EncodeError, Protocol.UndefinedError] ->
      {:error, {:result, "each returned what JSON cannot hold: " <> encode_failure(error, st)}}
  catch
    {:too_large, _cap} ->
      :memory_limit

    {:not_xml, message} ->
      {:error, {:result, "each returned what XML cannot hold: " <> StoreApi.scrub(message, st)}}
  end

  # The text of a failure to write what a record script returned as JSON.
  # After a read from a secret store it quotes nothing of the value: Jason
  # quotes the whole string a byte that is not UTF-8 is in, as a list of
  # bytes when it is not UTF-8, which no replacement finds
  # (`StoreApi.scrub/2`), and a value no encoder takes as `inspect/1`
  # writes it.
  defp encode_failure(error, st) do
    message =
      case {StoreApi.secret_read?(st), error} do
        {true, %Jason.EncodeError{message: "invalid byte " <> _rest = message}} ->
          String.replace(message, ~r/ in .*\z/s, " in a string")

        {true, %Protocol.UndefinedError{}} ->
          "a value of a type JSON cannot hold"

        {_read?, error} ->
          Exception.message(error)
      end

    StoreApi.scrub(message, st)
  end

  # A JSON record's output is what `each` returned, JSON-encoded. An XML
  # record's is a string as it is, or an element written as `xml.encode`
  # writes one.
  # What the stream line omits (`Script.Omit`) is left out of the
  # element; an element left a null or empty that it would drop as an
  # array element is dropped.
  # Nothing omitted: the text is written straight from the tables
  # (`encode_lua/4`, the same bytes), so the record never exists as JSON
  # terms beside them, and an untouched lazy part is copied as its text.
  defp encode_record(:json, value, st, markers, max, %{nulls: nil, empty: false}),
    do: encode_lua(value, st, markers, max)

  defp encode_record(:json, value, st, markers, max, omit) do
    json = value |> from_lua(st, markers, max, nulls: true) |> Omit.prune(omit)

    if Omit.drop_element?(json, omit),
      do: :dropped,
      else: JsonPath.encode!(json)
  end

  defp encode_record(:xml, value, _st, _markers, _max, _omit) when is_binary(value), do: value

  defp encode_record(:xml, {:tref, _index} = value, st, markers, max, _omit) do
    case value |> from_lua(st, markers, max) |> Xml.encode() do
      {:ok, iodata} -> IO.iodata_to_binary(iodata)
      {:error, message} -> throw({:not_xml, message})
    end
  end

  defp encode_record(:xml, _value, _st, _markers, _max, _omit),
    do: throw({:not_xml, "expected an element, a string or nil"})

  # `req`, `res` and `vars` replaced by what `env` holds (after a
  # `pipeline.call`). The call may have changed the bodies, so the new
  # messages have no `json`, and a `json` table read before the call is no
  # longer one a return writes as edits (`json_root/2`): its document is
  # of a body that is gone. Its tables stay readable.
  defp put_messages(env, st, markers) do
    st = :luerl.put_private(@roots, %{}, st)
    {req, st} = message_table(env.req, st, markers)
    {:ok, st} = :luerl.set_table_keys(["req"], req, st)
    {res, st} = if env.res, do: message_table(env.res, st, markers), else: {nil, st}
    {:ok, st} = :luerl.set_table_keys(["res"], res, st)
    st = put_vars_table(env, st, markers)
    put_incoming(env, st)
  end

  # A `pipeline.call` leaves the script's `vars` as they are: the called
  # pipeline's variables are its own (spec 063 S3), so its reply has none.
  defp put_vars_table(%{vars: vars}, st, markers) do
    {lua_vars, st} =
      to_lua(json_object(Map.delete(vars || %{}, Location.outer_key())), st, markers)

    {:ok, st} = :luerl.set_table_keys(["vars"], lua_vars, st)
    st
  end

  defp put_vars_table(_env, st, _markers), do: st

  # The content type of the step's own message (`env.own`, `:req` or
  # `:res`) as the step got it or a `pipeline.call` left it, for
  # `encoded_by/2`; nil when the env names no own message.
  defp put_incoming(env, st) do
    incoming =
      case :luerl.get_private(@own, st) do
        own when own in [:req, :res] ->
          env |> Map.get(own) |> Kernel.||(%{}) |> Map.get(:content_type)

        nil ->
          nil
      end

    :luerl.put_private(@incoming, incoming, st)
  end

  # A message as a Lua table: an object of `headers`, `query`, `body` and
  # `content_type`, and on the request its facts (`path`, `method`,
  # `request_id`, `timestamp`, `client_ip`, `client_cert`, `caller`;
  # `Variables.request_facts/0`),
  # `path_params` (an object, empty without a path template)
  # and, for a script that reads it, `allowed_methods` (a sequence), a key left out when its value
  # is nil (so a script's `if req.body then` reads as it should;
  # `json.null` would be true).
  defp message_table(message, st, markers) do
    values =
      for key <-
            [
              :headers,
              :query,
              :body,
              :content_type,
              :status,
              :allowed_methods,
              :path_params | Variables.request_facts()
            ],
          value = Map.get(message, key),
          value != nil,
          do: {Atom.to_string(key), if(is_map(value), do: json_object(value), else: value)}

    to_lua(%OrderedObject{values: values}, st, markers)
  end

  # A state prepared before `req.json` existed has none of its private
  # values; every run starts them empty.
  defp reset_json(st) do
    st
    |> then(&:luerl.put_private(@docs, %{}, &1))
    |> then(&:luerl.put_private(@origins, %{}, &1))
    |> then(&:luerl.put_private(@level_spans, %{}, &1))
    |> then(&:luerl.put_private(@partial, %{}, &1))
    |> then(&:luerl.put_private(@roots, %{}, &1))
    |> then(&:luerl.put_private(@validated, [], &1))
    |> then(&:luerl.put_private(@body_target, false, &1))
  end

  # `req.json` / `res.json`: the body read through its document
  # (`Plugin.JsonDoc`, the message's `json`), as a lazy table over the
  # document's text (`json_root/4`); left out (nil) when the message has
  # none: no body, a body that is not JSON, or a script that does not name
  # it. A body text the document indexes is not checked again by
  # `json.decode`.
  defp put_json(table, message, side, st, markers) do
    st =
      case Map.get(message, :json) do
        %JsonDoc{} = doc ->
          {root, st} = json_root(doc, side, st, markers)
          :luerl_heap.raw_set_table_key(table, "json", root, st)

        _none ->
          st
      end

    case message do
      %{json: %JsonDoc{source: {:inline, text}}} -> put_validated(st, text)
      _other -> st
    end
  end

  defp put_validated(st, text),
    do: :luerl.put_private(@validated, [text | :luerl.get_private(@validated, st)], st)

  # A text `json.decode` need not check: one a document validated. Sizes
  # first, so only a text of the same size is compared byte for byte.
  defp validated?(text, st) do
    size = byte_size(text)

    (:luerl.get_private(@validated, st) || [])
    |> Enum.any?(&(byte_size(&1) == size and &1 == text))
  end

  # The root of a body's document as Lua: a scalar as it is, an object or
  # array as a lazy table whose text is a span of the document
  # (`{:doc, side, start, length}`), read from it a level at a time as the
  # script touches it (`materialise_level/4`).
  defp json_root(doc, side, st, markers) do
    {:ok, {start, length}} = JsonDoc.locate(doc, [])
    st = :luerl.put_private(@docs, Map.put(:luerl.get_private(@docs, st), side, doc), st)

    case JsonDoc.kind(doc, start) do
      :scalar ->
        value = doc_scalar(doc, start, length, markers)
        roots = Map.put(:luerl.get_private(@roots, st), side, {:scalar, value})
        {value, :luerl.put_private(@roots, roots, st)}

      kind ->
        entry = {:doc, side, start, length}
        {tref, {st, added, shared}} = lazy_table(kind, entry, {st, [], shared_of(st)}, markers)
        st = add_lazy(added, put_shared(st, shared))
        roots = Map.put(:luerl.get_private(@roots, st), side, tref)
        {tref, :luerl.put_private(@roots, roots, st)}
    end
  end

  @doc false
  # The root table of `side`'s `json` in this call, `{:scalar, value}` for
  # a root that is no object or array, nil when it has none: what a
  # returned value is compared with (`Script.JsonEdits`, `own_result/4`).
  @spec json_root(tuple(), :req | :res) :: tuple() | nil
  def json_root(st, side), do: Map.get(:luerl.get_private(@roots, st) || %{}, side)

  @doc false
  # The document of `side`'s `json` in this call.
  @spec json_doc(tuple(), :req | :res) :: JsonDoc.t() | nil
  def json_doc(st, side), do: Map.get(:luerl.get_private(@docs, st) || %{}, side)

  @doc false
  # Where a table built from a document's text came from: `{side, start,
  # length, how}`, `how` `:level` for one built a level at a time from the
  # document (`doc_level/4`), `:text` for one built from its text read
  # whole, `:partial` for a large array built an element at a time
  # (`partial_index/4`), whose elements built so far are
  # `partial_elements/2`; nil for any other table.
  @spec origin(tuple(), tuple()) ::
          {:req | :res, non_neg_integer(), non_neg_integer(), atom()} | nil
  def origin(st, tref), do: Map.get(:luerl.get_private(@origins, st) || %{}, tref)

  @doc false
  # What the level of a `:level` table found in its document: an object's
  # members as `[{key, span}]` in order, repeated keys included; an
  # array's element spans; nil for any other table.
  @spec level_spans(tuple(), tuple()) :: [tuple()] | nil
  def level_spans(st, tref), do: Map.get(:luerl.get_private(@level_spans, st) || %{}, tref)

  @doc false
  # A table's untouched text: nil for a table built, or one that never was
  # text; `{:doc, side, start, length}` for a span of a document, else the
  # text.
  @spec lazy_entry(tuple(), tuple()) :: binary() | {:doc, atom(), integer(), integer()} | nil
  def lazy_entry(st, tref), do: Map.get(:luerl.get_private(@lazy, st), tref)

  @doc false
  # A table's array part (1.. by index) and its keyed part, as
  # `Script.JsonEdits` compares them with the document.
  @spec table_parts(tuple(), tuple()) :: {[{pos_integer(), term()}], [{term(), term()}]}
  def table_parts(tref, st) do
    table(a: array, d: dict) = :luerl_heap.get_table(tref, st)
    {:array.sparse_to_orddict(array), :ttdict.to_list(dict)}
  end

  @doc false
  # A JSON text as `json.encode` writes the tables it would become
  # (`lazy_text/2`): compact, Jason's escapes and numbers, the first of a
  # repeated key.
  @spec canonical(binary()) :: binary()
  def canonical(text), do: text |> lazy_text(<<>>) |> elem(0)

  @doc false
  # A table key as a JSON object key (`from_lua/4`'s rule).
  @spec json_key(term()) :: binary()
  def json_key(key), do: object_key(key)

  @doc false
  # A scalar of a document's text as the Lua value the script reads.
  @spec scalar(binary(), markers()) :: term()
  def scalar(text, markers), do: text |> JsonLevel.scalar() |> lazy_scalar(markers)

  defp put_origin(st, tref, origin),
    do: :luerl.put_private(@origins, Map.put(:luerl.get_private(@origins, st), tref, origin), st)

  defp doc_of(side, st), do: Map.fetch!(:luerl.get_private(@docs, st), side)

  # An untouched table's text: in the state, or read from its document.
  defp entry_text(text, _st) when is_binary(text), do: text

  defp entry_text({:doc, side, start, length}, st),
    do: JsonDoc.bytes(doc_of(side, st), start, length)

  defp doc_scalar(doc, start, length, markers),
    do: doc |> JsonDoc.bytes(start, length) |> JsonLevel.scalar() |> lazy_scalar(markers)

  # A map as an ordered object, keys sorted; an ordered object as it is.
  defp json_object(%OrderedObject{} = object), do: object

  defp json_object(map) when is_map(map),
    do: %OrderedObject{values: map |> Enum.map(fn {k, v} -> {to_string(k), v} end) |> Enum.sort()}

  defp call(chunk, st, markers, mode, max_string_bytes) do
    case :luerl.call_function(chunk, [], st) do
      {:ok, returned, st} ->
        returned
        |> returned(st, markers, mode, max_string_bytes)
        |> with_outputs(st, markers, max_string_bytes)
        |> with_secret_read(st)

      {:lua_error, {:unresolved_variable, message}, st} ->
        {:error, {:unresolved_variable, StoreApi.scrub(message, st)}}

      {:lua_error, {:script_fail, type, message, status}, st} ->
        {:error,
         {:script_fail, StoreApi.scrub_type(type, st), StoreApi.scrub(message, st), status}}

      {:lua_error, {:store_error, type, message}, st} ->
        {:error, {:store_error, type, StoreApi.scrub(message, st)}}

      # `resources.get` raises its type as a store failure does (`ResourcesApi`).
      {:lua_error, {:resource_error, type, message}, st} ->
        {:error, {:store_error, type, StoreApi.scrub(message, st)}}

      {:lua_error, error, st} ->
        {:error, {:lua, error_message(error, st)}}
    end
  end

  defp returned([], _st, _markers, _mode, _max), do: {:skip, :no_result}

  # `:response`, a mock's response script (`Testing.MockScript`): a string
  # is the body, as in `:string` mode; a table is the whole response,
  # `{status, headers, body}`, read back as JSON terms and returned as
  # `{:response, object}`, with what encoded its body (`encoded_by/2`) in
  # place of a content type, which the table's headers carry instead.
  defp returned([{:tref, _} = value | rest], st, markers, :response, max)
       when value != markers.null do
    case rest do
      [content_type | _] when not is_nil(content_type) ->
        {:error,
         {:result, "a response table takes its content type in headers, not as a second value"}}

      _none ->
        response_table(value, st, markers, max)
    end
  end

  defp returned(values, st, markers, :response, max),
    do: returned(values, st, markers, :string, max)

  defp returned([nil | _rest], _st, _markers, :value, _max), do: {:skip, :no_result}

  defp returned([value], st, markers, :value, max),
    do: value_result(value, nil, st, markers, max)

  defp returned([value, content_type | _rest], st, markers, :value, max)
       when is_binary(content_type) or is_nil(content_type),
       do: value_result(value, content_type, st, markers, max)

  defp returned([_value, content_type | _rest], _st, markers, :value, _max),
    do:
      {:error,
       {:result,
        "the content type (the second value) must be a string or nil; got " <>
          result_kind(content_type, markers)}}

  defp returned([nil], _st, _markers, :string, _max), do: {:skip, :no_result}
  defp returned([nil, nil | _rest], _st, _markers, :string, _max), do: {:skip, :no_result}

  defp returned([nil, _content_type | _rest], _st, _markers, :string, _max),
    do:
      {:error,
       {:result, "a content type needs a body string: the script returned nil and a content type"}}

  defp returned([value], st, markers, :string, _max), do: own_result(value, nil, st, markers)

  defp returned([value, content_type | _rest], st, markers, :string, _max),
    do: own_result(value, content_type, st, markers)

  # A run that read a value from a store marked secret says so around its
  # result (`StoreApi.secret_read?/1`). A failure carries no values; the
  # message of one the proxy found in the result is scrubbed of what the
  # run read (`StoreApi.scrub/2`), a Lua error's was already withheld
  # (`error_message/2`).
  defp with_secret_read({:error, {:result, message}}, st),
    do: {:error, {:result, StoreApi.scrub(message, st)}}

  defp with_secret_read({:error, _reason} = error, _st), do: error
  defp with_secret_read(:memory_limit, _st), do: :memory_limit

  defp with_secret_read(result, st),
    do: if(StoreApi.secret_read?(st), do: {:secret_read, result}, else: result)

  # The named values the script set in `outputs`, beside what it returned;
  # a result that is already an error carries none.
  defp with_outputs({:error, _reason} = error, _st, _markers, _max), do: error
  defp with_outputs(:memory_limit, _st, _markers, _max), do: :memory_limit

  defp with_outputs(result, st, markers, max) do
    case :luerl.get_table_keys(["outputs"], st) do
      {:ok, nil, _st} ->
        result

      {:ok, table, st} ->
        case output_values(table, st, markers, max) do
          {:ok, values} when values == %{} -> result
          {:ok, values} -> {:outputs, values, result}
          error -> error
        end
    end
  end

  defp output_values(table, st, markers, max) do
    case from_lua(table, st, markers, max, nulls: :nested) do
      %Jason.OrderedObject{values: values} -> {:ok, Map.new(values)}
      [] -> {:ok, %{}}
      _other -> {:error, {:result, "outputs must be a table of names to values"}}
    end
  rescue
    error in ArgumentError ->
      {:error, {:result, "outputs holds what JSON cannot hold: #{Exception.message(error)}"}}
  catch
    {:too_large, _cap} -> :memory_limit
  end

  # A value target takes what JSON holds: the value read back as JSON
  # terms, within the string cap.
  defp value_result(value, content_type, st, markers, max_string_bytes, opts \\ [nulls: true]) do
    {:ok, from_lua(value, st, markers, max_string_bytes, opts), content_type}
  rescue
    error in ArgumentError ->
      {:error,
       {:result, "the script returned what JSON cannot hold: #{Exception.message(error)}"}}
  catch
    {:too_large, _cap} -> :memory_limit
  end

  defp response_table(tref, st, markers, max) do
    case value_result(tref, nil, st, markers, max, nulls: false) do
      {:ok, %OrderedObject{} = response, nil} ->
        body = Enum.find_value(response.values, fn {key, v} -> if key == "body", do: v end)
        encoded = if is_binary(body), do: encoded_by(body, st)
        {:ok, {:response, response}, encoded}

      {:ok, _other, nil} ->
        {:error, {:result, "a response table has keys (status, headers, body), not a list"}}

      failure ->
        failure
    end
  end

  # The own body's `json` returned to the own whole body when the body's
  # root is a scalar (a string, number, boolean or null, `json_root/4`):
  # the body as it came, never the Lua value written as a string (a JSON
  # string would lose its quotes) or refused as no string.
  defp own_result(value, content_type, st, markers)
       when is_binary(content_type) or is_nil(content_type) do
    if :luerl.get_private(@body_target, st) == true and
         json_root(st, :luerl.get_private(@own, st)) == {:scalar, value},
       do: {:ok, :json_unchanged, content_type},
       else: result(value, content_type, st, markers)
  end

  defp own_result(value, content_type, st, markers), do: result(value, content_type, st, markers)

  # The body is the string as it is: its bytes, no JSON quoting. Anything
  # else is refused, not written as JSON for the script. The second value
  # is a string or nil.
  defp result(value, content_type, st, _markers)
       when is_binary(value) and (is_binary(content_type) or is_nil(content_type)) do
    case Limits.check(byte_size(value), st) do
      :ok -> {:ok, value, content_type || encoded_by(value, st)}
      {:error, _message} -> :memory_limit
    end
  end

  defp result(value, content_type, _st, markers) when is_binary(value) do
    {:error,
     {:result,
      "the content type (the second value) must be a string or nil; got " <>
        result_kind(content_type, markers)}}
  end

  # The own body's `json` table, returned to the own whole body: written
  # as the edits that bring its document to the table (`Script.JsonEdits`),
  # the untouched bytes as they came; or as one new text when the edits
  # would be too many or touch the root itself.
  defp result({:tref, _index} = value, content_type, st, markers)
       when is_binary(content_type) or is_nil(content_type) do
    own = :luerl.get_private(@own, st)

    if :luerl.get_private(@body_target, st) == true and value == json_root(st, own) do
      json_result(value, own, content_type, st, markers)
    else
      not_a_string(value, markers)
    end
  end

  defp result(value, _content_type, _st, markers), do: not_a_string(value, markers)

  defp json_result(root, own, content_type, st, markers) do
    case JsonEdits.edits(root, own, st, markers, Limits.cap(st)) do
      {:edits, []} ->
        {:ok, :json_unchanged, content_type}

      {:edits, edits} ->
        edited(JsonEdits.apply_edits(json_doc(st, own), edits), content_type)

      {:whole, text} ->
        case Limits.check(byte_size(text), st) do
          :ok -> {:ok, text, content_type}
          {:error, _message} -> :memory_limit
        end
    end
  rescue
    error in [ArgumentError, Jason.EncodeError, Protocol.UndefinedError] ->
      {:error, {:result, "json cannot be written as JSON: #{Exception.message(error)}"}}
  catch
    {:too_large, _cap} -> :memory_limit
  end

  defp edited({:ok, doc}, content_type), do: {:ok, doc, content_type}

  defp edited({:error, reason}, _content_type) do
    Logger.error("A script's json could not be written back: #{inspect(reason)}")
    {:error, {:result, "json could not be written back to the body: #{reason}"}}
  end

  defp not_a_string(value, markers) do
    {:error,
     {:result,
      "script must return a string (use json.encode(...) for JSON) or nil; got " <>
        result_kind(value, markers)}}
  end

  # `{:encoded, kind, incoming}` when `value` is a string an encode helper
  # returned in this call, with the own message's content type at the
  # time (`put_incoming/2`), nil otherwise. Sizes are compared first, so a body is
  # compared byte for byte only with a string of its own size.
  defp encoded_by(value, st) do
    size = byte_size(value)

    case Enum.find(:luerl.get_private(@encoded, st), fn {_kind, string} ->
           byte_size(string) == size and string == value
         end) do
      {kind, _string} -> {:encoded, kind, :luerl.get_private(@incoming, st)}
      nil -> nil
    end
  end

  defp put_encoded(st, kind, string) do
    encoded = :luerl.get_private(@encoded, st)
    :luerl.put_private(@encoded, Enum.take([{kind, string} | encoded], @max_encoded), st)
  end

  defp result_kind(null, %{null: null}), do: "json.null"
  defp result_kind({:tref, _index}, _markers), do: "a table"
  defp result_kind(value, _markers) when is_number(value), do: "a number"
  defp result_kind(value, _markers) when is_boolean(value), do: "a boolean"

  defp result_kind(value, _markers) when is_tuple(value) do
    case elem(value, 0) do
      kind when kind in [:funref, :erl_func, :erl_mfa] -> "a function"
      :usdref -> "userdata"
      _other -> "a value of another type"
    end
  end

  defp result_kind(_value, _markers), do: "a value of another type"

  ## Errors

  defp compile_message(errors) do
    Enum.map_join(errors, "; ", fn
      {line, module, error} -> "line #{line}: #{format_compile_error(module, error)}"
      other -> inspect(other)
    end)
  end

  defp format_compile_error(module, error) do
    case module.format_error(error) do
      [prefix, []] -> IO.chardata_to_string(prefix) <> "end of script"
      message -> IO.chardata_to_string(message)
    end
  rescue
    _error -> inspect(error)
  end

  # Luerl's message for the error, with the line of the innermost Lua frame
  # the stack trace names. Calling a nil value is Luerl's
  # `{:undefined_function, nil}`, "undefined function nil": it does not
  # know the name the script used, so the message says what happened.
  defp error_message(error, st) do
    message =
      case error do
        {:undefined_function, nil} ->
          "attempt to call a nil value (a function that is not defined: is its name misspelled?)"

        error ->
          try do
            error |> :luerl_lib.format_error() |> IO.chardata_to_string()
          rescue
            _error -> inspect(error, limit: 5)
          end
      end

    # After a read from a store marked secret the text is withheld: the
    # script may have put the value into it in any form (joined, encoded,
    # quoted by Luerl's own formatting), which no replacement can find.
    message = StoreApi.withhold(message, st)

    case lua_line(error, st) do
      nil -> message
      line -> "line #{line}: #{message}"
    end
  end

  defp lua_line(error, st) do
    st
    |> :luerl.get_stacktrace()
    |> drop_called_value(error)
    |> Enum.find_value(fn
      {_name, _args, info} when is_list(info) -> Keyword.get(info, :line)
      _frame -> nil
    end)
  rescue
    _error -> nil
  end

  # A call of what is not a function (`{:undefined_function, value}`) puts
  # a frame of its own on top, named after the value and always at line 1;
  # the call is in the frame below it.
  defp drop_called_value([{value, _args, _info} | rest], {:undefined_function, value}), do: rest
  defp drop_called_value(trace, _error), do: trace

  ## JSON → Lua

  @doc false
  # Builds Luerl tables straight from the decoded JSON (no intermediate
  # maps), marking each with its metatable and recording each object's key
  # order. Returns the Lua value and the state that holds its tables.
  @spec to_lua(term(), tuple(), markers()) :: {term(), tuple()}
  def to_lua(json, st, markers) do
    orders = :luerl.get_private(@order, st)
    {value, st, orders} = encode(json, st, orders, markers)
    {value, :luerl.put_private(@order, orders, st)}
  end

  @decoding {__MODULE__, :decoding}

  # Distinct key names the lazy decode shares at most: a body whose keys
  # are data (an object keyed by ids) would only grow the map.
  @max_shared 4_096

  # Distinct key orders at most of which the next one is kept: records
  # that nearly each have keys of their own gain nothing from it.
  @max_shapes 256

  @doc false
  # `json.decode`: the text parsed by Erlang's `:json` straight into Luerl
  # tables, each built as its object or array closes, so the decoded value
  # never exists as an Elixir term beside its tables (`to_lua/3` on
  # `JsonPath.decode/1`'s result held both, the term about six times the
  # text). The tables read as `to_lua/3` builds them: an object's first
  # value of a key that appears twice is the one stored, and its key order
  # is recorded. Three things a body of records repeats are shared rather
  # than copied per table, which on 5,000 records of ten fields took the
  # tables from 13.3 times the text to 6.5:
  #
  #   * the empty array part of an object's table (Luerl's
  #     `alloc_table/2` gives every table a fresh one, 27 words);
  #   * each key order, one list for every object of the same keys in the
  #     same order (they were a list per object, about 3 times the text);
  #   * each key name, one binary for the objects of a key order, from its
  #     third object on (`shaped/5`).
  #
  # A table is still the record `luerl_heap` keeps (`{:table, array, dict,
  # meta}`), so a script edits it as any other. The tables are numbered as
  # they close, and they and their key orders are put in the Lua state
  # together at the end (`store_tables/3`). `:json` threads no state through its
  # callbacks but the containers' own (and keeps each open container's
  # parent, so state carried there would hold every earlier Lua state
  # until the outermost closes), so the tables so far, the
  # key orders and what is shared ride in the process dictionary
  # for the length of the call, as one tuple: read and written when a table
  # is stored, and taken back out whether the text parses or not.
  #
  # With `max_depth` a text nested deeper answers `{:error, :too_deep}`. A
  # container's entries carry its depth at their head for that: the
  # parser gives a container's start only what its parent has so far.
  #
  # A key name the parser gives is a piece of `text`. The first objects of
  # a key order keep them so; the names of a kept key order are copied (the
  # orders outlive the call in a worker that runs a script per record, and
  # would hold each record's text).
  @spec decode_to_lua(binary(), tuple(), markers(), pos_integer() | :infinity) ::
          {:ok, term(), tuple()} | {:error, String.t() | :too_deep}
  def decode_to_lua(text, st, markers, max_depth \\ :infinity) do
    %{shapes: shapes, empty_array: empty_array} = shared = shared_of(st)
    %{array_mt: array_mt, object_mt: object_mt} = markers
    luerl(tabs: tstruct(free: free, next: next)) = st
    Process.put(@decoding, {{free, next}, [], [], shapes, shared.recent})

    decoders = %{
      null: markers.null,
      array_start: &deeper(&1, max_depth),
      array_push: fn value, [depth | values] -> [depth, value | values] end,
      array_finish: fn [_depth | values], parent ->
        {decoded_array(values, array_mt), parent}
      end,
      object_start: &deeper(&1, max_depth),
      # The names and the values apart, each newest first.
      object_push: fn
        key, value, [depth, names | values] -> [depth, [key | names], value | values]
        key, value, [depth] -> [depth, [key], value]
      end,
      object_finish: fn
        [_depth, names | values], parent ->
          {decoded_object(names, values, empty_array, object_mt), parent}

        [_depth], parent ->
          {decoded_object([], [], empty_array, object_mt), parent}
      end
    }

    try do
      with {:ok, value, :ok} <- parse_json(text, :ok, decoders) do
        {places, tables, orders, shapes, recent} = Process.get(@decoding)

        st =
          st
          |> store_tables(tables, places)
          |> put_shared(%{shared | shapes: shapes, recent: recent})

        orders = Map.merge(:luerl.get_private(@order, st), Map.new(orders))
        {:ok, value, :luerl.put_private(@order, orders, st)}
      end
    catch
      :too_deep -> {:error, :too_deep}
    after
      Process.delete(@decoding)
    end
  end

  # A new container's entries: its depth, and none yet.
  defp deeper([depth | _entries], max_depth) when depth < max_depth, do: [depth + 1]
  defp deeper([_depth | _entries], _max_depth), do: throw(:too_deep)
  defp deeper(:ok, _max_depth), do: [1]

  # The text through `:json` with `decoders`: `{:ok, value}`, or the error
  # `json.decode` reports. Text after the value is an error, as Jason made
  # it.
  defp parse_json(text, acc, decoders) do
    {value, acc, rest} = :json.decode(text, acc, decoders)

    with :ok <- trailing(rest), do: {:ok, value, acc}
  rescue
    # A number the VM cannot hold (`1e400`).
    error in ArgumentError -> {:error, "invalid number (#{Exception.message(error)})"}
  catch
    # `:json`'s own errors only: any other is a fault here and is raised.
    :error, reason
    when reason == :unexpected_end or
           (is_tuple(reason) and elem(reason, 0) in [:invalid_byte, :unexpected_sequence]) ->
      {:error, decode_error(reason)}
  end

  # What decodes and `obj` share across a call: one empty array part, one
  # copy of each key name (`keys`, the lazy decode's) and each key order
  # with what its objects are built and written from (`shapes`,
  # `shaped/5`). `recent` holds the first few shapes that got a tree, each
  # by its names newest first, as a decode has them: most bodies have a
  # handful, found by comparing names where `shapes` hashes them all.
  # `written` holds the shapes of written tables with a name that has no
  # value (`lua_written/3`). Kept in the Lua state so it goes when the call's state does.
  defp new_shared,
    do: %{keys: %{}, shapes: %{}, recent: [], written: %{}, empty_array: :array.new(default: nil)}

  defp shared_of(st), do: :luerl.get_private(@shared, st) || new_shared()

  # An array's values, newest first, as a table of 1..n; index 0, which Lua
  # never uses, holds the default.
  defp decoded_array(values, metatable) do
    {places, tables, orders, shapes, recent} = Process.get(@decoding)
    {at, places} = next_place(places)
    array = :array.from_list([nil | :lists.reverse(values)], nil)
    table = table(a: array, d: :ttdict.new(), meta: metatable)
    Process.put(@decoding, {places, [{at, table} | tables], orders, shapes, recent})
    {:tref, at}
  end

  # An object's names and values, both newest first, as a table of its own.
  defp decoded_object(names, values, empty_array, metatable) do
    {places, tables, orders, shapes, recent} = Process.get(@decoding)
    {at, places} = next_place(places)

    {dict, shape, shapes, recent} =
      case recent_shape(recent, names) do
        {_order, tree, _texts, _count} = shape ->
          {fill_tree(tree, List.to_tuple(values)), shape, shapes, recent}

        nil ->
          {dict, shape, new_shapes} =
            shaped(names, values, :lists.reverse(names), shapes, true)

          {dict, shape, new_shapes || shapes, add_recent(recent, shape)}
      end

    tref = {:tref, at}
    table = table(a: empty_array, d: dict, meta: metatable)
    orders = [{tref, shape} | orders]
    Process.put(@decoding, {places, [{at, table} | tables], orders, shapes, recent})
    tref
  end

  # Where the next table goes, as `luerl_heap`'s `alloc_tstruct` has it:
  # the freed places first, then the next new one.
  defp next_place({[], next}), do: {next, {[], next + 1}}
  defp next_place({[at | free], next}), do: {at, {free, next}}

  # The tables of a decode, each with its place, put in the Lua state's
  # table store: one merge instead of a write for each. The
  # store's type is a compile-time choice of Luerl's, a map or an array.
  defp store_tables(luerl(tabs: tstruct(data: data) = tabs) = st, tables, {free, next})
       when is_map(data) do
    data = Map.merge(data, Map.new(tables))
    luerl(st, tabs: tstruct(tabs, data: data, free: free, next: next))
  end

  defp store_tables(luerl(tabs: tstruct(data: data) = tabs) = st, tables, {free, next}) do
    data = List.foldr(tables, data, fn {at, table}, data -> :array.set(at, table, data) end)
    luerl(st, tabs: tstruct(tabs, data: data, free: free, next: next))
  end

  @max_recent 8

  defp recent_shape([{names, shape} | _rest], names), do: shape
  defp recent_shape([_other | rest], names), do: recent_shape(rest, names)
  defp recent_shape([], _names), do: nil

  defp add_recent(recent, {order, tree, _texts, _count} = shape)
       when tree != nil and length(recent) < @max_recent do
    names = Enum.reverse(order)
    if recent_shape(recent, names), do: recent, else: recent ++ [{names, shape}]
  end

  defp add_recent(recent, _shape), do: recent

  # An object's entries, newest first, as its key tree and its shape, with
  # `shapes` as the object leaves it: nil when unchanged.
  #
  # A shape is what is recorded for an object's table (`@order`): its key
  # order as a list, or `{order, tree, key texts, number of keys}` once
  # `shapes` has met the order before (`order_of/1` reads either).
  #
  # Luerl's tree (`ttdict`) is the same for the same keys stored in the
  # same order, whatever their values. So the third object of a key order
  # has its tree built once, each value's place in it for a value, and it
  # and every later one is that tree with the values put in: no key is
  # compared, and the key names are the kept order's, not pieces of the
  # text. The first two go in entry by entry, for a tree and the key texts
  # cost about what they save on a few objects.
  #
  # An object that repeats a key always goes in entry by entry: its first
  # value of the key is stored last and kept, and the order recorded is the
  # keys' first appearances.
  defp shaped(entries, shapes, copy?) do
    {names, values} = Enum.unzip(entries)
    shaped(names, values, Enum.reverse(names), shapes, copy?)
  end

  # The same of its names and values, both newest first, and its names as
  # they came.
  defp shaped(newest, values, names, shapes, copy?) do
    case shapes do
      %{^names => {_order, tree, _texts, _count} = shape} when tree != nil ->
        {fill_tree(tree, List.to_tuple(values)), shape, nil}

      %{^names => {order, nil, nil, count}} ->
        tree = place_tree(order)
        shape = {order, tree, key_texts(order, tree), count}
        {fill_tree(tree, List.to_tuple(values)), shape, Map.put(shapes, order, shape)}

      %{^names => order} ->
        shape = {order, nil, nil, length(order)}
        {pairs_dict(newest, values, :ttdict.new()), shape, Map.put(shapes, order, shape)}

      _first ->
        {shape, shapes} = first_shape(names, shapes, copy?)
        {pairs_dict(newest, values, :ttdict.new()), shape, shapes}
    end
  end

  # The shape of an object whose keys, `names` as they came, are no order
  # in `shapes`: a new one, or `names` repeats a key. A list in `shapes`
  # has no repeats, so finding `names` itself skips the check for them.
  #
  # With `copy?` a list that is kept gets names of its own: they came as
  # pieces of the text being decoded, which the kept list would hold.
  defp first_shape(names, shapes, copy?) do
    order = Enum.uniq(names)

    case shapes do
      %{^order => shape} ->
        {shape, nil}

      _new when map_size(shapes) >= @max_shapes ->
        {order, nil}

      _new ->
        order = if copy?, do: Enum.map(order, &:binary.copy/1), else: order
        {order, Map.put(shapes, order, order)}
    end
  end

  # The key order of what is recorded for an object's table.
  defp order_of({order, _tree, _texts, _count}), do: order
  defp order_of({:written, order, _tree, _texts, _count, _nulls}), do: order
  defp order_of(order), do: order

  defp pairs_dict([name | names], [value | values], dict),
    do: pairs_dict(names, values, :ttdict.store(name, value, dict))

  defp pairs_dict([], [], dict), do: dict

  # The tree of an object with the keys `order`, each key's place among the
  # values newest first (from 0) for its value; stored last to first, as
  # `pairs_dict/3` is given an object's keys.
  defp place_tree(order) do
    names = Enum.reverse(order)
    pairs_dict(names, Enum.to_list(0..(length(names) - 1)//1), :ttdict.new())
  end

  # `place_tree/1`'s tree with the values of an object in their places. Its
  # nodes are `ttdict`'s own, of one key and two or of two keys and three.
  defp fill_tree(:empty, _values), do: :empty

  defp fill_tree({:empty, key, at, :empty}, values),
    do: {:empty, key, elem(values, at), :empty}

  defp fill_tree({:empty, key_1, at_1, :empty, key_2, at_2, :empty}, values),
    do: {:empty, key_1, elem(values, at_1), :empty, key_2, elem(values, at_2), :empty}

  defp fill_tree({left, key, at, right}, values),
    do: {fill_tree(left, values), key, elem(values, at), fill_tree(right, values)}

  defp fill_tree({left, key_1, at_1, middle, key_2, at_2, right}, values) do
    {fill_tree(left, values), key_1, elem(values, at_1), fill_tree(middle, values), key_2,
     elem(values, at_2), fill_tree(right, values)}
  end

  # What `json.encode` writes before each value of an object with the keys
  # `order`: `{key, text, bytes, at}`, the text with the brace or comma
  # before the key and the colon after it, the bytes those of the key, and
  # where the value is among `tree`'s from the left: nil for a key without
  # one, whose text ends in `null`. nil for an object without keys, and
  # where a key is not valid text, which is an error only once it is
  # written.
  defp key_texts([], _tree), do: nil

  defp key_texts([first | rest] = order, tree) do
    if Enum.all?(order, &String.valid?/1) do
      at = tree |> :ttdict.fetch_keys() |> Enum.with_index() |> Map.new()
      [key_text(first, "{", at) | Enum.map(rest, &key_text(&1, ",", at))]
    end
  end

  defp key_text(key, before, at) do
    text = <<write_scalar(key, before)::binary, ?:>>

    case at do
      %{^key => at} -> {key, text, byte_size(key), at}
      _no_value -> {key, text <> "null", byte_size(key), nil}
    end
  end

  # What a table written `{ name = value, … }` has in place of a metatable:
  # `{:written, names, tree, texts, count, nulls}`, the names in written
  # order, the key tree of those with a value (each one's place among the
  # values for it), their key texts, how many they are, and the names
  # written without a value, which JSON gets as null. Luerl takes what is
  # no table reference there for no metatable, and `getmetatable` answers
  # nil (`lua_getmetatable/3`).
  #
  # `absent` says which names have no value: two bits for each, the first
  # name's lowest, 1 for nil and 2 for `omit_blank`'s marker, which leaves
  # the name out altogether.
  defp written_shape(names, absent) do
    kinds =
      names
      |> Enum.with_index()
      |> Enum.map(fn {name, place} ->
        {name, place, absent |> Bitwise.bsr(2 * place) |> Bitwise.band(3)}
      end)

    {present, places} =
      for({name, place, 0} <- kinds, do: {name, place}) |> Enum.reverse() |> Enum.unzip()

    tree = pairs_dict(present, places, :ttdict.new())
    texts = key_texts(for({name, _place, kind} <- kinds, kind != 2, do: name), tree)
    {:written, names, tree, texts, length(present), for({name, _, 1} <- kinds, do: name)}
  end

  defp absent([], _omit, _place), do: 0
  defp absent([nil | rest], omit, place), do: absent(1, rest, omit, place)
  defp absent([omit | rest], omit, place), do: absent(2, rest, omit, place)
  defp absent([_value | rest], omit, place), do: absent(rest, omit, place + 1)

  defp absent(kind, rest, omit, place),
    do: kind |> Bitwise.bsl(2 * place) |> Bitwise.bor(absent(rest, omit, place + 1))

  # A finished table put in the Lua state with one write to its table
  # store, as `luerl_heap`'s `alloc_tstruct` does it (the free list first,
  # then the next index). `:luerl_heap.alloc_table/2` takes entries only,
  # not a table: it builds an empty array and tree first, stores that, and
  # a `set_table/3` then stores the real one over it. The store's type is
  # a compile-time choice of Luerl's; for any but a map the table goes in
  # through those two calls.
  defp store_table(
         luerl(tabs: tstruct(data: data, free: free, next: next) = tabs) = st,
         array,
         dict,
         metatable
       )
       when is_map(data) do
    table = {:table, array, dict, metatable}

    case free do
      [] ->
        {{:tref, next},
         luerl(st, tabs: tstruct(tabs, data: Map.put(data, next, table), next: next + 1))}

      [index | free] ->
        {{:tref, index},
         luerl(st, tabs: tstruct(tabs, data: Map.put(data, index, table), free: free))}
    end
  end

  defp store_table(st, array, dict, metatable) do
    {tref, st} = :luerl_heap.alloc_table([], st)
    {tref, :luerl_heap.set_table(tref, {:table, array, dict, metatable}, st)}
  end

  # The one copy of a key name or key order (`kind`) the lazy decode's
  # levels share. A key name is a copy of its own, not a part of the text,
  # which the shared map would otherwise keep (and, past the cap, a copy
  # anyway, so a key never holds the text).
  defp shared(decoding, kind, term) do
    seen = Map.fetch!(decoding, kind)

    case seen do
      %{^term => kept} ->
        {kept, decoding}

      _new when map_size(seen) >= @max_shared ->
        {if(is_binary(term), do: :binary.copy(term), else: term), decoding}

      _new ->
        kept = if is_binary(term), do: :binary.copy(term), else: term
        {kept, Map.put(decoding, kind, Map.put(seen, kept, kept))}
    end
  end

  defp trailing(<<c, rest::binary>>) when c in [?\s, ?\t, ?\n, ?\r], do: trailing(rest)
  defp trailing(<<>>), do: :ok

  defp trailing(<<c, _rest::binary>>),
    do: {:error, "unexpected byte #{inspect(<<c>>)} after the value"}

  defp decode_error(:unexpected_end), do: "unexpected end of input"

  defp decode_error({:invalid_byte, byte}),
    do: "unexpected byte #{inspect(<<byte>>)}"

  defp decode_error({:unexpected_sequence, bytes}),
    do: "unexpected sequence #{inspect(bytes)}"

  defp decode_error(other), do: "invalid JSON (#{inspect(other)})"

  ## Lazy json.decode

  @doc false
  # `json.decode` without building the tables up front: the text is checked
  # by `:json` (nothing kept but the verdict), and an object or array comes
  # back as an empty table with a lazy metatable (named `json.object` or
  # `json.array`, with the hooks), and its text recorded in the state's
  # `@lazy` map. The
  # first time the script touches the table (`t.key`, `t[i]`, `#t`,
  # `pairs`, `ipairs`, a new key, or one of the raw functions
  # `wrap_raw_functions/1` wraps), `materialise/2` builds that one level
  # from the text (`Script.JsonLevel`): its scalars as values, each object
  # or array under it as another such table. A script that reads a few
  # fields of a large body never builds the rest; one that walks it all
  # builds what the eager decode does, level by level.
  #
  # `json.encode`, and everything that reads a table back as JSON
  # (`from_lua/4`, so a result, a stored value or a call's inputs), take an
  # untouched table's text as it is, so an unread part of the body goes
  # back out without ever having been tables.
  #
  # The hooks are the metamethods `__index`, `__newindex`, `__len`,
  # `__pairs` and `__ipairs` of the lazy metatables; building a level gives
  # the table the marker metatable instead, so a built table, and every
  # table `obj`, `arr` and the eager decode make, has no hooks to pay for.
  # `getmetatable` builds the level first, so it always answers with the
  # marker. The text lives in the Lua state, not the process dictionary,
  # so a `pcall` that rolls the state back rolls the record back with the
  # tables.
  @spec decode_lazy(binary(), tuple(), markers()) ::
          {:ok, term(), tuple()} | {:error, String.t()}
  def decode_lazy(text, st, markers) do
    with :ok <- if(validated?(text, st), do: :ok, else: validate(text)) do
      text = JsonLevel.trim(text)

      if JsonLevel.container?(text) do
        {tref, {st, added, shared}} = lazy_value(text, {st, [], shared_of(st)}, markers)
        {:ok, tref, add_lazy(added, put_shared(st, shared))}
      else
        {:ok, lazy_scalar(JsonLevel.scalar(text), markers), st}
      end
    end
  end

  # `:json` reads the whole text and keeps nothing: the decoders drop
  # every value as it is handed over.
  defp validate(text) do
    decoders = %{
      array_start: fn _parent -> :ok end,
      array_push: fn _value, acc -> acc end,
      array_finish: fn _acc, parent -> {nil, parent} end,
      object_start: fn _parent -> :ok end,
      object_push: fn _key, _value, acc -> acc end,
      object_finish: fn _acc, parent -> {nil, parent} end
    }

    with {:ok, _nothing, :ok} <- parse_json(text, :ok, decoders), do: :ok
  end

  defp put_shared(st, shared), do: :luerl.put_private(@shared, shared, st)

  defp lazy_scalar(:null, markers), do: markers.null
  defp lazy_scalar(value, _markers), do: value

  # Below this many bytes an object or array is built at once, by `:json`
  # (`decode_to_lua/3`): a lazy table's record, its level scan and the hook
  # calls that build it cost more than building a record of a few fields,
  # which a script that touches every record pays once per record. A
  # larger value, a record with a long inner array, stays text until it is
  # touched. The records of an array of small records are the exception:
  # they stay text until touched (`batch?/1`).
  @lazy_min_bytes 1_024

  # A value one level down: a scalar as it is, an object or array as a new
  # lazy table, collected in `added` to be recorded in one go (a small one
  # built at once).
  defp lazy_value(text, {st, added, shared}, markers) do
    cond do
      not JsonLevel.container?(text) ->
        {lazy_scalar(JsonLevel.scalar(text), markers), {st, added, shared}}

      byte_size(text) < @lazy_min_bytes ->
        {:ok, value, st} = decode_to_lua(text, put_shared(st, shared), markers)
        {value, {st, added, shared_of(st)}}

      true ->
        lazy_table(text, {st, added, shared}, markers)
    end
  end

  # An object or array as a new lazy table over its text.
  defp lazy_table(text, acc, markers) do
    lazy_table(if(:binary.first(text) == ?{, do: :object, else: :array), text, acc, markers)
  end

  # The same over a text or a span of a document (`entry_text/2`).
  defp lazy_table(kind, entry, {st, added, shared}, markers) do
    meta = if kind == :object, do: markers.lazy_object_mt, else: markers.lazy_array_mt
    {tref, st} = :luerl_heap.alloc_table([], st)
    table = table(a: shared.empty_array, d: :ttdict.new(), meta: meta)
    {tref, {:luerl_heap.set_table(tref, table, st), [{tref, entry} | added], shared}}
  end

  defp add_lazy([], st), do: st

  defp add_lazy(added, st) do
    lazy = :luerl.get_private(@lazy, st)
    :luerl.put_private(@lazy, Enum.into(added, lazy), st)
  end

  # Builds one level of a lazy table from its text; any other value is
  # left as it is. A record of an array of small records (`batch?/1`)
  # counts as a touch of its array, which past `@batch_after` is built
  # whole.
  defp materialise({:tref, _index} = tref, st) do
    case :luerl.get_private(@lazy, st) do
      %{^tref => text} = lazy ->
        case :luerl.get_private(@batches, st) do
          %{of: %{^tref => parent}} = batches ->
            touch_batch(parent, tref, text, batches, st)

          _batches ->
            materialise_level(tref, text, lazy, st)
        end

      _lazy ->
        materialise_partial(tref, st)
    end
  end

  defp materialise(_value, st), do: st

  # A span of a document: built a level at a time from the document
  # (`doc_level/4`), its values left in the document until touched, so a
  # table always knows the spans it came from (`Script.JsonEdits`).
  defp materialise_level(tref, {:doc, side, start, length}, lazy, st) do
    st = :luerl.put_private(@lazy, Map.delete(lazy, tref), st)
    st = put_origin(st, tref, {side, start, length, :level})
    doc_level(tref, doc_of(side, st), {side, start}, st)
  end

  defp materialise_level(tref, text, lazy, st) do
    st = :luerl.put_private(@lazy, Map.delete(lazy, tref), st)
    markers = :luerl.get_private(@markers, st)

    case JsonLevel.level(text) do
      {:array, texts} = level ->
        if batch?(texts) do
          {st, added, shared} = build_records(tref, texts, {st, [], shared_of(st)}, markers)
          st = add_lazy(added, put_shared(st, shared))
          add_batch(tref, text, added, st)
        else
          {st, added, shared} = build_level(tref, level, {st, [], shared_of(st)}, markers)
          add_lazy(added, put_shared(st, shared))
        end

      level ->
        {st, added, shared} = build_level(tref, level, {st, [], shared_of(st)}, markers)
        add_lazy(added, put_shared(st, shared))
    end
  end

  # An array of small records, the body of records a script maps: its
  # first elements all under `@lazy_min_bytes`, at least one an object or
  # array. Its level is built with every record left as text, even a small
  # one (`build_records/4`), so a script that reads one record pays for
  # one; once `@batch_after` of them are touched, the rest are built by one
  # `:json` pass (`build_batch/3`), which on a body of small records costs
  # about what the level scan did, rather than a scan and a decode each.
  @sampled_elements 8
  @batch_after 16

  defp batch?(texts) do
    sample = Enum.take(texts, @sampled_elements)

    Enum.all?(sample, &(byte_size(&1) < @lazy_min_bytes)) and
      Enum.any?(sample, &JsonLevel.container?/1)
  end

  # An array's level with each object or array a lazy table, whatever its
  # size.
  defp build_records(tref, texts, acc, markers) do
    {values, {st, added, shared}} =
      Enum.map_reduce(texts, acc, fn text, {st, added, shared} = acc ->
        if JsonLevel.container?(text),
          do: lazy_table(text, acc, markers),
          else: {lazy_scalar(JsonLevel.scalar(text), markers), {st, added, shared}}
      end)

    array = :array.from_list([nil | values], nil)
    table = table(a: array, d: :ttdict.new(), meta: markers.array_mt)
    {:luerl_heap.set_table(tref, table, st), added, shared}
  end

  # The array's text and its records in order, each record pointing back
  # at the array.
  defp add_batch(parent, text, added, st) do
    %{parents: parents, of: of} = :luerl.get_private(@batches, st)
    records = :lists.reverse(added) |> Enum.map(&elem(&1, 0))
    table(a: array) = :luerl_heap.get_table(parent, st)
    of = Enum.reduce(records, of, &Map.put(&2, &1, parent))

    parents =
      Map.put(parents, parent, %{text: text, elements: tl(:array.to_list(array)), touched: 0})

    :luerl.put_private(@batches, %{parents: parents, of: of}, st)
  end

  defp touch_batch(parent, tref, text, %{parents: parents} = batches, st) do
    %{touched: touched} = batch = Map.fetch!(parents, parent)

    if touched + 1 >= @batch_after do
      build_batch(parent, batch, st)
    else
      parents = Map.put(parents, parent, %{batch | touched: touched + 1})
      st = :luerl.put_private(@batches, %{batches | parents: parents}, st)
      materialise_level(tref, text, :luerl.get_private(@lazy, st), st)
    end
  end

  # Every record of the array still untouched, built from one eager decode
  # of the array's text into the table the script already has for it (a
  # record held in a local is the same table as the array's); a record
  # already built, and maybe edited, is kept. The decode's own tables for
  # the records are freed.
  defp build_batch(parent, %{text: text, elements: elements}, st) do
    %{parents: parents, of: of} = :luerl.get_private(@batches, st)
    {:ok, built, st} = decode_to_lua(text, st, :luerl.get_private(@markers, st))
    table(a: array) = :luerl_heap.get_table(built, st)
    st = :luerl_heap.free_table(built, st)

    {lazy, orders, st} =
      Enum.zip_reduce(
        elements,
        tl(:array.to_list(array)),
        {:luerl.get_private(@lazy, st), :luerl.get_private(@order, st), st},
        fn
          {:tref, _} = record, {:tref, _} = made, {lazy, orders, st}
          when is_map_key(lazy, record) ->
            st = :luerl_heap.set_table(record, :luerl_heap.get_table(made, st), st)
            {keys, orders} = Map.pop(orders, made)
            orders = if keys, do: Map.put(orders, record, keys), else: orders
            {Map.delete(lazy, record), orders, :luerl_heap.free_table(made, st)}

          _record, made, {lazy, orders, st} ->
            {lazy, Map.delete(orders, made), free_made(made, st)}
        end
      )

    batches = %{parents: Map.delete(parents, parent), of: Map.drop(of, elements)}

    st
    |> then(&:luerl.put_private(@lazy, lazy, &1))
    |> then(&:luerl.put_private(@order, orders, &1))
    |> then(&:luerl.put_private(@batches, batches, &1))
  end

  defp free_made({:tref, _index} = made, st), do: :luerl_heap.free_table(made, st)
  defp free_made(_value, st), do: st

  # One level built into `tref`, threading the state, the lazy tables it
  # made and the shared parts.
  defp build_level(tref, {:array, texts}, acc, markers) do
    {values, {st, added, shared}} = Enum.map_reduce(texts, acc, &lazy_value(&1, &2, markers))
    array = :array.from_list([nil | values], nil)
    table = table(a: array, d: :ttdict.new(), meta: markers.array_mt)
    {:luerl_heap.set_table(tref, table, st), added, shared}
  end

  defp build_level(tref, {:object, members}, acc, markers) do
    {entries, {st, added, shared}} =
      Enum.map_reduce(members, acc, fn {key, text}, acc ->
        {value, {st, added, shared}} = lazy_value(text, acc, markers)
        {key, shared} = shared(shared, :keys, JsonLevel.key(key))
        {{key, value}, {st, added, shared}}
      end)

    # Stored last to first, so the first of a repeated key is the one kept.
    dict =
      :lists.foldl(
        fn {key, value}, dict -> :ttdict.store(key, value, dict) end,
        :ttdict.new(),
        :lists.reverse(entries)
      )

    {keys, shared} = shared(shared, :shapes, entries |> Enum.map(&elem(&1, 0)) |> Enum.uniq())
    table = table(a: shared.empty_array, d: dict, meta: markers.object_mt)
    st = :luerl_heap.set_table(tref, table, st)
    orders = :luerl.get_private(@order, st)
    {:luerl.put_private(@order, Map.put(orders, tref, keys), st), added, shared}
  end

  # One level of a document's object or array built into `tref`, read
  # from the document by position (`JsonDoc.fold_members/4`,
  # `fold_elements/4`): its scalars as values, each object or array under
  # it a lazy table over its span, whatever its size, so nothing below is
  # read until it is touched.
  defp doc_level(tref, doc, {side, start}, st, built \\ %{}) do
    markers = :luerl.get_private(@markers, st)

    {st, added, shared, found} =
      JsonDoc.reading(doc, fn ->
        acc = {st, [], shared_of(st)}

        case JsonDoc.kind(doc, start) do
          :object ->
            members = doc |> JsonDoc.fold_members(start, [], &[{&1, &2} | &3]) |> :lists.reverse()
            {st, added, shared} = build_doc_object(tref, doc, side, members, acc, markers)
            {st, added, shared, members}

          :array ->
            spans = doc |> JsonDoc.fold_elements(start, [], &[&1 | &2]) |> :lists.reverse()
            {st, added, shared} = build_doc_array(tref, doc, side, spans, acc, markers, built)
            {st, added, shared, spans}
        end
      end)

    spans = Map.put(:luerl.get_private(@level_spans, st), tref, found)

    st
    |> put_shared(shared)
    |> then(&:luerl.put_private(@level_spans, spans, &1))
    |> then(&add_lazy(added, &1))
  end

  # An element a large array already built (`partial_index/4`) is kept:
  # the script may hold it, or have changed it.
  defp build_doc_array(tref, doc, side, spans, acc, markers, built) do
    {values, {{st, added, shared}, _i}} =
      Enum.map_reduce(spans, {acc, 1}, fn span, {acc, i} ->
        case Map.fetch(built, i) do
          :error ->
            {value, acc} = doc_value(doc, side, span, acc, markers)
            {value, {acc, i + 1}}

          {:ok, value} ->
            {value, {acc, i + 1}}
        end
      end)

    array = :array.from_list([nil | values], nil)
    table = table(a: array, d: :ttdict.new(), meta: markers.array_mt)
    {:luerl_heap.set_table(tref, table, st), added, shared}
  end

  defp build_doc_object(tref, doc, side, members, acc, markers) do
    {entries, {st, added, shared}} =
      Enum.map_reduce(members, acc, fn {key, span}, acc ->
        {value, {st, added, shared}} = doc_value(doc, side, span, acc, markers)
        {key, shared} = shared(shared, :keys, key)
        {{key, value}, {st, added, shared}}
      end)

    dict =
      :lists.foldl(
        fn {key, value}, dict -> :ttdict.store(key, value, dict) end,
        :ttdict.new(),
        :lists.reverse(entries)
      )

    {keys, shared} = shared(shared, :shapes, entries |> Enum.map(&elem(&1, 0)) |> Enum.uniq())
    table = table(a: shared.empty_array, d: dict, meta: markers.object_mt)
    st = :luerl_heap.set_table(tref, table, st)
    orders = :luerl.get_private(@order, st)
    {:luerl.put_private(@order, Map.put(orders, tref, keys), st), added, shared}
  end

  defp doc_value(doc, side, {start, length}, acc, markers) do
    case JsonDoc.kind(doc, start) do
      :scalar -> {doc_scalar(doc, start, length, markers), acc}
      kind -> lazy_table(kind, {:doc, side, start, length}, acc, markers)
    end
  end

  # A lazy table built whole, every level, by the eager decode: for the
  # helpers that read tables through to the bottom (`merge`).
  defp materialise_all({:tref, _index} = tref, st) do
    case :luerl.get_private(@lazy, st) do
      %{^tref => entry} = lazy ->
        st = :luerl.put_private(@lazy, Map.delete(lazy, tref), st)

        st =
          case entry do
            {:doc, side, start, length} -> put_origin(st, tref, {side, start, length, :text})
            _text -> st
          end

        text = entry_text(entry, st)
        {:ok, built, st} = decode_to_lua(text, st, :luerl.get_private(@markers, st))
        st = :luerl_heap.set_table(tref, :luerl_heap.get_table(built, st), st)

        orders =
          case Map.pop(:luerl.get_private(@order, st), built) do
            {nil, orders} -> orders
            {keys, orders} -> Map.put(orders, tref, keys)
          end

        {:built, :luerl.put_private(@order, orders, st)}

      _lazy ->
        {:kept, st}
    end
  end

  defp lazy_hooks(st) do
    Enum.map_reduce(
      [
        {"__index", &__MODULE__.lua_lazy_index/2},
        {"__newindex", &__MODULE__.lua_lazy_newindex/2},
        {"__len", &__MODULE__.lua_lazy_len/2},
        {"__pairs", &__MODULE__.lua_lazy_pairs/2},
        {"__ipairs", &__MODULE__.lua_lazy_ipairs/2}
      ],
      st,
      fn {name, fun}, st ->
        {fun, st} = :luerl.encode(fun, st)
        {{name, fun}, st}
      end
    )
  end

  @doc false
  def lua_lazy_index([{:tref, _index} = tref, key | _rest], st) do
    cond do
      partial = partial_of(tref, st) ->
        partial_index(tref, partial, key, st)

      lazy?(tref, st) ->
        case start_partial(tref, st) do
          {:ok, partial, st} ->
            partial_index(tref, partial, key, st)

          :whole ->
            st = materialise(tref, st)
            {[:luerl_heap.raw_get_table_key(tref, key, st)], st}
        end

      true ->
        {[nil], st}
    end
  end

  def lua_lazy_index(_args, st), do: {[nil], st}

  @doc false
  def lua_lazy_newindex([{:tref, _index}, nil | _rest], st),
    do: lua_error("table index is nil", st)

  def lua_lazy_newindex([{:tref, _index} = tref, key, value | _rest], st) do
    st = materialise(tref, st)
    {[], :luerl_heap.raw_set_table_key(tref, key, value, st)}
  end

  def lua_lazy_newindex(_args, st), do: {[], st}

  @doc false
  def lua_lazy_len([{:tref, _index} = tref | _rest], st) do
    case partial_of(tref, st) || partial_len(tref, st) do
      {_side, _start, _length, count} ->
        {[count], st}

      nil ->
        st = materialise(tref, st)
        {[:luerl_lib_table.raw_length(tref, st)], st}
    end
  end

  @doc false
  def lua_lazy_pairs([{:tref, _index} = tref | _rest], st),
    do: {[{:erl_mfa, :luerl_lib_basic, :next, :undefined}, tref, nil], materialise(tref, st)}

  @doc false
  def lua_lazy_ipairs([{:tref, _index} = tref | _rest], st),
    do: {[{:erl_mfa, :luerl_lib_basic, :ipairs_next, :undefined}, tref, 0], materialise(tref, st)}

  defp lazy?(tref, st), do: is_map_key(:luerl.get_private(@lazy, st), tref)

  # An array of a document with at least this many elements is built an
  # element at a time as the script reads them. Building every element's
  # lazy table costs some 250 bytes of heap each, so reading one record of
  # a body of 400,000 took some 100 MB and passed the step's limit, which
  # is sized from the document's index, not from its records. Its length
  # comes from the index; a write, `pairs`, `ipairs` and the table
  # functions build it whole, keeping the elements already built. A
  # smaller array is built whole on its first touch, which costs less than
  # finding its elements one by one.
  #
  # The elements built are kept beside the table, not in its array part,
  # which stays empty: every read goes through `__index` and every write
  # through `__newindex`, so an assignment to an element read before
  # (`res.json[2] = nil`) builds the array whole first rather than
  # changing a table the document no longer describes.
  @partial_min_elements 4_096

  defp partial_of(tref, st) do
    case Map.get(:luerl.get_private(@partial, st) || %{}, tref) do
      {side, start, length, count, _built} -> {side, start, length, count}
      nil -> nil
    end
  end

  @doc false
  # The elements a large array built an element at a time has built, by
  # index from 1: `%{}` for any other table.
  @spec partial_elements(tuple(), tuple()) :: %{pos_integer() => term()}
  def partial_elements(st, tref) do
    case Map.get(:luerl.get_private(@partial, st) || %{}, tref) do
      {_side, _start, _length, _count, built} -> built
      nil -> %{}
    end
  end

  # A lazy table over a large array of a document, turned into one built
  # an element at a time, its array part empty; `:whole` for any other.
  defp start_partial(tref, st) do
    case large_array(tref, st) do
      {side, start, length, count} = partial ->
        lazy = :luerl.get_private(@lazy, st)
        st = :luerl.put_private(@lazy, Map.delete(lazy, tref), st)
        all = :luerl.get_private(@partial, st) || %{}

        st =
          :luerl.put_private(@partial, Map.put(all, tref, {side, start, length, count, %{}}), st)

        {:ok, partial, put_origin(st, tref, {side, start, length, :partial})}

      nil ->
        :whole
    end
  end

  # `#` of a lazy table over a large array: its count, nothing built.
  defp partial_len(tref, st), do: if(lazy?(tref, st), do: large_array(tref, st))

  defp large_array(tref, st) do
    with {:doc, side, start, length} <- Map.get(:luerl.get_private(@lazy, st), tref),
         doc = doc_of(side, st),
         count when is_integer(count) and count >= @partial_min_elements <-
           JsonDoc.children(doc, start),
         :array <- JsonDoc.kind(doc, start) do
      {side, start, length, count}
    else
      _small -> nil
    end
  end

  # Element `key` of a large array, built on its own: a scalar as it is,
  # an object or array as a lazy table over its span. Any other key is
  # nil, as an array of JSON has no other.
  defp partial_index(tref, {side, start, _length, count}, key, st) do
    with {:ok, i} <- element_index(key, count),
         :error <- Map.fetch(partial_elements(st, tref), i) do
      doc = doc_of(side, st)
      markers = :luerl.get_private(@markers, st)
      {:ok, span} = JsonDoc.element(doc, start, i - 1)
      acc = {st, [], shared_of(st)}
      {value, {st, added, shared}} = doc_value(doc, side, span, acc, markers)
      st = add_lazy(added, put_shared(st, shared))
      all = :luerl.get_private(@partial, st)
      {side, start, length, count, built} = Map.fetch!(all, tref)
      entry = {side, start, length, count, Map.put(built, i, value)}
      {[value], :luerl.put_private(@partial, Map.put(all, tref, entry), st)}
    else
      {:ok, value} -> {[value], st}
      :none -> {[nil], st}
    end
  end

  defp element_index(key, count) when is_integer(key) and key >= 1 and key <= count,
    do: {:ok, key}

  defp element_index(key, count) when is_float(key) and key == trunc(key),
    do: element_index(trunc(key), count)

  defp element_index(_key, _count), do: :none

  # A large array built an element at a time, built whole: every element
  # not yet built as a lazy table over its span (`doc_level/4`).
  defp materialise_partial(tref, st) do
    case partial_of(tref, st) do
      {side, start, length, _count} ->
        built = partial_elements(st, tref)
        all = :luerl.get_private(@partial, st)
        st = :luerl.put_private(@partial, Map.delete(all, tref), st)
        st = put_origin(st, tref, {side, start, length, :level})
        doc_level(tref, doc_of(side, st), {side, start}, st, built)

      nil ->
        st
    end
  end

  # The functions that read a table's own entries or its metatable without
  # the hooks build the level of a lazy first argument before they run
  # (`os.time` reads its table with `:luerl.decode/2`); `merge`
  # reads its tables through to the bottom, so it gets them built whole.
  @shallow [
    ["next"],
    ["rawget"],
    ["rawset"],
    ["rawlen"],
    ["unpack"],
    ["map"],
    ["os", "time"],
    ["table", "insert"],
    ["table", "remove"],
    ["table", "sort"],
    ["table", "concat"],
    ["table", "unpack"]
  ]

  @deep [["merge"]]

  defp wrap_raw_functions(st) do
    st = Enum.reduce(@shallow, st, &wrap_function(&1, :lua_lazy_shallow, &2))
    st = wrap_function(["setmetatable"], :lua_setmetatable, st)
    st = wrap_function(["getmetatable"], :lua_getmetatable, st)
    Enum.reduce(@deep, st, &wrap_function(&1, :lua_lazy_deep, &2))
  end

  defp wrap_function(path, wrapper, st) do
    case :luerl.get_table_keys(path, st) do
      {:ok, nil, st} ->
        st

      {:ok, original, st} ->
        {:ok, st} = :luerl.set_table_keys(path, {:erl_mfa, __MODULE__, wrapper, original}, st)
        st
    end
  end

  @doc false
  def lua_lazy_shallow(original, [first | _rest] = args, st),
    do: call_original(original, args, materialise(first, st))

  def lua_lazy_shallow(original, args, st), do: call_original(original, args, st)

  @doc false
  # What a written table has in a metatable's place is none.
  def lua_getmetatable(original, args, st) do
    case written_first(args, st) do
      {{:written, _, _, _, _, _}, st} -> {[nil], st}
      {nil, st} -> call_original(original, args, st)
    end
  end

  @doc false
  # A metatable takes the place of a written table's key order, which is
  # then recorded as a decoded object's is.
  def lua_setmetatable(original, args, st) do
    {written, st} = written_first(args, st)
    {results, st} = call_original(original, args, st)

    if written do
      orders = Map.put(:luerl.get_private(@order, st), hd(args), written)
      {results, :luerl.put_private(@order, orders, st)}
    else
      {results, st}
    end
  end

  # The shape of a written table as the first argument, or nil; a lazy
  # table there is built first.
  defp written_first([{:tref, _index} = tref | _rest], st) do
    st = materialise(tref, st)
    {shape_in(:luerl_heap.get_metatable(tref, st)), st}
  end

  defp written_first(_args, st), do: {nil, st}

  defp shape_in({:written, _, _, _, _, _} = shape), do: shape
  defp shape_in(_meta), do: nil

  @doc false
  def lua_lazy_deep(original, args, st) do
    st =
      if map_size(:luerl.get_private(@lazy, st)) == 0 and
           map_size(:luerl.get_private(@partial, st) || %{}) == 0 do
        st
      else
        {st, _seen} = Enum.reduce(args, {st, MapSet.new()}, &materialise_deep/2)
        st
      end

    call_original(original, args, st)
  end

  defp materialise_deep({:tref, _index} = tref, {st, seen}) do
    if MapSet.member?(seen, tref) do
      {st, seen}
    else
      seen = MapSet.put(seen, tref)
      st = materialise_partial(tref, st)

      case materialise_all(tref, st) do
        {:built, st} ->
          {st, seen}

        {:kept, st} ->
          table(a: array, d: dict) = :luerl_heap.get_table(tref, st)
          values = :array.sparse_to_list(array) ++ Enum.map(:ttdict.to_list(dict), &elem(&1, 1))
          Enum.reduce(values, {st, seen}, &materialise_deep/2)
      end
    end
  end

  defp materialise_deep(_value, acc), do: acc

  defp call_original({:erl_mfa, module, function, arg}, args, st),
    do: apply(module, function, [arg, args, st])

  defp call_original({:erl_func, fun}, args, st), do: fun.(args, st)

  # An untouched table's text as the JSON term `from_lua/4` reads from
  # tables: objects keep the first of a repeated key, as a table does.
  defp lazy_term(text) do
    decoders = %{
      null: nil,
      object_start: fn _parent -> [] end,
      object_push: fn key, value, entries -> [{key, value} | entries] end,
      object_finish: fn entries, parent ->
        {%OrderedObject{values: first_keys(:lists.reverse(entries))}, parent}
      end
    }

    {json, :ok, _rest} = :json.decode(text, :ok, decoders)
    json
  end

  # The bytes of the strings and keys in a JSON term: what the budget of
  # `from_lua/4` counts for the tables the term would have been.
  defp text_bytes(value, n) when is_binary(value), do: n + byte_size(value)
  defp text_bytes(list, n) when is_list(list), do: Enum.reduce(list, n, &text_bytes/2)

  defp text_bytes(%OrderedObject{values: values}, n),
    do: Enum.reduce(values, n, fn {key, value}, n -> text_bytes(value, n + byte_size(key)) end)

  defp text_bytes(_scalar, n), do: n

  defp first_keys(entries) do
    {kept, _seen} =
      Enum.flat_map_reduce(entries, %{}, fn {key, _value} = entry, seen ->
        if is_map_key(seen, key), do: {[], seen}, else: {[entry], Map.put(seen, key, true)}
      end)

    kept
  end

  # An untouched table's text appended to `acc` as `encode_lua/4` writes
  # the tables it would have become, byte for byte (no spacing, Jason's
  # escapes and numbers, the first of a repeated key), without building
  # them: `:json` hands each value to the container it is in, and a
  # container's value is the text it wrote, so what exists at once is the
  # text so far and the open containers' parts. Returns the text with the
  # bytes of its strings and keys, which the budget counts as it counts
  # them in tables.
  defp lazy_text(text, acc) do
    decoders = %{
      null: nil,
      array_start: fn _parent -> {:array, <<>>, 0} end,
      array_push: fn value, {:array, written, bytes} ->
        {:array, <<written::binary, separator(written)::binary, written(value)::binary>>,
         bytes + value_bytes(value)}
      end,
      array_finish: fn {:array, written, bytes}, parent ->
        {{:written, <<?[, written::binary, ?]>>, bytes}, parent}
      end,
      object_start: fn _parent -> {:object, <<>>, %{}, 0} end,
      object_push: fn key, value, {:object, written, seen, bytes} = object ->
        if is_map_key(seen, key) do
          object
        else
          entry = <<written(key)::binary, ?:, written(value)::binary>>

          {:object, <<written::binary, separator(written)::binary, entry::binary>>,
           Map.put(seen, :binary.copy(key), true), bytes + byte_size(key) + value_bytes(value)}
        end
      end,
      object_finish: fn {:object, written, _seen, bytes}, parent ->
        {{:written, <<?{, written::binary, ?}>>, bytes}, parent}
      end
    }

    {{:written, json, bytes}, :ok, _rest} = :json.decode(text, :ok, decoders)
    {<<acc::binary, json::binary>>, bytes}
  end

  defp value_bytes({:written, _json, bytes}), do: bytes
  defp value_bytes(value) when is_binary(value), do: byte_size(value)
  defp value_bytes(_scalar), do: 0

  defp separator(<<>>), do: <<>>
  defp separator(_written), do: ","

  defp written({:written, json, _bytes}), do: json
  defp written(value), do: JsonPath.scalar_text(value)

  defp encode(%OrderedObject{values: values}, st, orders, markers) do
    {entries, keys, st, orders} =
      Enum.reduce(values, {[], [], st, orders}, fn {key, value}, {entries, keys, st, orders} ->
        {value, st, orders} = encode(value, st, orders, markers)
        {[{key, value} | entries], [key | keys], st, orders}
      end)

    # The entries are in reverse, so a key that appears twice is stored
    # last with its first value, the one `JsonPath.fetch/2` reads.
    {tref, st} = :luerl_heap.alloc_table(entries, st)
    st = :luerl_heap.set_metatable(tref, markers.object_mt, st)
    {tref, st, Map.put(orders, tref, keys |> Enum.reverse() |> Enum.uniq())}
  end

  defp encode(list, st, orders, markers) when is_list(list) do
    {entries, {_index, st, orders}} =
      Enum.map_reduce(list, {1, st, orders}, fn value, {index, st, orders} ->
        {value, st, orders} = encode(value, st, orders, markers)
        {{index, value}, {index + 1, st, orders}}
      end)

    {tref, st} = :luerl_heap.alloc_table(entries, st)
    {tref, :luerl_heap.set_metatable(tref, markers.array_mt, st), orders}
  end

  # A plain map (a variable written from Elixir) is an object, keys sorted.
  defp encode(map, st, orders, markers) when is_map(map) and not is_struct(map),
    do: encode(json_object(map), st, orders, markers)

  defp encode(nil, st, orders, markers), do: {markers.null, st, orders}
  defp encode(value, st, orders, _markers), do: {value, st, orders}

  ## Lua → JSON

  @doc false
  # Reads a Lua value back as JSON terms Jason encodes: objects as
  # `Jason.OrderedObject`, arrays as lists. Raises `ArgumentError` for what
  # JSON cannot hold (a function, userdata, a boolean or table key), and
  # throws `{:too_large, bytes}` once the strings and keys read pass
  # `budget` bytes: a table can hold one long string many times over, and
  # writing it out would cost that many bytes and the time to escape them.
  #
  # A name written without a value (`{ page = nil }`) is no key, as in Lua:
  # an option or a header left out. With `nulls: true`, for what becomes
  # JSON as it stands, it is a null, as `encode_lua/4` has it. With
  # `nulls: :nested` it is one in the tables inside `value` only: a call's
  # inputs and `outputs`, where a name of the table itself is an input or
  # output not given, and what it holds is data.
  @spec from_lua(term(), tuple(), markers(), non_neg_integer(), nulls: boolean() | :nested) ::
          term()
  def from_lua(value, st, markers, budget, opts \\ []) do
    ctx = context(st, markers, budget, Keyword.get(opts, :nulls, false))
    {json, _left} = decode(value, ctx, 0, budget)
    json
  end

  defp context(st, markers, budget, nulls?) do
    %{
      nulls?: nulls?,
      st: st,
      markers: markers,
      orders: :luerl.get_private(@order, st),
      lazy: :luerl.get_private(@lazy, st) || %{},
      partial: :luerl.get_private(@partial, st) || %{},
      budget: budget
    }
  end

  defp decode(_value, _ctx, depth, _budget) when depth > @max_depth,
    do:
      raise(
        ArgumentError,
        "nesting deeper than #{@max_depth} levels (a table that contains itself?)"
      )

  defp decode(value, ctx, _depth, budget) when is_binary(value),
    do: {value, spend(budget, byte_size(value), ctx)}

  defp decode(value, _ctx, _depth, budget)
       when is_number(value) or is_boolean(value) or is_nil(value),
       do: {value, budget}

  defp decode({:tref, _index} = tref, %{markers: markers} = ctx, depth, budget) do
    cond do
      tref == markers.null ->
        {nil, budget}

      tref == markers.omit ->
        raise ArgumentError,
              "omit_blank(...) leaves a value out of obj(...), arr(...) or { name = ... } only; " <>
                "elsewhere test it with blank(v)"

      is_map_key(ctx.lazy, tref) ->
        json = lazy_term(entry_text(Map.fetch!(ctx.lazy, tref), ctx.st))
        {json, spend(budget, text_bytes(json, 0), ctx)}

      is_map_key(ctx.partial, tref) ->
        values = partial_values(Map.fetch!(ctx.partial, tref), ctx.st)
        Enum.map_reduce(values, budget, &decode(&1, ctx, depth + 1, &2))

      true ->
        entries = table_entries(tref, ctx)
        ctx = if ctx.nulls? == :nested, do: %{ctx | nulls?: true}, else: ctx

        case entries do
          {:array, values} ->
            Enum.map_reduce(values, budget, &decode(&1, ctx, depth + 1, &2))

          {:object, entries} ->
            {values, budget} =
              Enum.map_reduce(entries, budget, fn {key, value}, budget ->
                key = object_key(key)

                {value, budget} =
                  decode(value, ctx, depth + 1, spend(budget, byte_size(key), ctx))

                {{key, value}, budget}
              end)

            {%OrderedObject{values: values}, budget}
        end
    end
  end

  defp decode({:json_text, text}, ctx, _depth, budget) do
    json = lazy_term(text)
    {json, spend(budget, text_bytes(json, 0), ctx)}
  end

  defp decode(value, _ctx, _depth, _budget) do
    kind =
      case elem(value, 0) do
        kind when kind in [:funref, :erl_func, :erl_mfa] -> "a function"
        :usdref -> "userdata"
        other -> inspect(other)
      end

    raise ArgumentError, "#{kind} cannot be written as JSON"
  end

  # A large array built an element at a time, as its values in order: an
  # element built as the table or value the array holds, one never read as
  # `{:json_text, text}`, its text, written and read as an untouched
  # table's is. The array's text is read once.
  defp partial_values({side, start, length, _count, built}, st) do
    doc = doc_of(side, st)
    text = JsonDoc.bytes(doc, start, length)

    doc
    |> JsonDoc.fold_elements(start, {[], 1}, fn {at, size}, {acc, i} ->
      value =
        case Map.fetch(built, i) do
          :error -> {:json_text, binary_part(text, at - start, size)}
          {:ok, value} -> value
        end

      {[value | acc], i + 1}
    end)
    |> elem(0)
    |> :lists.reverse()
  end

  # A table as JSON reads it: an array's values, 1..n, or an object's
  # entries in their recorded order and then the keys the script added.
  #
  # An object as `json.decode` and `obj` leave it, its keys all in its
  # recorded order and nothing at an index, is read by that order alone,
  # without the two lists of everything the table holds.
  defp table_entries(tref, %{markers: %{object_mt: object_mt}} = ctx) do
    case :luerl_heap.get_table(tref, ctx.st) do
      table(a: array, d: dict, meta: ^object_mt) = table ->
        recorded = Map.get(ctx.orders, tref, [])
        ordered = ordered_entries(order_of(recorded), dict)

        if not nulls?(recorded) and :array.sparse_size(array) == 0 and
             length(ordered) == :ttdict.size(dict),
           do: {:object, ordered},
           else: any_table_entries(tref, table, ctx)

      table ->
        any_table_entries(tref, table, ctx)
    end
  end

  # Whether a table's recorded shape has names written without a value.
  defp nulls?({:written, _, _, _, _, [_ | _]}), do: true
  defp nulls?(_recorded), do: false

  defp any_table_entries(tref, table(a: array, d: dict, meta: meta), ctx) do
    indexed = :array.sparse_to_orddict(array)
    keyed = :ttdict.to_list(dict)
    recorded = shape_in(meta) || Map.get(ctx.orders, tref, [])

    if array?(recorded, meta, indexed, keyed, ctx.markers),
      do: {:array, array_values(indexed, keyed)},
      else: {:object, object_entries(recorded, indexed, keyed, dict, ctx)}
  end

  defp spend(budget, bytes, ctx) when bytes > budget, do: throw({:too_large, ctx.budget})
  defp spend(budget, bytes, _ctx), do: budget - bytes

  # A table with a name written without a value is an object whatever else
  # it got.
  defp array?(recorded, meta, indexed, keyed, markers),
    do: not nulls?(recorded) and array?(meta, indexed, keyed, markers)

  defp array?(meta, _indexed, keyed, %{array_mt: meta}), do: Enum.all?(keyed, &index_key?/1)
  defp array?(meta, _indexed, _keyed, %{object_mt: meta}), do: false
  defp array?(_meta, [], [], _markers), do: false

  defp array?(_meta, indexed, [], _markers),
    do: indexed |> List.last() |> elem(0) == length(indexed)

  defp array?(_meta, _indexed, _keyed, _markers), do: false

  defp index_key?({key, _value}), do: is_integer(key) and key >= 1

  # 1..n, the largest index naming n; an index without a value is null.
  defp array_values(indexed, keyed) do
    entries = if keyed == [], do: indexed, else: Enum.sort(indexed ++ keyed)

    case List.last(entries) do
      nil ->
        []

      {n, _value} when n == length(entries) ->
        Enum.map(entries, &elem(&1, 1))

      {n, _value} ->
        present = Map.new(entries)
        Enum.map(1..n, &Map.get(present, &1))
    end
  end

  # The recorded key order first (the keys still there), then the keys the
  # script added.
  defp object_entries(
         {:written, order, _tree, _texts, _count, [_ | _] = nulls},
         indexed,
         keyed,
         dict,
         %{nulls?: true}
       ) do
    ordered =
      Enum.flat_map(order, fn name ->
        case :ttdict.find(name, dict) do
          {:ok, value} -> [{name, value}]
          :error -> if name in nulls, do: [{name, nil}], else: []
        end
      end)

    ordered ++ Enum.reject(indexed ++ keyed, fn {key, _value} -> key in order end)
  end

  defp object_entries(recorded, indexed, keyed, dict, _ctx) do
    order = order_of(recorded)
    ordered = ordered_entries(order, dict)

    if length(ordered) == length(indexed) + length(keyed) do
      ordered
    else
      known = MapSet.new(order)
      ordered ++ Enum.reject(indexed ++ keyed, fn {key, _value} -> MapSet.member?(known, key) end)
    end
  end

  defp ordered_entries([key | rest], dict) do
    case :ttdict.find(key, dict) do
      {:ok, value} -> [{key, value} | ordered_entries(rest, dict)]
      :error -> ordered_entries(rest, dict)
    end
  end

  defp ordered_entries([], _dict), do: []

  @doc false
  # `json.encode`'s text straight from the Lua value, as `from_lua/4` and
  # `Plugin.JsonPath.encode!/1` would write it, byte for byte, with the same
  # errors and the same `budget`: appended to one binary as the tables are
  # read, so neither the JSON term nor its iodata is ever built beside the
  # tables (the term was about six times the text, the iodata twelve).
  @spec encode_lua(term(), tuple(), markers(), non_neg_integer()) :: binary()
  def encode_lua(value, st, markers, budget) do
    ctx = context(st, markers, budget, true)
    {text, _left} = write_lua(value, ctx, 0, budget, <<>>)
    text
  end

  defp write_lua(_value, _ctx, depth, _budget, _acc) when depth > @max_depth,
    do:
      raise(
        ArgumentError,
        "nesting deeper than #{@max_depth} levels (a table that contains itself?)"
      )

  defp write_lua(value, ctx, _depth, budget, acc) when is_binary(value),
    do: {write_scalar(value, acc), spend(budget, byte_size(value), ctx)}

  defp write_lua(value, _ctx, _depth, budget, acc)
       when is_number(value) or is_boolean(value) or is_nil(value),
       do: {write_scalar(value, acc), budget}

  defp write_lua({:tref, _index} = tref, %{markers: markers} = ctx, depth, budget, acc) do
    cond do
      tref == markers.null ->
        {<<acc::binary, "null">>, budget}

      tref == markers.omit ->
        raise ArgumentError,
              "omit_blank(...) leaves a value out of obj(...), arr(...) or { name = ... } only; " <>
                "elsewhere test it with blank(v)"

      # An untouched table's text, written again as the tables would be.
      is_map_key(ctx.lazy, tref) ->
        {acc, bytes} = lazy_text(entry_text(Map.fetch!(ctx.lazy, tref), ctx.st), acc)
        {acc, spend(budget, bytes, ctx)}

      is_map_key(ctx.partial, tref) ->
        values = partial_values(Map.fetch!(ctx.partial, tref), ctx.st)
        write_values(values, ctx, depth + 1, budget, <<acc::binary, ?[>>)

      true ->
        with :no <- write_known(tref, ctx, depth + 1, budget, acc),
             do: write_table(tref, ctx, depth, budget, acc)
    end
  end

  defp write_lua({:json_text, text}, ctx, _depth, budget, acc) do
    {acc, bytes} = lazy_text(text, acc)
    {acc, spend(budget, bytes, ctx)}
  end

  defp write_lua(value, ctx, depth, budget, _acc), do: decode(value, ctx, depth, budget)

  defp write_table(tref, ctx, depth, budget, acc) do
    case table_entries(tref, ctx) do
      {:array, values} ->
        write_values(values, ctx, depth + 1, budget, <<acc::binary, ?[>>)

      {:object, entries} ->
        write_entries(entries, ctx, depth + 1, budget, <<acc::binary, ?{>>)
    end
  end

  # An object of a shape that has its key texts, and just the keys of its
  # order, written with them, or an array of nothing but its values: what
  # `write_table/5` writes, without a list of the table's entries and a
  # pass over each key. `:no` for any other table.
  #
  # Past the depth limit it is `:no` too: `write_table/5` has the error.
  defp write_known(_tref, _ctx, depth, _budget, _acc) when depth > @max_depth, do: :no

  defp write_known(
         tref,
         %{markers: %{object_mt: object_mt, array_mt: array_mt}} = ctx,
         depth,
         budget,
         acc
       ) do
    case :luerl_heap.get_table(tref, ctx.st) do
      table(a: array, d: dict, meta: ^object_mt) ->
        with %{^tref => {_order, tree, [_ | _] = texts, count}} <- ctx.orders,
             true <- :array.sparse_size(array) == 0 do
          case tree_values(tree, dict, []) do
            :no -> write_changed(texts, dict, count, ctx, depth, budget, acc)
            values -> write_fields(texts, List.to_tuple(values), ctx, depth, budget, acc)
          end
        else
          _other -> :no
        end

      table(a: array, d: dict, meta: {:written, _names, tree, [_ | _] = texts, _count, _nulls}) ->
        with true <- :array.sparse_size(array) == 0,
             values when is_list(values) <- tree_values(tree, dict, []) do
          write_fields(texts, List.to_tuple(values), ctx, depth, budget, acc)
        else
          _other -> :no
        end

      table(a: array, d: :empty, meta: ^array_mt) ->
        case :array.to_list(array) do
          [_zero | values] ->
            if :lists.member(nil, values),
              do: :no,
              else: write_values(values, ctx, depth, budget, <<acc::binary, ?[>>)

          [] ->
            :no
        end

      _other ->
        :no
    end
  end

  # An object the script stored keys in, whose tree may have another form.
  defp write_changed(texts, dict, count, ctx, depth, budget, acc) do
    with true <- :ttdict.size(dict) == count,
         values when is_list(values) <- shape_values(texts, dict, []) do
      write_shape_entries(texts, values, ctx, depth, budget, acc)
    else
      _other -> :no
    end
  end

  # The values of `dict` from the left, when it is `tree` with other
  # values: the keys are mostly the tree's own, compared as references.
  # `:no` when a key or the form differs.
  defp tree_values(:empty, :empty, values), do: values

  defp tree_values({:empty, key, _at, :empty}, {:empty, key, value, :empty}, values),
    do: [value | values]

  defp tree_values({left, key, _at, right}, {own_left, key, value, own_right}, values) do
    with [_ | _] = values <- tree_values(right, own_right, values),
         do: tree_values(left, own_left, [value | values])
  end

  defp tree_values(
         {:empty, key_1, _, :empty, key_2, _, :empty},
         {:empty, key_1, value_1, :empty, key_2, value_2, :empty},
         values
       ),
       do: [value_1, value_2 | values]

  defp tree_values(
         {left, key_1, _, middle, key_2, _, right},
         {own_left, key_1, value_1, own_middle, key_2, value_2, own_right},
         values
       ) do
    with [_ | _] = values <- tree_values(right, own_right, values),
         [_ | _] = values <- tree_values(middle, own_middle, [value_2 | values]),
         do: tree_values(left, own_left, [value_1 | values])
  end

  defp tree_values(_tree, _dict, _values), do: :no

  # Key and value in one append where the value is a plain string or an
  # integer, which most are. A key without a value has its null in the text.
  defp write_fields([{_key, text, bytes, nil} | rest], values, ctx, depth, budget, acc),
    do:
      write_fields(
        rest,
        values,
        ctx,
        depth,
        spend(budget, bytes, ctx),
        <<acc::binary, text::binary>>
      )

  defp write_fields([{_key, text, bytes, at} | rest], values, ctx, depth, budget, acc) do
    budget = spend(budget, bytes, ctx)

    {acc, budget} =
      case elem(values, at) do
        value when is_binary(value) ->
          acc =
            if plain_text?(value),
              do: <<acc::binary, text::binary, ?", value::binary, ?">>,
              else: write_scalar(value, <<acc::binary, text::binary>>)

          {acc, spend(budget, byte_size(value), ctx)}

        value when is_integer(value) ->
          {<<acc::binary, text::binary, Integer.to_string(value)::binary>>, budget}

        value ->
          write_lua(value, ctx, depth, budget, <<acc::binary, text::binary>>)
      end

    write_fields(rest, values, ctx, depth, budget, acc)
  end

  defp write_fields([], _values, _ctx, _depth, budget, acc), do: {<<acc::binary, ?}>>, budget}

  # The values of an object by its order's key texts. As many keys as the
  # order has, but not the same ones, is an object the script took a key
  # from and gave another: `:no`. Looked up before anything is written, so
  # no object is written twice (nested ones would double it a level).
  defp shape_values([{key, _text, _bytes, _at} | rest], dict, values) do
    case :ttdict.find(key, dict) do
      {:ok, value} -> shape_values(rest, dict, [value | values])
      :error -> :no
    end
  end

  defp shape_values([], _dict, values), do: Enum.reverse(values)

  defp write_shape_entries(
         [{_key, text, bytes, _at} | rest],
         [value | values],
         ctx,
         depth,
         budget,
         acc
       ) do
    budget = spend(budget, bytes, ctx)
    {acc, budget} = write_lua(value, ctx, depth, budget, <<acc::binary, text::binary>>)
    write_shape_entries(rest, values, ctx, depth, budget, acc)
  end

  defp write_shape_entries([], [], _ctx, _depth, budget, acc),
    do: {<<acc::binary, ?}>>, budget}

  defp write_values([], _ctx, _depth, budget, acc), do: {<<acc::binary, ?]>>, budget}

  defp write_values([value | rest], ctx, depth, budget, acc) do
    {acc, budget} = write_lua(value, ctx, depth, budget, acc)
    write_more_values(rest, ctx, depth, budget, acc)
  end

  defp write_more_values([], _ctx, _depth, budget, acc), do: {<<acc::binary, ?]>>, budget}

  defp write_more_values([value | rest], ctx, depth, budget, acc) do
    {acc, budget} = write_lua(value, ctx, depth, budget, <<acc::binary, ?,>>)
    write_more_values(rest, ctx, depth, budget, acc)
  end

  defp write_entries([], _ctx, _depth, budget, acc), do: {<<acc::binary, ?}>>, budget}

  defp write_entries([entry | rest], ctx, depth, budget, acc) do
    {acc, budget} = write_entry(entry, ctx, depth, budget, acc)
    write_more_entries(rest, ctx, depth, budget, acc)
  end

  defp write_more_entries([], _ctx, _depth, budget, acc), do: {<<acc::binary, ?}>>, budget}

  defp write_more_entries([entry | rest], ctx, depth, budget, acc) do
    {acc, budget} = write_entry(entry, ctx, depth, budget, <<acc::binary, ?,>>)
    write_more_entries(rest, ctx, depth, budget, acc)
  end

  defp write_entry({key, value}, ctx, depth, budget, acc) do
    key = object_key(key)
    budget = spend(budget, byte_size(key), ctx)
    write_lua(value, ctx, depth, budget, <<write_scalar(key, acc)::binary, ?:>>)
  end

  # A string of printable ASCII with nothing to escape, which most keys
  # and values are, is written between its quotes as it stands: the bytes
  # `JsonPath.scalar_text/1` gives, without its pass and its copy.
  defp write_scalar(value, acc) when is_binary(value) do
    if plain_text?(value),
      do: <<acc::binary, ?", value::binary, ?">>,
      else: <<acc::binary, JsonPath.scalar_text(value)::binary>>
  end

  defp write_scalar(value, acc), do: <<acc::binary, JsonPath.scalar_text(value)::binary>>

  # Whether a string is written between quotes as it is: printable
  # ASCII with no quote and no backslash.
  #
  # Seven bytes are tested at a time, as one integer that stays a small
  # one: a byte's top bit comes out set where the byte is 0x7F or more
  # (adding one), under 0x20 (taking 0x20 away), or a quote or backslash
  # (zero after an exclusive or, taking one away). A borrow can only come
  # from a byte that is itself a hit, so "none" is exact.
  @ones 0x01010101010101
  @tops 0x80808080808080

  defp plain_text?(<<word::56, rest::binary>>) do
    quotes = Bitwise.bxor(word, ?" * @ones)
    slashes = Bitwise.bxor(word, ?\\ * @ones)

    hits =
      (word + @ones)
      |> Bitwise.bor(word)
      |> Bitwise.bor(Bitwise.band(word - 0x20 * @ones, Bitwise.bnot(word)))
      |> Bitwise.bor(Bitwise.band(quotes - @ones, Bitwise.bnot(quotes)))
      |> Bitwise.bor(Bitwise.band(slashes - @ones, Bitwise.bnot(slashes)))

    Bitwise.band(hits, @tops) == 0 and plain_text?(rest)
  end

  defp plain_text?(rest), do: plain_bytes?(rest)

  defp plain_bytes?(<<byte, rest::binary>>)
       when byte >= 0x20 and byte < 0x7F and byte != ?" and byte != ?\\,
       do: plain_bytes?(rest)

  defp plain_bytes?(<<>>), do: true
  defp plain_bytes?(_other), do: false

  defp object_key(key) when is_binary(key), do: key
  defp object_key(key) when is_integer(key), do: Integer.to_string(key)
  defp object_key(key) when is_float(key), do: :erlang.float_to_binary(key, [:short])

  defp object_key(key),
    do: raise(ArgumentError, "a table key of type #{lua_type(key)} cannot be a JSON object key")

  defp lua_type(key) when is_boolean(key), do: "boolean"
  defp lua_type({:tref, _index}), do: "table"
  defp lua_type(_key), do: "function"

  ## Helpers, called by Luerl with the arguments and the state

  @doc false
  # `pipeline.call(name[, inputs])`: asks the process running the step to
  # run the pipeline with `inputs` (a table, its `input`) (`Script.Sandbox`)
  # and waits for it; `req` and `res` are then what the call left, `vars` the
  # script's own as they were (the callee's variables are its own).
  # Returns the callee's result, or true when it has none; a failure is
  # raised with the called pipeline's message.
  def lua_pipeline_call([name | rest], st) when is_binary(name) do
    markers = :luerl.get_private(@markers, st)

    with {:ok, inputs} <- call_inputs(rest, st, markers),
         %{pid: pid, ref: ref} <- :luerl.get_private(@pipeline_call, st) do
      # What the run read from a secret store goes with the call, so the
      # called pipeline's failure, which becomes the step's, is scrubbed of
      # it: the script may have passed it on in the name or the inputs.
      send(pid, {:call_pipeline, ref, self(), {name, inputs, StoreApi.scrubbed(st)}})

      receive do
        {^ref, :call_reply, {:ok, env}} ->
          st = put_messages(Map.delete(env, :vars), st, markers)

          case Map.get(env, :result) do
            nil ->
              {[true], st}

            result ->
              {value, st} = to_lua(result, st, markers)
              {[value], st}
          end

        {^ref, :call_reply, {:error, message}} ->
          lua_error("pipeline.call(#{inspect(name)}): #{message}", st)
      end
    else
      {:error, message} -> lua_error("pipeline.call(#{inspect(name)}): #{message}", st)
      nil -> lua_error("pipeline.call is not available in this step", st)
    end
  end

  def lua_pipeline_call(_args, st),
    do: lua_error("pipeline.call: expects the name of a pipeline", st)

  # The inputs a script passes: a table of name to JSON value, or none.
  defp call_inputs([], _st, _markers), do: {:ok, %{}}
  defp call_inputs([nil | _rest], _st, _markers), do: {:ok, %{}}

  defp call_inputs([{:tref, _index} = table | _rest], st, markers) do
    case from_lua(table, st, markers, Limits.cap(st) || 1_048_576, nulls: :nested) do
      %OrderedObject{values: values} ->
        {:ok, Map.new(values, fn {k, v} -> {k, plain_json(v)} end)}

      [] ->
        {:ok, %{}}

      _list ->
        {:error, "the inputs are a table of names to values, not a list"}
    end
  rescue
    error in ArgumentError -> {:error, "the inputs: #{Exception.message(error)}"}
  catch
    {:too_large, _bytes} -> {:error, "the inputs are too large"}
  end

  defp call_inputs([_other | _rest], _st, _markers),
    do: {:error, "the inputs are a table of names to values"}

  defp plain_json(%OrderedObject{values: values}),
    do: Map.new(values, fn {k, v} -> {k, plain_json(v)} end)

  defp plain_json(list) when is_list(list), do: Enum.map(list, &plain_json/1)
  defp plain_json(value), do: value

  @doc false
  # `tenant.var(name)`: a plain tenant variable (`Pipelines.TenantVars`).
  # A name that does not resolve stops the script with an error the step
  # fails with as `unresolved_variable`.
  def lua_tenant_var([name | _rest], st) when is_binary(name),
    do: tenant_value(:plain, name, st)

  def lua_tenant_var(_args, st), do: lua_error("tenant.var: expects a variable's name", st)

  @doc false
  # `tenant.secret(name)`: a secret tenant variable, on both sides. The
  # script gets the reference text, stamped with the exchange's token,
  # never the value: the upstream write resolves it, and toward the client
  # it goes without the token, as `{{secret.NAME}}`
  # (`Pipelines.WireSecrets`).
  def lua_tenant_secret([name | _rest], st) when is_binary(name),
    do: tenant_value(:secret, name, st)

  def lua_tenant_secret(_args, st), do: lua_error("tenant.secret: expects a variable's name", st)

  defp tenant_value(kind, name, st) do
    %{scope: scope, allow_secret?: allow_secret?} =
      :luerl.get_private(@tenant_vars, st) || %{scope: nil, allow_secret?: false}

    case Reads.tenant_var(kind, name, scope, allow_secret?: allow_secret?) do
      {:ok, value} -> {[value], st}
      {:error, message} -> :luerl_lib.lua_error({:unresolved_variable, message}, st)
    end
  end

  @doc false
  # `stream { from = …, as = … }` declares where a Stream script's array
  # is; the proxy reads it from the text before the body arrives
  # (`Script.Reads.stream/1`), so running it does nothing.
  def lua_stream(_args, st), do: {[], st}

  @doc false
  def lua_obj(args, st) do
    markers = :luerl.get_private(@markers, st)
    %{shapes: shapes, empty_array: empty_array} = shared = shared_of(st)

    # Built as `json.decode` builds an object, from the same shared parts: a
    # repeated key keeps its first value.
    {dict, shape, new_shapes} = args |> obj_entries(markers, st, []) |> shaped(shapes, false)
    {tref, st} = store_table(st, empty_array, dict, markers.object_mt)
    st = if new_shapes, do: put_shared(st, %{shared | shapes: new_shapes}), else: st

    orders = :luerl.get_private(@order, st)
    {[tref], :luerl.put_private(@order, Map.put(orders, tref, shape), st)}
  end

  @doc false
  # `{ name = value, … }` in the script (`written_tables/2`): its values
  # put in the tree of its names. A nil is not stored, as in Lua, but the
  # table's shape has the name, so JSON gets a null; what `omit_blank`
  # leaves out is gone altogether. The shape for each set of names without
  # a value is made once, for the first @max_shapes of them; past those a
  # table is stored name by name, its shape the names alone.
  def lua_written({number, shape}, values, st) do
    %{written: written, empty_array: empty_array} = shared = shared_of(st)
    %{omit: omit} = :luerl.get_private(@markers, st)

    {dict, shape, st} =
      if :lists.member(nil, values) or :lists.member(omit, values) do
        key = {number, absent(values, omit, 0)}

        case written do
          %{^key => shape} ->
            {written_dict(shape, values), shape, st}

          _new when map_size(written) < @max_shapes ->
            shape = shape |> order_of() |> written_shape(elem(key, 1))
            st = put_shared(st, %{shared | written: Map.put(written, key, shape)})
            {written_dict(shape, values), shape, st}

          _new ->
            names = order_of(shape)
            {present, nulls} = present(names, values, omit, [], [])
            {present, present_values} = Enum.unzip(present)
            dict = pairs_dict(present, present_values, :ttdict.new())
            {dict, {:written, names, nil, nil, length(present), nulls}, st}
        end
      else
        {written_dict(shape, values), shape, st}
      end

    {tref, st} = store_table(st, empty_array, dict, shape)
    {[tref], st}
  end

  defp written_dict(shape, values), do: shape |> elem(2) |> fill_tree(List.to_tuple(values))

  # The names with a value, newest first, and those with nil.
  defp present([name | names], [nil | values], omit, present, nulls),
    do: present(names, values, omit, present, [name | nulls])

  defp present([_name | names], [omit | values], omit, present, nulls),
    do: present(names, values, omit, present, nulls)

  defp present([name | names], [value | values], omit, present, nulls),
    do: present(names, values, omit, [{name, value} | present], nulls)

  defp present([], [], _omit, present, nulls), do: {present, Enum.reverse(nulls)}

  defp obj_entries([], _markers, _st, entries), do: entries

  defp obj_entries([key, value | rest], markers, st, entries) do
    key = helper_key(key, st)

    cond do
      value == markers.omit -> obj_entries(rest, markers, st, entries)
      value == nil -> obj_entries(rest, markers, st, [{key, markers.null} | entries])
      true -> obj_entries(rest, markers, st, [{key, value} | entries])
    end
  end

  defp obj_entries([_odd], _markers, st, _entries),
    do: lua_error("obj: keys and values must come in pairs (an odd number of arguments)", st)

  defp helper_key(key, _st) when is_binary(key), do: key
  defp helper_key(key, _st) when is_integer(key), do: Integer.to_string(key)
  defp helper_key(key, _st) when is_float(key), do: :erlang.float_to_binary(key, [:short])
  defp helper_key(_key, st), do: lua_error("obj: a key must be a string", st)

  @doc false
  # `merge(a, b, ...)`: a new object with `a`'s keys in their order, then
  # each later table's keys it does not have yet. On a key both have, the
  # later value wins, in the place the key first had, except that two
  # objects are merged the same way (deep): `merge(h, t)` in a `tail`
  # keeps `h.data.n` and `t.data.y`. nil arguments are skipped; the
  # tables given are left as they were.
  def lua_merge(args, st) do
    markers = :luerl.get_private(@markers, st)

    tables =
      Enum.flat_map(args, fn
        nil -> []
        {:tref, _index} = tref when tref != markers.null -> [tref]
        _other -> lua_error("merge: every argument must be a table (or nil)", st)
      end)

    {tref, st} = merge_tables(tables, st, markers)
    {[tref], st}
  end

  # `order` is the keys first seen first (reversed while it grows),
  # `values` the value of each: linear in the keys.
  defp merge_tables(trefs, st, markers) do
    {order, values, st} =
      Enum.reduce(trefs, {[], %{}, st}, fn tref, acc ->
        Enum.reduce(table_pairs(tref, st_of(acc)), acc, fn {key, value}, {order, values, st} ->
          case values do
            # A name without a value takes none away.
            %{^key => _existing} when value == :absent ->
              {order, values, st}

            %{^key => existing} when existing != :absent ->
              {value, st} =
                if object_table?(existing, st, markers) and object_table?(value, st, markers),
                  do: merge_tables([existing, value], st, markers),
                  else: {value, st}

              {order, Map.put(values, key, value), st}

            %{^key => :absent} ->
              {order, Map.put(values, key, value), st}

            _new ->
              {[key | order], Map.put(values, key, value), st}
          end
        end)
      end)

    order = Enum.reverse(order)
    {absent, present} = Enum.split_with(order, &(Map.fetch!(values, &1) == :absent))
    pairs = Enum.map(present, &{&1, Map.fetch!(values, &1)})
    {tref, st} = :luerl_heap.alloc_table(pairs, st)
    st = :luerl_heap.set_metatable(tref, markers.object_mt, st)
    orders = :luerl.get_private(@order, st)

    # Names no table gave a value stay names without one, as in a written
    # table.
    shape = if absent == [], do: order, else: {:written, order, nil, nil, length(present), absent}
    {tref, :luerl.put_private(@order, Map.put(orders, tref, shape), st)}
  end

  defp st_of({_order, _values, st}), do: st

  # A table's pairs in its key order (a decoded, `obj` or written object's),
  # the keys it got later after them. A name written without a value is
  # there as `:absent`.
  defp table_pairs(tref, st) do
    table(a: array, d: dict, meta: meta) = :luerl_heap.get_table(tref, st)
    entries = :array.sparse_to_orddict(array) ++ :ttdict.to_list(dict)
    by_key = Map.new(entries)
    shape = shape_in(meta) || Map.get(:luerl.get_private(@order, st), tref, [])
    order = order_of(shape)
    known = MapSet.new(order)
    nulls = if nulls?(shape), do: elem(shape, 5), else: []

    Enum.flat_map(order, fn key ->
      case by_key do
        %{^key => value} -> [{key, value}]
        _gone -> if key in nulls, do: [{key, :absent}], else: []
      end
    end) ++ Enum.reject(entries, fn {key, _value} -> MapSet.member?(known, key) end)
  end

  # An object, not an array or json.null: what merge merges deep.
  defp object_table?({:tref, _index} = tref, st, markers) when tref != markers.null do
    table(a: array, d: dict, meta: meta) = :luerl_heap.get_table(tref, st)

    not array?(meta, :array.sparse_to_orddict(array), :ttdict.to_list(dict), markers) and
      meta != markers.array_mt
  end

  defp object_table?(_value, _st, _markers), do: false

  @doc false
  # `blank(v)`: nil, json.null, or a string of nothing but whitespace.
  def lua_blank(args, st), do: {[blank?(List.first(args), st)], st}

  @doc false
  # `omit_blank(v)`: `v`, or the marker `obj`, `arr` and a written table
  # leave out.
  def lua_omit_blank(args, st) do
    value = List.first(args)

    if blank?(value, st),
      do: {[:luerl.get_private(@markers, st).omit], st},
      else: {[value], st}
  end

  defp blank?(nil, _st), do: true
  defp blank?(value, _st) when is_binary(value), do: whitespace?(value)
  defp blank?(value, st), do: value == :luerl.get_private(@markers, st).null

  defp whitespace?(<<byte, rest::binary>>) when byte in ~c" \t\r\n\f\v", do: whitespace?(rest)
  defp whitespace?(<<>>), do: true
  defp whitespace?(_other), do: false

  @doc false
  def lua_arr(args, st) do
    markers = :luerl.get_private(@markers, st)

    {tref, st} = store_array(arr_values(args, markers), st, markers)
    {[tref], st}
  end

  defp arr_values([], _markers), do: []

  defp arr_values([value | rest], markers) do
    cond do
      value == markers.omit -> arr_values(rest, markers)
      value == nil -> [markers.null | arr_values(rest, markers)]
      true -> [value | arr_values(rest, markers)]
    end
  end

  # `values` (none of them nil) as a new array table of 1..n, as
  # `json.decode` builds one.
  defp store_array(values, st, markers),
    do: store_table(st, :array.from_list([nil | values], nil), :ttdict.new(), markers.array_mt)

  @doc false
  def lua_map([{:tref, _index} = list, fun | _rest], st) do
    markers = :luerl.get_private(@markers, st)
    {values, st} = map_from(list, fun, 1, st, [])
    {tref, st} = store_array(:lists.reverse(values), st, markers)
    {[tref], st}
  end

  def lua_map(_args, st), do: lua_error("map: expects a table and a function", st)

  defp map_from(list, fun, index, st, acc) do
    case :luerl_heap.raw_get_table_key(list, index, st) do
      nil ->
        {acc, st}

      element ->
        {results, st} = :luerl_emul.functioncall(fun, [element, index], st)

        acc =
          case results do
            [nil | _rest] -> acc
            [] -> acc
            [value | _rest] -> [value | acc]
          end

        map_from(list, fun, index + 1, st, acc)
    end
  end

  @doc false
  # `json.decode(s)` builds a table when the script first touches it
  # (`decode_lazy/3`), unless the text is at most `eager_default_bytes/0`,
  # which is built at once; `json.decode(s, {lazy = false})` builds them
  # all at once whatever the size (`decode_to_lua/4`), for a script that
  # reads all of the body and would rather not pay for the level scans,
  # and `{lazy = true}` builds none. A text nested deeper than
  # `@eager_max_depth` is decoded lazily all the same: `json.encode` refuses
  # tables deeper than `@max_depth`, and a part left as its text has no
  # such limit.
  def lua_json_decode([text | rest], st) when is_binary(text) do
    decode =
      case option(rest, "lazy", "json.decode", st) do
        nil ->
          if byte_size(text) <= eager_default_bytes(), do: &decode_eager/3, else: &decode_lazy/3

        true ->
          &decode_lazy/3

        false ->
          &decode_eager/3

        _other ->
          lua_error("json.decode: lazy must be true or false", st)
      end

    case decode.(text, st, :luerl.get_private(@markers, st)) do
      {:ok, value, st} -> {[value], st}
      {:error, message} -> lua_error("json.decode: " <> message, st)
    end
  end

  def lua_json_decode(_args, st), do: lua_error("json.decode: expects a string", st)

  @doc false
  # The longest text a `json.decode(s)` without the option builds at once.
  # On an order of 9 KB the lazy decode is the dearer one whatever the
  # script does with it: mapped field by field 392 microseconds against
  # 172, two fields changed 169 against 110, three fields read 58 against
  # 62. At 26 KB three fields read cost 142 against 123 and the mapping
  # 547 against 942; at 51 KB 313 against 221.
  def eager_default_bytes, do: 32_768

  defp decode_eager(text, st, markers) do
    with {:error, :too_deep} <- decode_to_lua(text, st, markers, @eager_max_depth),
         do: decode_lazy(text, st, markers)
  end

  @doc false
  # `json.encode(value, {omit_nulls = "objects", omit_empty = true})`: what
  # `Script.Omit` leaves out is left out of the text.
  def lua_json_encode([value | rest], st) do
    markers = :luerl.get_private(@markers, st)

    omit =
      case Omit.parse(
             option(rest, "omit_nulls", "json.encode", st),
             option(rest, "omit_empty", "json.encode", st)
           ) do
        {:ok, omit} -> omit
        {:error, message} -> lua_error("json.encode: " <> message, st)
      end

    string =
      case omit do
        %{nulls: nil, empty: false} ->
          encode_lua(value, st, markers, Limits.cap(st))

        omit ->
          value
          |> from_lua(st, markers, Limits.cap(st), nulls: true)
          |> Omit.prune(omit)
          |> JsonPath.encode!()
      end

    case Limits.check(byte_size(string), st) do
      :ok ->
        {[string], put_encoded(st, :json, string)}

      {:error, message} ->
        lua_error("json.encode: #{message}", st)
    end
  rescue
    error in [ArgumentError, Jason.EncodeError, Protocol.UndefinedError] ->
      lua_error("json.encode: #{Exception.message(error)}", st)
  catch
    {:too_large, cap} -> lua_error("json.encode: the result would be over #{cap} bytes", st)
  end

  def lua_json_encode([], st), do: lua_error("json.encode: expects a value", st)

  ## XML helpers

  @doc false
  def lua_xml_decode([text | _rest], st) when is_binary(text) do
    case Xml.decode(text) do
      {:ok, root} ->
        {value, st} = to_lua(root, st, :luerl.get_private(@markers, st))
        {[value], st}

      {:error, message} ->
        lua_error("xml.decode: " <> message, st)
    end
  end

  def lua_xml_decode(_args, st), do: lua_error("xml.decode: expects a string", st)

  @doc false
  def lua_xml_encode([node | rest], st) do
    declaration? = truthy?(option(rest, "declaration", "xml.encode", st))

    with {:ok, iodata} <- Xml.encode(read_tree(node, "xml.encode", st), declaration: declaration?),
         :ok <- Limits.check(:erlang.iolist_size(iodata), st) do
      string = IO.iodata_to_binary(iodata)
      {[string], put_encoded(st, :xml, string)}
    else
      {:error, message} -> lua_error("xml.encode: " <> message, st)
    end
  end

  def lua_xml_encode([], st), do: lua_error("xml.encode: expects an element", st)

  @doc false
  def lua_xml_element([name | rest], st) when is_binary(name) do
    if not Xml.name?(name), do: lua_error("xml.element: the name is not a valid XML name", st)
    markers = :luerl.get_private(@markers, st)

    {attrs, st} =
      case Enum.at(rest, 0) do
        nil -> new_object(st, markers)
        {:tref, _index} = attrs -> {attrs, st}
        _other -> lua_error("xml.element: attrs must be a table or nil", st)
      end

    {children, st} =
      case Enum.at(rest, 1) do
        nil ->
          {children, st} = :luerl_heap.alloc_table([], st)
          {children, :luerl_heap.set_metatable(children, markers.array_mt, st)}

        # A table constructor with a nil in it (`{ a, nil, c }`) has a hole,
        # which only an array-marked table reads past.
        {:tref, _index} = children ->
          meta = :luerl_heap.get_metatable(children, st)

          if meta == nil or shape_in(meta) != nil,
            do: {children, :luerl_heap.set_metatable(children, markers.array_mt, st)},
            else: {children, st}

        _other ->
          lua_error("xml.element: children must be a table or nil", st)
      end

    {element, st} =
      :luerl_heap.alloc_table([{"name", name}, {"attrs", attrs}, {"children", children}], st)

    st = :luerl_heap.set_metatable(element, markers.object_mt, st)
    orders = :luerl.get_private(@order, st)
    order = ["name", "attrs", "children"]
    {[element], :luerl.put_private(@order, Map.put(orders, element, order), st)}
  end

  def lua_xml_element(_args, st), do: lua_error("xml.element: expects a name (a string)", st)

  defp new_object(st, markers) do
    {tref, st} = :luerl_heap.alloc_table([], st)
    st = :luerl_heap.set_metatable(tref, markers.object_mt, st)
    orders = :luerl.get_private(@order, st)
    {tref, :luerl.put_private(@order, Map.put(orders, tref, []), st)}
  end

  @doc false
  def lua_xml_find(args, st) do
    case args |> path_matches("xml.find", st) |> Enum.take(1) do
      [element] -> {[element], st}
      [] -> {[nil], st}
    end
  end

  @doc false
  def lua_xml_findall(args, st) do
    markers = :luerl.get_private(@markers, st)

    entries =
      args
      |> path_matches("xml.findall", st)
      |> Enum.with_index(1)
      |> Enum.map(fn {element, index} -> {index, element} end)

    {tref, st} = :luerl_heap.alloc_table(entries, st)
    {[tref], :luerl_heap.set_metatable(tref, markers.array_mt, st)}
  end

  # The elements at a path of child names below the node, lazily, in
  # document order. The elements are the tables themselves, so a script
  # that changes one changes the tree.
  defp path_matches([{:tref, _index} = node, path | _rest], name, st) when is_binary(path) do
    steps = String.split(path, "/")
    if Enum.any?(steps, &(&1 == "")), do: lua_error("#{name}: the path has an empty step", st)

    Enum.reduce(steps, [node], fn step, nodes ->
      Stream.flat_map(nodes, &child_elements(&1, step, st))
    end)
  end

  defp path_matches(_args, name, st),
    do: lua_error("#{name}: expects an element and a path (a string)", st)

  defp child_elements(node, step, st) do
    case :luerl_heap.raw_get_table_key(node, "children", st) do
      {:tref, _index} = children ->
        Stream.unfold(1, fn index ->
          case :luerl_heap.raw_get_table_key(children, index, st) do
            nil -> nil
            child -> {child, index + 1}
          end
        end)
        |> Stream.filter(&named?(&1, step, st))

      _none ->
        []
    end
  end

  defp named?({:tref, _index} = child, step, st) do
    case :luerl_heap.raw_get_table_key(child, "name", st) do
      name when is_binary(name) -> step == "*" or name == step
      _other -> false
    end
  end

  defp named?(_text, _step, _st), do: false

  @doc false
  def lua_xml_text([text | _rest], st) when is_binary(text), do: {[text], st}

  def lua_xml_text([node | _rest], st) do
    with {:ok, text} <- Xml.text(read_tree(node, "xml.text", st)),
         :ok <- Limits.check(byte_size(text), st) do
      {[text], st}
    else
      {:error, message} -> lua_error("xml.text: " <> message, st)
    end
  end

  def lua_xml_text([], st), do: lua_error("xml.text: expects an element or a string", st)

  @doc false
  def lua_xml_attr([{:tref, _index} = node, name | _rest], st) when is_binary(name) do
    markers = :luerl.get_private(@markers, st)

    value =
      case :luerl_heap.raw_get_table_key(node, "attrs", st) do
        {:tref, _index} = attrs -> :luerl_heap.raw_get_table_key(attrs, name, st)
        _none -> nil
      end

    {[if(value == markers.null, do: nil, else: value)], st}
  end

  def lua_xml_attr(_args, st),
    do: lua_error("xml.attr: expects an element and a name (a string)", st)

  @doc false
  def lua_xml_totable([node | rest], st) do
    arrays =
      case option(rest, "arrays", "xml.totable", st) do
        nil -> []
        {:tref, _index} = arrays -> arrays |> read_tree("xml.totable", st) |> names(st)
        _other -> lua_error("xml.totable: arrays must be a table of names", st)
      end

    case Xml.totable(read_tree(node, "xml.totable", st), arrays: arrays) do
      {:ok, json} ->
        {value, st} = to_lua(json, st, :luerl.get_private(@markers, st))
        {[value], st}

      {:error, message} ->
        lua_error("xml.totable: " <> message, st)
    end
  end

  def lua_xml_totable([], st), do: lua_error("xml.totable: expects an element", st)

  defp names(list, st) when is_list(list) do
    if Enum.all?(list, &is_binary/1),
      do: list,
      else: lua_error("xml.totable: arrays must be a table of names", st)
  end

  defp names(%OrderedObject{values: []}, _st), do: []
  defp names(_other, st), do: lua_error("xml.totable: arrays must be a table of names", st)

  # The value of `key` in the options table, the argument after the node.
  defp option([], _key, _name, _st), do: nil
  defp option([nil | _rest], _key, _name, _st), do: nil

  defp option([{:tref, _index} = opts | _rest], key, name, st) do
    if lazy?(opts, st) do
      # Options from a decoded table the script has not touched: its level
      # is built in a copy of the state to read them, so an option that is
      # a table would name one only that copy holds.
      case :luerl_heap.raw_get_table_key(opts, key, materialise(opts, st)) do
        {:tref, _index} -> lua_error("#{name}: the option #{key} cannot be a table", st)
        value -> value
      end
    else
      :luerl_heap.raw_get_table_key(opts, key, st)
    end
  end

  defp option(_rest, _key, name, st), do: lua_error("#{name}: options must be a table", st)

  defp truthy?(value), do: value not in [nil, false]

  # A Lua value read the way `json.encode` reads it: tables as ordered
  # objects and lists, strings counted against the string cap.
  defp read_tree(value, name, st) do
    from_lua(value, st, :luerl.get_private(@markers, st), Limits.cap(st))
  rescue
    error in [ArgumentError] -> lua_error("#{name}: #{Exception.message(error)}", st)
  catch
    {:too_large, cap} -> lua_error("#{name}: the tree holds over #{cap} bytes of text", st)
  end

  @doc false
  def lua_null_tostring(_args, st), do: {["null"], st}

  # `fail(type, message, status)` (see the module doc): the rules of a Fail
  # step's settings, so a script fails exactly as that step would.
  @max_fail_message_bytes 2_000

  @doc false
  def lua_fail(args, st) do
    [type, message, status | _rest] = args ++ [nil, nil, nil]

    with {:ok, type} <- fail_type(type),
         {:ok, message} <- fail_message(message),
         {:ok, status} <- fail_status(status) do
      :luerl_lib.lua_error({:script_fail, type, message, status}, st)
    else
      {:error, problem} -> lua_error("fail: " <> problem, st)
    end
  end

  defp fail_type(nil), do: {:ok, "failed"}

  defp fail_type(type) when is_binary(type) do
    if PluginError.valid_type?(type),
      do: {:ok, type},
      else:
        {:error,
         "the type #{inspect(type)} must be lowercase letters, digits, - and _, " <>
           "starting with a letter or digit (at most 64)"}
  end

  defp fail_type(_other), do: {:error, "the type must be text"}

  defp fail_message(nil), do: {:ok, "failed on purpose"}

  defp fail_message(message)
       when is_binary(message) and byte_size(message) <= @max_fail_message_bytes,
       do: {:ok, message}

  defp fail_message(message) when is_binary(message),
    do: {:error, "the message is over #{@max_fail_message_bytes} bytes"}

  defp fail_message(_other), do: {:error, "the message must be text"}

  defp fail_status(nil), do: {:ok, nil}
  defp fail_status(status) when is_integer(status) and status in 100..599, do: {:ok, status}

  defp fail_status(status) when is_float(status) and status == trunc(status),
    do: fail_status(trunc(status))

  defp fail_status(status), do: {:error, "the status #{inspect(status)} is not in 100..599"}

  # `string.gmatch(s, pattern)`: Luerl 1.5.1 has none (its `gmatch`
  # raises "bad argument" for every call), so the state gets this one,
  # built on Luerl's `string.find`. As in Lua 5.4, each call of the
  # iterator returns the next match's captures, or the whole match when the
  # pattern has none; an empty match where the previous match ended is
  # skipped; a leading `^` is a plain character, not an anchor.
  @doc false
  def lua_gmatch(args, st) do
    case :luerl_lib.conv_list(args, [:lua_string, :lua_string]) do
      [s, pattern] ->
        pattern = if String.starts_with?(pattern, "^"), do: "%" <> pattern, else: pattern
        key = {:gmatch, make_ref()}
        st = :luerl.put_private(key, {1, nil}, st)
        {iterator, st} = :luerl.encode(fn _args, st -> gmatch_next(s, pattern, key, st) end, st)
        {[iterator], st}

      _error ->
        :luerl_lib.badarg_error(:gmatch, args, st)
    end
  end

  defp gmatch_next(s, pattern, key, st) do
    {from, last} = :luerl.get_private(key, st)

    case from <= byte_size(s) + 1 and :luerl_lib_string.find(nil, [s, pattern, from], st) do
      {[start, stop | _captures], st} when stop < start and stop == last ->
        gmatch_next(s, pattern, key, :luerl.put_private(key, {start + 1, last}, st))

      {[start, stop | captures], st} ->
        st = :luerl.put_private(key, {stop + 1, stop}, st)

        if captures == [],
          do: {[binary_part(s, start - 1, stop - start + 1)], st},
          else: {captures, st}

      _none ->
        {[nil], st}
    end
  end

  defp lua_error(message, st), do: :luerl_lib.lua_error({:error_message, message}, st)
end
