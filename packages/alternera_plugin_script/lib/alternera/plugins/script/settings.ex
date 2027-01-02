defmodule Alternera.Plugins.Script.Settings do
  @moduledoc """
  Prepares a Script step's settings once the SDK cast them against
  `Plugins.Script.settings_schema/0` (`opts/1`, the plugin's
  `settings_opts/1`), and words them for the pipeline list
  (`describe/1`). The schema checks the direction, the language, the
  source's type and size, the mode, the declared outputs' shape and count,
  and the To list; what it cannot say is checked here, keyed at its field.

      %{"direction" => "response", "language" => "lua", "source" => "return string.upper(body)"}

  `direction` is `request` or `response`; `language` is `lua`, the only
  engine today (another can come under the same plugin id), and taken as
  `lua` when absent; `source` is the script, at most 64 KiB. The source is
  parsed, not run, so a syntax error refuses the write with its line. A
  step without a source (absent or blank) is kept and does nothing, as a
  Transform step without actions does. `target` (`Plugin.Location`) is
  where the returned value goes, the direction's whole body when absent;
  the direction bounds it (`Location.allowed/3`), and a body target is
  the whole body, never a path in it. `targets` is the To list instead
  (`Plugin.Targets`): a `body` row for the returned value (at most one;
  a list of `outputs` rows only discards it: `target` nil) and `outputs`
  rows, each a name the script sets in its `outputs` table
  (`Script.Lua`), which a record script (`each`) cannot have.
  `mode` is `stream` or `full_body`: a Stream script is a record script
  (it defines `each`, called per element as the body arrives, so the body
  is never held whole), a Full body script runs once on the whole body,
  which is held for it. A source that does not match its mode is refused.
  `outputs` declares the named values the script sets
  (`Script.DeclaredOutputs`): a list of `%{"name", "type",
  "description"}`, checked here, read by the editor and the proxy's
  analysis only, never at run time.
  `memory_limit` is the most memory a call may use (`Script.MemoryLimit`),
  the automatic limit when absent, and `starting_heap_kib` the heap each
  call starts with (`Script.StartingHeap`), the automatic one when absent.
  Absent, the mode is the source's: `stream` when it defines `each`,
  `full_body` otherwise, so a step saved before the setting keeps working.
  A Stream script that reads its whole body (`res.body` / `req.body`, or
  `res` in a way `Script.Reads` cannot follow) or writes elsewhere than
  its body is refused: it could not stream.
  A Stream script says where its array is with a top-level
  `stream { from = "$.rows", as = "lines" }` (`Script.Reads.stream/1`,
  literal strings, read before the body arrives): `from` a path of object
  keys (`$.rows`, `rows`, `data.items`; jq's `.rows[]` and JSONPath's
  `$.rows[*]` are read the same), the body itself when absent or `$`;
  `as` the name the array is sent under, its own when absent, `"$"` to
  send the array alone and nothing around it; `omit_nulls` and
  `omit_empty` (`Script.Omit`, `omit` here) what is left out of what
  `each`, `head` and `tail` return. Without the line the body
  itself is the array. A Stream script whose array is inside the body may
  also define `head(h)` and `tail(t, stats)`, called on the keys
  around it, whose results go out in their place (`Plugins.Script`);
  without one, or for nil, those keys are left out. With nothing around
  the array they are
  refused, and with `as = "$"` `tail` is (`head` may still set
  locals for `each`). The prepared form is plain data,
  `%{direction, source, hash, target, target_row?, outputs, reads, records,
  records_at, records_as, hooks, keep_head, mode, memory_limit,
  starting_heap_kib,
  auto_stream}`
  (`auto_stream` the per-record source and its hash of a Full body script
  that only maps its body's records, `Script.AutoStream`, else nil;
  `records_at` the
  path's keys, `[]` for the body itself; `records_as` nil, the name, or
  `:root` for `"$"`; `hooks` the ones of `head` and `tail` it defines;
  `keep_head` whether the keys before the array are wanted, by
  `head` or by a `tail` that takes them as a third argument;   `outputs` the `outputs` rows; `source` and
  `hash` nil without a source; `reads` is `Script.Reads.analyse/1` of the
  source): no Luerl state, which is built once per hash by `Script.Cache`
  where it runs.
  """

  alias Alternera.Plugin.Location
  alias Alternera.Plugin.SettingError
  alias Alternera.Plugin.Settings
  alias Alternera.Plugin.Targets
  alias Alternera.Plugins.Script.AutoStream
  alias Alternera.Plugins.Script.DeclaredOutputs
  alias Alternera.Plugins.Script.Lua
  alias Alternera.Plugins.Script.Memo
  alias Alternera.Plugins.Script.MemoryLimit
  alias Alternera.Plugins.Script.Omit
  alias Alternera.Plugins.Script.Reads
  alias Alternera.Plugins.Script.StartingHeap

  @directions ~w(request response)
  @languages ~w(lua)
  @modes ~w(stream full_body)
  @max_source_bytes 64 * 1024

  @type opts :: %{
          direction: :request | :response,
          source: String.t() | nil,
          hash: String.t() | nil,
          target: Location.t() | nil,
          target_row?: boolean(),
          outputs: [Targets.row()],
          reads: Reads.t(),
          records: boolean(),
          records_at: [String.t()],
          records_as: nil | String.t() | :root,
          omit: Omit.t(),
          hooks: [String.t()],
          keep_head: boolean(),
          mode: :stream | :full_body,
          memory_limit: MemoryLimit.t(),
          starting_heap_kib: StartingHeap.t(),
          auto_stream: nil | %{source: String.t(), hash: String.t(), min_bytes: non_neg_integer()}
        }

  @doc "The directions and languages a step can have."
  def directions, do: @directions
  def languages, do: @languages

  @doc """
  What a Script step produces (`Alternera.Plugin`'s `outputs/0`): the
  value the script returns (`body`, its `"target"` or a To-list row) and
  the named values it sets in its `outputs` table (`outputs`, keyed by the
  name).
  """
  @spec outputs() :: [Alternera.Plugin.output()]
  def outputs do
    [
      %{
        name: "body",
        label: "Returned value",
        description: "What the script returns, with the content type it sets",
        kind: :body,
        keyed?: false,
        default?: true
      },
      %{
        name: "outputs",
        label: "Named value",
        description:
          "A value the script sets in its outputs table, by name (outputs.order_id = …)",
        kind: :value,
        keyed?: true,
        default?: false
      }
    ]
  end

  @doc "The largest source a step takes, in bytes."
  def max_source_bytes, do: @max_source_bytes

  @doc """
  The prepared form of settings the SDK cast (`Alternera.Plugin.Settings`):
  `{:ok, opts}`, or `{:error, errors}` keyed at the field each is about.
  """
  @spec opts(Settings.t()) ::
          {:ok, opts()} | {:error, [SettingError.t() | String.t()]}
  def opts(%Settings{values: values, side: direction} = cast) do
    access = cast.direction

    with :ok <- declared_outputs(Settings.rows(cast, ["outputs"])),
         {:ok, source} <- at(["source"], source(values["source"])),
         # Parsed once for every question asked of it below.
         parsed = source && Reads.parsed(source),
         {:ok, records} <- at(["source"], records(parsed)),
         {:ok, mode} <- at(["mode"], mode(values["mode"], records, source)),
         {:ok, memory_limit} <- memory_limit(memory_limit_setting(cast), mode),
         {:ok, records_at, records_as, omit} <- at(["source"], stream_line(parsed, records)),
         {:ok, hooks} <- at(["source"], hooks(parsed, records, records_at, records_as)),
         {:ok, target, output_rows} <- cast_targets(values, cast, direction, access),
         :ok <- at(["targets"], record_outputs(records, output_rows)),
         # By the source, so it is kept (`Script.Memo`).
         reads = if(parsed, do: Reads.analyse(source), else: %{fields: [], unknown: false}),
         :ok <- at(["mode"], streamable(mode, source, reads, target, direction)) do
      {:ok,
       %{
         direction: direction,
         answer?: access == :answer,
         source: source,
         hash: source && hash(source),
         target: target,
         target_row?: target_row?(values, target),
         outputs: output_rows,
         reads: reads,
         records: records,
         records_at: records_at,
         records_as: records_as,
         omit: omit,
         hooks: hooks,
         keep_head: keep_head?(parsed, hooks),
         mode: mode,
         memory_limit: memory_limit,
         starting_heap_kib: values["starting_heap_kib"],
         auto_stream: auto_stream(mode, {source, parsed}, target, output_rows, direction)
       }}
    end
  end

  # A stored Flat number above the node's ceiling, which may have been
  # lowered since the save, is kept by a lenient load: dropped, the step
  # would run on Automatic, under no limit of its own. `MemoryLimit.bytes/2`
  # holds it to the ceiling.
  defp memory_limit_setting(%Settings{skipped: skipped, raw: raw, values: values}) do
    with true <- ["memory_limit"] in skipped,
         %{"mode" => "flat", "mib" => mib} = stored when is_integer(mib) and mib > 0 <-
           raw["memory_limit"] do
      stored
    else
      _kept -> values["memory_limit"]
    end
  end

  defp memory_limit(setting, mode) do
    with {:error, key, message} <- MemoryLimit.parse(setting, mode),
         do: {:error, [SettingError.new(["memory_limit" | key], message)]}
  end

  # A check's refusal, keyed at the field it is about.
  defp at(_key, :ok), do: :ok
  defp at(_key, {:ok, _value} = ok), do: ok
  defp at(_key, {:ok, _a, _b} = ok), do: ok
  defp at(_key, {:ok, _a, _b, _c} = ok), do: ok
  defp at(key, {:error, message}), do: {:error, [SettingError.new(key, message)]}

  # A Full body script that only maps the records of its own whole body
  # runs per record (`Script.AutoStream`): the source it runs then, and
  # its hash, and the size from which a body in memory is run so.
  defp auto_stream(:full_body, {source, parsed} = read, target, [], direction)
       when is_binary(source) do
    base = base(direction)

    with true <- target == %{in: own_body(direction), path: nil},
         false <- Reads.calls_pipeline?(parsed),
         {:ok, derived} <- AutoStream.derive(read, base) do
      %{source: derived, hash: hash(derived), min_bytes: AutoStream.min_body_bytes()}
    else
      _other -> nil
    end
  end

  defp auto_stream(_mode, _read, _target, _outputs, _direction), do: nil

  # The named values the step declares (`Script.DeclaredOutputs`): each
  # name, every problem at once.
  # Each entry with its stored index (`Settings.rows/2`), so a lenient
  # load names a kept entry where it is stored.
  defp declared_outputs(rows) do
    case DeclaredOutputs.errors(rows) do
      [] -> :ok
      errors -> {:error, errors}
    end
  end

  @doc "`Response: Lua, 12 lines`."
  @spec describe(term()) :: String.t()
  def describe(settings) when is_map(settings) do
    settings = Map.new(settings, fn {k, v} -> {to_string(k), v} end)

    direction =
      case settings["direction"] do
        direction when direction in @directions -> String.capitalize(direction)
        _other -> "No direction"
      end

    lines =
      case settings["source"] do
        source when is_binary(source) and source != "" ->
          count = source |> String.trim_trailing() |> String.split("\n") |> length()
          "#{count} line#{if count == 1, do: "", else: "s"}"

        _none ->
          "no source"
      end

    "#{direction}: Lua, #{lines}"
  end

  def describe(_settings), do: "Script: none"

  @doc "The cache key of a source."
  @spec hash(String.t()) :: String.t()
  def hash(source), do: :sha256 |> :crypto.hash(source) |> Base.encode16(case: :lower)

  # `answer` (an Implementation of own steps) runs as a request
  # step whose writes may reach the response its flow makes, and whose
  # returned value goes there by default. For `place/1`, which reads
  # stored settings the cast has not seen.
  defp direction("request"), do: {:ok, :request, :request}
  defp direction("response"), do: {:ok, :response, :response}
  defp direction("answer"), do: {:ok, :request, :answer}
  defp direction(_other), do: :error

  # Where the returned value goes when the step names no place: the whole
  # body of its direction, the response it makes for an `answer` step.
  defp default_target(_direction, :answer), do: %{in: :response_body, path: nil}
  defp default_target(direction, _access), do: %{in: own_body(direction), path: nil}

  # The To list: its body row is the target, checked as one; the rest are
  # `outputs` rows. Without a list, the single target as it always was.
  # An empty list writes nothing: the step only keeps what it returned and
  # set in `outputs`, for the steps after it (`Plugin.StepOutputs`), as
  # an empty list does for a Request or a Call.
  defp targets(%{"targets" => _rows} = settings, direction, access) do
    with {:ok, rows} <- prefixed(Targets.parse(settings, outputs(), access), "Script: "),
         {:ok, row, output_rows} <- result_row(rows) do
      case row do
        nil ->
          {:ok, nil, output_rows}

        row ->
          with {:ok, target} <- target(Location.to_settings(row.to), direction, access),
               do: {:ok, target, output_rows}
      end
    end
  end

  defp targets(settings, direction, access) do
    with {:ok, target} <- target(settings["target"], direction, access), do: {:ok, target, []}
  end

  # The same from the rows the cast parsed, which it checked against the
  # direction: the body row's place must be a whole body. The rows are the
  # ones a lenient load kept, so the body row's error is keyed by its
  # stored index (`Settings.rows/2`), not its place among them.
  defp cast_targets(%{"targets" => _rows}, %Settings{targets: rows} = cast, _direction, _access) do
    with {:ok, row, output_rows} <- at(["targets"], result_row(rows)) do
      case row do
        nil ->
          {:ok, nil, output_rows}

        %{to: to} ->
          place = Enum.find_index(rows, &(&1 == row))
          stored = cast |> Settings.rows(["targets"]) |> Enum.map(&elem(&1, 1))

          with :ok <- at(["targets", Enum.at(stored, place, place), "to"], whole_body(to)),
               do: {:ok, to, output_rows}
      end
    end
  end

  # The single `"target"` is the To list's one row, keyed as it.
  defp cast_targets(_values, %Settings{targets: [%{to: to}]}, _direction, _access) do
    with :ok <- at(["targets", 0, "to"], whole_body(to)), do: {:ok, to, []}
  end

  defp cast_targets(_values, _cast, direction, access),
    do: {:ok, default_target(direction, access), []}

  # The To list's body row, if any, and its outputs rows. Only outputs:
  # what the script returns goes nowhere, so the step holds no body for it
  # and runs on the head.
  defp result_row(rows) do
    case Enum.split_with(rows, &(&1.output == "body")) do
      {[], output_rows} -> {:ok, nil, output_rows}
      {[row], output_rows} -> {:ok, row, output_rows}
      {_several, _output_rows} -> {:error, "the returned value goes to one place: one Result row"}
    end
  end

  @doc """
  Where the step's returned value goes, from stored settings without
  compiling the source: `{direction, access, target}` (`access` is
  `:answer` for an Implementation of own steps' step, `target` nil for a
  To list without a Result row), or `:error` for settings `init/1`
  refuses. `Plugins.Script`'s signature reads it.
  """
  @spec place(map()) ::
          {:request | :response, :request | :response | :answer, Location.t() | nil} | :error
  def place(settings) when is_map(settings) do
    with {:ok, direction, access} <- direction(settings["direction"]),
         {:ok, target, _rows} <- targets(settings, direction, access) do
      {direction, access, target}
    else
      _refused -> :error
    end
  end

  # Whether the settings name the place the returned value goes (`target`,
  # or a Result row of `targets`): the SDK writes it there through the To
  # list (`Plugin.CallAdapter`); otherwise the step writes its default
  # place itself.
  defp target_row?(_settings, nil), do: false

  defp target_row?(settings, _target),
    do: Map.has_key?(settings, "target") or Map.has_key?(settings, "targets")

  # A Stream script never has its whole body, and writes only the body it
  # streams: one that reads the body as a whole, or writes elsewhere, is
  # refused rather than quietly holding the body.
  defp streamable(:stream, source, reads, target, direction) when is_binary(source) do
    base = base(direction)

    cond do
      reads.unknown ->
        {:error,
         "Script is in Stream mode but reaches #{base} in a way the proxy cannot follow (a #{base} kept in a variable, _G, load…), so it may read the whole body, which a stream never has: read the parts in head, each and tail, or switch to Full body"}

      Reads.reads_body?(reads, base) ->
        field = if Reads.reads_body_text?(reads, base), do: "body", else: "json"

        {:error,
         "Script is in Stream mode but reads #{base}.#{field}, the whole body, which a stream never has: read the parts in head, each and tail, or switch to Full body"}

      target != %{in: own_body(direction), path: nil} ->
        {:error,
         "Script is in Stream mode but writes somewhere other than its body: a stream replaces the body it streams; switch to Full body to write elsewhere"}

      true ->
        :ok
    end
  end

  defp streamable(_mode, _source, _reads, _target, _direction), do: :ok

  # A record script's outputs: when they would be written is not defined.
  defp record_outputs(true, [_ | _]),
    do: {:error, "a record script (each) cannot write outputs rows"}

  defp record_outputs(_records, _rows), do: :ok

  defp target(nil, direction, access), do: {:ok, default_target(direction, access)}

  defp target(settings, _direction, access) do
    with {:ok, target} <- prefixed(Location.parse(settings), "Script target: "),
         :ok <- prefixed(whole_body(target), "Script target: "),
         :ok <- prefixed(Location.allowed(target, access, :write), "Script: ") do
      {:ok, target}
    end
  end

  # A script that changes one field of a body decodes and encodes the body
  # itself: a body target is the whole body.
  defp whole_body(%{in: kind, path: [_ | _]}) when kind in [:request_body, :response_body],
    do:
      {:error,
       "a script writes a whole body; to change one field, decode and encode the body in the script"}

  defp whole_body(_target), do: :ok

  defp prefixed({:error, message}, prefix), do: {:error, prefix <> message}
  defp prefixed(ok, _prefix), do: ok

  @doc "The name a script reads its own side's message by: `req` or `res`."
  @spec base(:request | :response) :: String.t()
  def base(:request), do: "req"
  def base(:response), do: "res"

  @doc "The body of a direction: `:request_body` or `:response_body`."
  @spec own_body(:request | :response) :: :request_body | :response_body
  def own_body(:request), do: :request_body
  def own_body(:response), do: :response_body

  # The schema checked its type and size.
  defp source(source) when is_binary(source) do
    cond do
      String.trim(source) == "" ->
        {:ok, nil}

      not String.valid?(source) ->
        {:error, "Script source is not valid UTF-8"}

      true ->
        # A compile that passed is kept by the source (`Script.Memo`); a
        # refusal is compiled, and its crash logged, every time.
        case Memo.fetch(:check, source, fn -> Lua.check(source) end, &(&1 == :ok)) do
          :ok -> {:ok, source}
          {:error, message} -> {:error, "Script does not compile: #{message}"}
        end
    end
  end

  defp source(nil), do: {:ok, nil}

  @doc """
  The keys of a `stream` line's `from`: `$.customers`, `customers`,
  `.customers[]` and `$.customers[*]` are all `["customers"]`; `$`, `.`
  and blank are `[]`, the body itself.

      iex> Alternera.Plugins.Script.Settings.records_path("$.data.items[*]")
      ["data", "items"]
  """
  @spec records_path(String.t()) :: [String.t()]
  def records_path(path) when is_binary(path) do
    path
    |> String.trim()
    |> String.replace_suffix("[*]", "")
    |> String.replace_suffix("[]", "")
    |> String.replace_prefix("$", "")
    |> String.replace_prefix(".", "")
    |> String.split(".", trim: true)
  end

  @doc "The modes a step can have: `stream` and `full_body`."
  def modes, do: @modes

  # The mode as set, or the source's; a source that does not match it is
  # refused, so a step never holds its body without saying so. A step
  # without a source matches either.
  defp mode(nil, records, _source), do: {:ok, if(records, do: :stream, else: :full_body)}
  defp mode("stream", _records, nil = _source), do: {:ok, :stream}
  defp mode("full_body", _records, nil = _source), do: {:ok, :full_body}
  defp mode("stream", true, _source), do: {:ok, :stream}
  defp mode("full_body", false, _source), do: {:ok, :full_body}

  defp mode("stream", false, _source),
    do:
      {:error,
       "Script is in Stream mode but defines no function each: define each(item), called per element of the array, or switch to Full body"}

  defp mode("full_body", true, _source),
    do:
      {:error,
       "Script is in Full body mode but defines each, a Stream script's function: switch to Stream, or remove each"}

  # `head` and `tail` are a Stream script's, on the keys around an
  # array inside the body; elsewhere a function of either name is the
  # script's own.
  defp hooks(source, true, records_at, records_as) do
    case {Reads.defines(source, ["head", "tail"]), records_at, records_as} do
      {[], _path, _as} ->
        {:ok, []}

      {hooks, [], _as} ->
        {:error,
         "Script defines #{Enum.join(hooks, " and ")}, which work on the keys around an array inside the body: name it with stream { from = \"$.rows\" }"}

      {hooks, _path, :root} ->
        if "tail" in hooks,
          do:
            {:error,
             "Script sends the array alone (stream's as = \"$\"), so tail has nowhere to put its keys: remove tail"},
          else: {:ok, hooks}

      {hooks, _path, _as} ->
        {:ok, hooks}
    end
  end

  defp hooks(_source, _records, _records_at, _records_as), do: {:ok, []}

  # The keys before the array are wanted by `head` and by `tail(t, stats,
  # h)`.
  defp keep_head?(source, hooks) do
    "head" in hooks or ("tail" in hooks and (Reads.arity(source, "tail") || 0) >= 3)
  end

  # The `stream { from, as }` line: the array's path and the name it is
  # sent under. Only a Stream script (one with `each`) has one.
  defp stream_line(nil, _records), do: {:ok, [], nil, Omit.none()}

  defp stream_line(source, records) do
    case {Reads.stream(source), records} do
      {:none, _records} ->
        {:ok, [], nil, Omit.none()}

      {{:error, message}, _records} ->
        {:error, message}

      {{:ok, _line}, false} ->
        {:error,
         "Script declares stream but defines no function each: define each(item), called for every element of the array"}

      {{:ok, %{from: from, as: as} = line}, true} ->
        with {:ok, path} <- from_path(from),
             {:ok, as} <- as_name(as, path),
             {:ok, omit} <- stream_omit(line),
             do: {:ok, path, as, omit}
    end
  end

  defp stream_omit(%{omit_nulls: nulls, omit_empty: empty}) do
    case Omit.parse(nulls, empty) do
      {:ok, omit} -> {:ok, omit}
      {:error, message} -> {:error, "stream's " <> message}
    end
  end

  defp from_path(nil), do: {:ok, []}

  defp from_path(from) do
    keys = records_path(from)

    if Enum.any?(keys, &String.contains?(&1, ["[", "]"])),
      do:
        {:error, "stream's from names object keys only (rows, data.items), got #{inspect(from)}"},
      else: {:ok, keys}
  end

  defp as_name(nil, _path), do: {:ok, nil}
  defp as_name("$", _path), do: {:ok, :root}

  defp as_name(_name, []),
    do:
      {:error,
       "stream's as renames an array inside the body; the body itself has no name to change"}

  defp as_name(name, path), do: {:ok, if(name == List.last(path), do: nil, else: name)}

  # A record script (a top-level `each`, `Reads.each?/1`) is called once per
  # element; a `pipeline.call` in it would run a pipeline per record.
  defp records(nil), do: {:ok, false}

  defp records(source) do
    cond do
      not Reads.each?(source) ->
        {:ok, false}

      Reads.calls_pipeline?(source) ->
        {:error,
         "Script defines each (a record script) and names pipeline.call: a record script cannot call a pipeline for every record"}

      true ->
        {:ok, true}
    end
  end
end
