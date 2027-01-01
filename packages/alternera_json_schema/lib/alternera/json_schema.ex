defmodule Alternera.JsonSchema do
  @moduledoc """
  The JSON Schema check Validate JSON, Validate API definition and the proxy
  share (its schema registry, drift reports and `json_schema` test
  assertions), so that every check reads a schema the same way, reports a
  mismatch the same way and compiles a schema once.

  `check/1` refuses a schema that cannot be built, with its reason.
  `validate/2` checks a decoded JSON value against a schema, compiling it
  once per distinct schema (`Provisional.Cache`, name `"json_schema"`, about
  512 entries); `run/2` does the same for a schema not checked before,
  answering `{:invalid_schema, reason}` when it does not build.

  ## Dialects

  `$schema` names the dialect, and a schema without one is draft 7:

  * 2020-12 and draft 7 are read by `JSV`;
  * 2019-09 is read as 2020-12 (`JSV` has no 2019-09; the two differ in
    `$recursiveRef`, which few schemas use), an embedded resource's
    `$schema` as well as the root's;
  * drafts 4 and 6 are read by `JsonXema`, as they were before `JSV`; a
    value holding a text or member name on which one of the schema's
    patterns backtracks past `JSV`'s budget is refused, wherever the
    pattern applies, since `JsonXema` would read the match as none;
  * any other `$schema` is refused.

  A known `format` is asserted (`email`, `date-time`, `uuid`, `uri` and the
  rest `JSV` knows); an unknown one is ignored, as `JsonXema` ignored it.
  No `$ref` is fetched: a reference resolves inside the schema or the
  schema is refused.

  ## Registry references

  `{"$ref": "registry:<name>"}` names a schema the tenant stores. The host
  resolves it before a plugin sees the settings of a field marked
  `json_schema:` (`Plugin.schema_field`): every schema the references
  reach is embedded under the root's `$defs` (`definitions` in draft 7)
  with `"$id": "registry:<name>"`, and the reference resolves to it. A
  root in draft 4 or 6 cannot hold one.

  `check/1` reads a reference nothing embeds as a schema that allows
  everything, so a step whose stored settings name the registry is checked
  for everything else where no tenant is at hand (a save's checks, the
  editor). `validate/2` and `run/2` never do: a reference left unresolved
  when the value is checked refuses the schema.

  ## Recursive schemas

  A schema that refers back to itself along two or more ways (the branches
  of a tagged union) is checked in time that grows with the value, in
  every dialect `JSV` reads: each such `$ref` is evaluated once per place
  in the value (`JsonSchema.RefOnce`). Two cases still double with each
  level of the value, so a caller that checks a client's body needs a
  deadline: a schema in draft 4 or 6, and one with a `$dynamicRef` or a cast.

  ## Deadlines

  `within/2` ends the checks run in it when their time is up, in the process
  that asked, for every dialect `JSV` reads. It cannot interrupt one match of
  a pattern, so `bounded?/1` says for which schemas it ends soon after:
  those a caller may check in a process nothing can stop. Any other schema
  needs a process that can be killed (`JsonSchema.TimeLimit`).

  ## Errors

  An error names where in the value a constraint failed and what the schema
  asked for (`$.texts[0]: type must be string`), never the value itself:
  errors are recorded on executions and test runs and can reach an answer,
  and the value is the body. A member name the body chose (under
  `additionalProperties`, `patternProperties` or `propertyNames`) is shown
  as `*` when it is long or holds a control character, so a body cannot
  write into the error text.
  """

  require Logger

  alias Alternera.JsonSchema.AnyFormat
  alias Alternera.JsonSchema.RefOnce
  alias Alternera.JsonSchema.TimeLimit
  alias Alternera.Plugin.JsonDoc
  alias Alternera.Plugin.JsonPath
  alias Alternera.Plugin.Provisional.Cache

  @type error :: %{path: String.t(), message: String.t()}

  @draft_07 "http://json-schema.org/draft-07/schema"
  @draft_2020_12 "https://json-schema.org/draft/2020-12/schema"

  # `$schema` without its scheme, a trailing `#` or `/`.
  @dialects %{
    "json-schema.org/draft-04/schema" => :xema,
    "json-schema.org/draft-06/schema" => :xema,
    "json-schema.org/draft-07/schema" => {:jsv, @draft_07},
    "json-schema.org/draft/2019-09/schema" => {:jsv, @draft_2020_12},
    "json-schema.org/draft/2020-12/schema" => {:jsv, @draft_2020_12}
  }

  @max_path_name 64
  # The names and indexes of an error's path that are written out: a value
  # nested thousands deep that fails at every level would otherwise cost
  # memory that grows with the square of its depth.
  @max_path_depth 64

  # The numbers of the kept failures listed so far, and the path the errors'
  # own are under (`listed/2`).
  @listed {__MODULE__, :listed}

  @cache "json_schema"
  # The sub-schemas `validate_doc/3` checks pieces against, kept apart:
  # one schema with more distinct pieces than a cache name holds flushes
  # this name, never the schemas themselves (`Provisional.Cache`).
  @piece_cache "json_schema_pieces"

  # Keywords whose value is data, not a schema: a `$schema` inside one is
  # left as written.
  @data_keywords ~w(const enum default examples)

  @registry "registry:"

  # The largest piece `validate_doc/2` decodes on its own, unclaimed; a
  # larger one that does not split makes the whole body the caller's.
  @max_piece_bytes 1_048_576

  # A piece this small is decoded and checked in one call: walking it
  # costs a check per member, more than the decode it saves.
  @small_piece_bytes 4096

  # The schemas `validate_doc/2` built for its pieces, kept for one walk.
  @piece_memo {__MODULE__, :piece_memo}

  # Keyed by a member or definition name, which may itself be "const" or
  # "enum": every value is a schema.
  @named_keywords ~w(properties patternProperties $defs definitions dependentSchemas dependencies)

  @doc """
  `:ok` when `schema` builds, or `{:error, reason}`. A registry reference
  nothing in the schema embeds stands for a schema that allows everything
  (see "Registry references").
  """
  @spec check(map()) :: :ok | {:error, String.t()}
  def check(schema) when is_map(schema) do
    with {:ok, schema} <- with_stand_ins(schema),
         {:ok, _compiled} <- compiled(schema) do
      :ok
    end
  end

  @doc """
  The registry names `schema` refers to with `{"$ref": "registry:<name>"}`,
  sorted, without the prefix. A `$ref` inside `const`, `enum`, `default` or
  `examples` is data, not a reference.
  """
  @spec registry_references(term()) :: [String.t()]
  def registry_references(schema),
    do: schema |> collect_refs([]) |> Enum.uniq() |> Enum.sort()

  @doc """
  The registry names `schema` refers to that it does not embed (no
  `"$id": "registry:<name>"` in it): what the host still has to resolve.
  """
  @spec unresolved_references(term()) :: [String.t()]
  def unresolved_references(schema) do
    embedded = schema |> collect_ids([]) |> MapSet.new()
    Enum.reject(registry_references(schema), &MapSet.member?(embedded, &1))
  end

  defp with_stand_ins(schema) do
    case unresolved_references(schema) do
      [] ->
        {:ok, schema}

      names ->
        case dialect(schema) do
          :xema ->
            {:error, "a schema in draft 4 or 6 cannot refer to the registry"}

          _jsv ->
            key = if draft_07?(schema), do: "definitions", else: "$defs"
            stand_ins = Map.new(names, &{@registry <> &1, %{"$id" => @registry <> &1}})

            {:ok,
             Map.update(schema, key, stand_ins, fn
               existing when is_map(existing) -> Map.merge(existing, stand_ins)
               _other -> stand_ins
             end)}
        end
    end
  end

  defp draft_07?(%{"$schema" => uri}) when is_binary(uri),
    do: Map.get(@dialects, dialect_key(uri)) == {:jsv, @draft_07}

  defp draft_07?(_schema), do: true

  defp collect_refs(%{"$ref" => @registry <> name} = map, acc),
    do: map |> Map.delete("$ref") |> collect_refs([name | acc])

  defp collect_refs(map, acc) when is_map(map), do: walk(map, acc, &collect_refs/2)
  defp collect_refs(list, acc) when is_list(list), do: Enum.reduce(list, acc, &collect_refs/2)
  defp collect_refs(_other, acc), do: acc

  defp collect_ids(%{"$id" => @registry <> name} = map, acc),
    do: map |> Map.delete("$id") |> collect_ids([name | acc])

  defp collect_ids(map, acc) when is_map(map), do: walk(map, acc, &collect_ids/2)
  defp collect_ids(list, acc) when is_list(list), do: Enum.reduce(list, acc, &collect_ids/2)
  defp collect_ids(_other, acc), do: acc

  defp walk(map, acc, fun) do
    Enum.reduce(map, acc, fn
      {key, _value}, acc when key in @data_keywords ->
        acc

      {key, named}, acc when key in @named_keywords and is_map(named) ->
        named |> Map.values() |> Enum.reduce(acc, fun)

      {_key, value}, acc ->
        fun.(value, acc)
    end)
  end

  @doc """
  Checks `value` (decoded JSON) against `schema`: `:ok`, or
  `{:error, errors}` with one entry per failed constraint, in a stable
  order. Raises `ArgumentError` when the schema does not build; `check/1`
  first, or `run/2`.
  """
  @spec validate(map(), term()) :: :ok | {:error, [error()]}
  def validate(schema, value) when is_map(schema) do
    case run(schema, value) do
      {:invalid_schema, reason} -> raise ArgumentError, "the schema is not valid: #{reason}"
      result -> result
    end
  end

  @doc """
  `validate/2` for a schema not checked before: `{:invalid_schema, reason}`
  when it does not build, with one cache lookup either way.
  """
  @spec run(map(), term()) :: :ok | {:error, [error()]} | {:invalid_schema, String.t()}
  def run(schema, value) when is_map(schema) do
    case compiled(schema) do
      {:ok, compiled} -> check_value(compiled, value)
      {:error, reason} -> {:invalid_schema, reason}
    end
  end

  @doc """
  Runs `fun` and gives `{:ok, result}`, or `:timeout` when a check in it was
  still running `time_left_ms` from now (see "Deadlines"). Checks in draft 4
  or 6 do not read the clock.
  """
  @spec within(non_neg_integer() | :infinity, (-> result)) :: {:ok, result} | :timeout
        when result: term()
  defdelegate within(time_left_ms, fun), to: TimeLimit, as: :run

  @doc """
  Whether every check against `schema` under `within/2` ends soon after its
  time is up: not for a schema in draft 4 or 6, one that does not build, nor
  one with a pattern that may take seconds on one text
  (`JsonSchema.TimeLimit.bounded?/1`).
  """
  @spec bounded?(map()) :: boolean()
  def bounded?(schema) when is_map(schema) do
    with {:ok, schema} <- with_stand_ins(schema),
         {:ok, {:jsv, _root, _repeated, bounded?}} <- compiled(schema) do
      bounded?
    else
      _xema_or_invalid -> false
    end
  end

  @doc """
  `validate/2` of a body read through its document (`Plugin.JsonDoc`)
  rather than decoded whole, with the same answer, errors and their order
  included: the schema is split where its keywords allow, and each piece
  of the value is decoded and checked on its own (see "Checking a
  document"). `:whole` when the schema cannot be split at the root, or
  is in draft 4 or 6: the caller decodes the body whole, under its own
  bounds, and calls `validate/2`. Raises as `validate/2` does.

  ## Checking a document

  An object whose schema holds only `type`, `properties`,
  `additionalProperties`, `required`, `minProperties`, `maxProperties`,
  `propertyNames`, `dependentRequired`, annotations and keywords that
  apply to other types only is checked as its member names (every value
  `null`) against those keywords, then each member's value against its
  `properties` entry or `additionalProperties`, the same way. An array
  whose schema holds only `type`, `items` (one schema), `minItems`,
  `maxItems` and the like is checked as its length, then each element
  against `items`. A piece of at most `:small_piece_bytes` (4 KiB by
  default, never more than `:max_piece_bytes`), the whole document
  included, is decoded and checked in one call instead of walked. Any other
  value, or one whose schema holds any other
  keyword (`enum`, `allOf`, `$ref`, `patternProperties`, `uniqueItems`,
  an unknown one), is decoded and checked whole, so peak memory is the
  largest such piece; one over `:max_piece_bytes` (1 MiB by default) makes
  the answer `:whole`, for the caller to read the body under its bounds. A repeated key counts once, its last value, as the
  decode does. A schema with a `$ref` other than into the root's `$defs`
  or `definitions` (by pointer, or by the `$id` of one of their entries,
  as a registry reference resolves), an `$id` below the root but such an
  entry's, an anchor or a dynamic reference is not split at all.
  """
  @spec validate_doc(map(), JsonDoc.t(), keyword()) :: :ok | {:error, [error()]} | :whole
  def validate_doc(schema, %JsonDoc{} = doc, opts \\ []) when is_map(schema) do
    case compiled(schema) do
      {:error, reason} ->
        raise ArgumentError, "the schema is not valid: #{reason}"

      {:ok, {:xema, _xema, _patterns}} ->
        :whole

      {:ok, {:jsv, _root, _repeated, _bounded?}} ->
        {:ok, {start, length}} = JsonDoc.locate(doc, [])

        with true <- splittable?(schema),
             {kind, _plan} = plan when kind in [:object, :array] <-
               plan(schema, JsonDoc.kind(doc, start)) do
          max = Keyword.get(opts, :max_piece_bytes, @max_piece_bytes)

          piece = %{
            doc: doc,
            extras: Map.take(schema, ~w($schema $defs definitions)),
            max: max,
            small: min(Keyword.get(opts, :small_piece_bytes, @small_piece_bytes), max)
          }

          plan = if length <= piece.small, do: :whole, else: plan

          try do
            doc
            |> JsonDoc.reading(fn -> check_plan(piece, plan, {start, length}, [], schema) end)
            |> case do
              [] -> :ok
              errors -> {:error, sorted(errors)}
            end
          catch
            {__MODULE__, :piece_too_large} -> :whole
          after
            Process.delete(@piece_memo)
          end
        else
          _whole -> :whole
        end
    end
  end

  # Keywords that never constrain a value.
  @annotations ~w($schema $id $defs definitions $comment title description default examples
                  deprecated readOnly writeOnly contentMediaType contentEncoding contentSchema)

  # Keywords that apply to strings or numbers only: an object or an array
  # passes them whatever they say.
  @scalar_only ~w(minLength maxLength pattern format minimum maximum exclusiveMinimum
                  exclusiveMaximum multipleOf)

  @object_split ~w(type properties additionalProperties required minProperties maxProperties
                   propertyNames dependentRequired)
  @array_split ~w(type items minItems maxItems)

  @object_only @object_split -- ["type"]
  @array_only @array_split -- ["type"]

  # How a value of `kind` is checked against `schema`: `:pass` (nothing
  # in it constrains), `{:object, members}` / `{:array, items}` (split),
  # or `:whole` (decoded and checked as one).
  defp plan(true, _kind), do: :pass
  defp plan(schema, :object) when is_map(schema), do: object_plan(schema)
  defp plan(schema, :array) when is_map(schema), do: array_plan(schema)
  defp plan(_schema, _kind), do: :whole

  defp object_plan(schema) do
    allowed = @annotations ++ @scalar_only ++ @object_split ++ @array_only

    props = Map.get(schema, "properties", %{})
    additional = Map.get(schema, "additionalProperties", true)

    if Enum.all?(Map.keys(schema), &(&1 in allowed)) and is_map(props) and
         (is_map(additional) or is_boolean(additional)) do
      {:object, %{schema: schema, props: props, additional: additional}}
    else
      :whole
    end
  end

  defp array_plan(schema) do
    allowed = @annotations ++ @scalar_only ++ @array_split ++ @object_only
    items = Map.get(schema, "items", true)

    if Enum.all?(Map.keys(schema), &(&1 in allowed)) and (is_map(items) or items == true),
      do: {:array, %{schema: schema, items: items}},
      else: :whole
  end

  # `false` refuses whatever is there, as `JSV` says it.
  defp check_at(_piece, false, _span, path),
    do: [%{path: path_text(path), message: jsv_message(:boolean_schema, [])}]

  # A piece of at most `small` bytes that needs checking is decoded and
  # checked in one call (`@small_piece_bytes`).
  defp check_at(piece, schema, span, path) do
    {start, length} = span
    kind = if is_map(schema), do: JsonDoc.kind(piece.doc, start), else: :scalar

    case plan(schema, kind) do
      :pass -> []
      _plan when length <= piece.small -> check_plan(piece, :whole, span, path, schema)
      plan -> check_plan(piece, plan, span, path, schema)
    end
  end

  defp check_plan(_piece, :pass, _span, _path, _schema), do: []

  defp check_plan(%{max: max}, :whole, {_start, length}, _path, _schema) when length > max,
    do: throw({__MODULE__, :piece_too_large})

  defp check_plan(piece, :whole, {start, length}, path, schema) do
    {:ok, value} = piece.doc |> JsonDoc.bytes(start, length) |> JsonPath.decode_plain()
    check_piece(piece, schema, value, path)
  end

  # The names against the object's own keywords (each member's value as
  # null, which `properties` entries of `true` let through and
  # `additionalProperties: false` refuses as the value would be refused),
  # then every member's value against the schema that applies to it.
  defp check_plan(piece, {:object, plan}, {start, _length}, path, _schema) do
    members = JsonDoc.fold_members(piece.doc, start, %{}, &Map.put(&3, &1, &2))

    stub_schema =
      plan.schema
      |> Map.drop(@object_only -- ~w(required minProperties maxProperties propertyNames
                                     dependentRequired))
      |> Map.put("properties", Map.new(plan.props, fn {name, _sub} -> {name, true} end))
      |> then(
        &if plan.additional == false, do: Map.put(&1, "additionalProperties", false), else: &1
      )

    own =
      check_piece(piece, stub_schema, Map.new(members, fn {name, _span} -> {name, nil} end), path)

    Enum.reduce(members, own, fn {name, span}, errors ->
      case Map.fetch(plan.props, name) do
        {:ok, sub} -> check_at(piece, sub, span, path ++ [name]) ++ errors
        # Refused by the names' check already.
        :error when plan.additional == false -> errors
        :error -> check_at(piece, plan.additional, span, path ++ [name]) ++ errors
      end
    end)
  end

  # The array's length against its own keywords, then every element
  # against `items`. The length's errors are written here, worded as
  # `JSV`'s are, rather than by checking a list of as many nulls, which a
  # long array would make as large again.
  defp check_plan(piece, {:array, plan}, {start, _length}, path, _schema) do
    {count, errors} =
      JsonDoc.fold_elements(piece.doc, start, {0, []}, fn span, {index, errors} ->
        {index + 1, check_at(piece, plan.items, span, path ++ [index]) ++ errors}
      end)

    rest = Map.drop(plan.schema, ~w(items minItems maxItems))
    check_piece(piece, rest, [], path) ++ length_errors(plan.schema, count, path) ++ errors
  end

  defp length_errors(schema, count, path) do
    for {kind, broken?} <- [minItems: &Kernel.</2, maxItems: &Kernel.>/2],
        limit = Map.get(schema, Atom.to_string(kind)),
        is_number(limit) and broken?.(count, limit),
        do: %{path: path_text(path), message: jsv_message(kind, [{kind, integral(limit)}])}
  end

  # `JSV` keeps a whole float limit (`3.0`) as the integer.
  defp integral(limit) when is_float(limit) and limit == trunc(limit), do: trunc(limit)
  defp integral(limit), do: limit

  # `value` against `schema` with the root's definitions beside it, the
  # errors' paths under `path`. Each distinct schema is built once per
  # document (`compiled/1`), and kept for the walk in the process.
  defp check_piece(piece, schema, value, path) do
    memo = Process.get(@piece_memo, %{})

    compiled =
      case Map.fetch(memo, schema) do
        {:ok, compiled} ->
          compiled

        :error ->
          {:ok, compiled} = schema |> Map.merge(piece.extras) |> compiled(@piece_cache)
          Process.put(@piece_memo, Map.put(memo, schema, compiled))
          compiled
      end

    case check_value(compiled, value, path) do
      :ok -> []
      {:error, errors} -> errors
    end
  end

  # Every `$ref` into the root's `$defs` or `definitions`, by pointer or
  # by the `$id` of one of their entries (a registry schema's, an
  # embedded OpenAPI component's), no other `$id` below the root and no
  # anchor or dynamic reference: a piece's schema with the root's
  # definitions beside it then resolves each reference as the whole
  # schema does.
  defp splittable?(schema) do
    ids =
      for key <- ~w($defs definitions),
          %{} = defs <- [Map.get(schema, key)],
          %{"$id" => id} when is_binary(id) <- Map.values(defs),
          into: MapSet.new(),
          do: id

    schema |> Map.delete("$id") |> refs_local?(ids)
  end

  @dynamic ~w($anchor $dynamicAnchor $dynamicRef $recursiveRef $recursiveAnchor)

  defp refs_local?(map, ids) when is_map(map) do
    Enum.all?(map, fn
      {key, _value} when key in @data_keywords ->
        true

      {"$ref", ref} ->
        is_binary(ref) and (MapSet.member?(ids, ref) or local_pointer?(ref))

      {"$id", id} ->
        MapSet.member?(ids, id)

      {key, _value} when key in @dynamic ->
        false

      {key, named} when key in @named_keywords and is_map(named) ->
        named |> Map.values() |> Enum.all?(&refs_local?(&1, ids))

      {_key, value} ->
        refs_local?(value, ids)
    end)
  end

  defp refs_local?(list, ids) when is_list(list), do: Enum.all?(list, &refs_local?(&1, ids))
  defp refs_local?(_other, _ids), do: true

  defp local_pointer?("#/$defs/" <> _rest), do: true
  defp local_pointer?("#/definitions/" <> _rest), do: true
  defp local_pointer?(_other), do: false

  @doc """
  `errors` as one line, the first `shown` of them as `path: message`
  joined by `; `, and how many were left out.
  """
  @spec summary([error()], pos_integer()) :: String.t()
  def summary(errors, shown \\ 10) do
    text = errors |> Enum.take(shown) |> Enum.map_join("; ", &"#{&1.path}: #{&1.message}")

    case length(errors) - shown do
      more when more > 0 -> "#{text} (and #{more} more)"
      _none -> text
    end
  end

  # `under`: the path of `value` in what the errors' paths start from, for a
  # piece of a document (never one in draft 4 or 6, which are not split).
  defp check_value(compiled, value, under \\ [])

  defp check_value({:jsv, root, repeated, _bounded?}, value, under) do
    case RefOnce.run(repeated, fn -> JSV.validate(value, root) end) do
      {:ok, _cast} -> :ok
      {:error, %JSV.ValidationError{errors: errors}} -> {:error, sorted(listed(errors, under))}
    end
  end

  defp check_value({:xema, xema, patterns}, value, []) do
    with :ok <- patterns_decidable(patterns, value, []) do
      case JsonXema.validate(xema, value) do
        :ok ->
          :ok

        {:error, %JsonXema.ValidationError{reason: reason}} ->
          {:error, sorted(xema_walk(reason, []))}
      end
    end
  end

  # `JsonXema` matches `pattern`, `patternProperties` and `propertyNames`
  # with `Regex.match?/2`, which reads a match that ran out of backtracking
  # as no match: under `not`, or for a member `patternProperties` would
  # have checked, the value would pass. So every pattern of the schema is
  # first tried, with `JSV`'s budget (linear in the text's size), on every
  # text and member name in the value, and one it cannot decide refuses the
  # value. A pattern that backtracks that far on any of them refuses it,
  # even where the schema would not have applied it.
  defp patterns_decidable([], _value, _path), do: :ok

  defp patterns_decidable(patterns, text, path) when is_binary(text) do
    case Enum.find(patterns, &(not decidable?(&1, text))) do
      nil ->
        :ok

      {source, _pattern} ->
        {:error,
         [%{path: path_text(path), message: "backtracks too far to check against #{source}"}]}
    end
  end

  defp patterns_decidable(patterns, map, path) when is_map(map) do
    Enum.reduce_while(map, :ok, fn {name, member}, :ok ->
      member_path = path ++ [to_string(name)]

      with :ok <- patterns_decidable(patterns, to_string(name), member_path),
           :ok <- patterns_decidable(patterns, member, member_path) do
        {:cont, :ok}
      else
        error -> {:halt, error}
      end
    end)
  end

  defp patterns_decidable(patterns, list, path) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {item, index}, :ok ->
      case patterns_decidable(patterns, item, path ++ [index]) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp patterns_decidable(_patterns, _other, _path), do: :ok

  # `JSV.Helpers.RegexExt`'s budget: a match normally takes about 3 steps a
  # byte; a catastrophic pattern needs exponentially many.
  @base_match_limit 10_000
  @match_limit_per_byte 50
  @max_match_limit 10_000_000

  defp decidable?({_source, re_pattern}, text) do
    limit = min(@max_match_limit, @base_match_limit + @match_limit_per_byte * byte_size(text))

    options = [
      {:match_limit, limit},
      {:match_limit_recursion, limit},
      {:capture, :none},
      :report_errors
    ]

    case :re.run(text, re_pattern, options) do
      {:error, reason} when reason in [:match_limit, :match_limit_recursion] -> false
      _decided -> true
    end
  end

  # A pattern compiled into a module or exported (OTP 28 and later) is
  # imported once, here, rather than on every match.
  defp runnable(%Regex{re_pattern: {:re_exported_pattern, _, _, _, _} = exported}),
    do: :re.import(exported)

  defp runnable(%Regex{re_pattern: re_pattern}), do: re_pattern

  # Every pattern the built schema holds, wherever it sits, by its source.
  defp regexes(%Regex{} = regex, acc), do: Map.put_new(acc, regex.source, regex)
  defp regexes(%{__struct__: _} = struct, acc), do: struct |> Map.from_struct() |> regexes(acc)

  defp regexes(map, acc) when is_map(map),
    do: Enum.reduce(map, acc, fn {key, value}, acc -> regexes(value, regexes(key, acc)) end)

  defp regexes(list, acc) when is_list(list), do: Enum.reduce(list, acc, &regexes/2)

  defp regexes(tuple, acc) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> regexes(acc)

  defp regexes(_other, acc), do: acc

  # The key is the schema as given, so two tenants with the same schema
  # share its build and a tenant's schema never reaches another's. A schema
  # that does not build is not kept; a failure of the cache itself raises.
  defp compiled(schema, cache \\ @cache) do
    case Cache.get(cache, schema) do
      {:ok, compiled} ->
        {:ok, compiled}

      :miss ->
        with {:ok, compiled} <- build(schema) do
          :ok = Cache.put(cache, schema, compiled)
          {:ok, compiled}
        end
    end
  end

  defp build(schema) do
    case dialect(schema) do
      :jsv -> build_jsv(canonical(schema))
      :xema -> build_xema(schema)
      {:error, reason} -> {:error, reason}
    end
  end

  defp build_jsv(schema) do
    case jsv_root(schema, formats()) do
      {:ok, root} ->
        {:ok, compiled_root(root)}

      # `AnyFormat` claims every format; should `JSV` stop asking it the way
      # it does, the schema is built with formats as annotations rather
      # than refused.
      {:error, %JSV.BuildError{reason: {:unsupported_format, format}}} ->
        Logger.warning(
          "JSON Schema: JSV refused format #{inspect(format)}, which AnyFormat claims; " <>
            "this schema's formats are not checked"
        )

        case jsv_root(schema, false) do
          {:ok, root} -> {:ok, compiled_root(root)}
          {:error, error} -> {:error, build_error(error)}
        end

      {:error, error} ->
        {:error, build_error(error)}
    end
  rescue
    error -> {:error, build_error(error)}
  end

  defp compiled_root(root), do: {:jsv, root, RefOnce.repeated(root), TimeLimit.bounded?(root)}

  defp jsv_root(schema, formats) do
    JSV.build(schema,
      default_meta: @draft_07,
      formats: formats,
      vocabularies: Map.merge(RefOnce.vocabularies(), TimeLimit.vocabularies())
    )
  end

  defp build_xema(schema) do
    xema = JsonXema.new(schema)

    patterns =
      xema |> regexes(%{}) |> Enum.map(fn {source, regex} -> {source, runnable(regex)} end)

    {:ok, {:xema, xema, patterns}}
  rescue
    error -> {:error, build_error(error)}
  end

  defp dialect(%{"$schema" => uri}) when is_binary(uri) do
    case Map.fetch(@dialects, dialect_key(uri)) do
      {:ok, {:jsv, _meta}} -> :jsv
      {:ok, :xema} -> :xema
      :error -> {:error, "unknown $schema #{inspect(uri)}"}
    end
  end

  defp dialect(%{"$schema" => other}),
    do: {:error, "$schema must be a text, got #{inspect(other)}"}

  defp dialect(_schema), do: :jsv

  defp dialect_key(uri) do
    uri
    |> String.replace(~r{^https?://}, "")
    |> String.trim_trailing("#")
    |> String.trim_trailing("/")
  end

  # Every `$schema` `JSV` reads, the root's and an embedded resource's,
  # spelled as `JSV` knows it: 2019-09 as 2020-12, draft 7 with `http`.
  defp canonical(schema) when is_map(schema) do
    Map.new(schema, fn
      {"$schema", uri} when is_binary(uri) -> {"$schema", canonical_uri(uri)}
      {key, value} when key in @data_keywords -> {key, value}
      {key, value} -> {key, canonical(value)}
    end)
  end

  defp canonical(list) when is_list(list), do: Enum.map(list, &canonical/1)
  defp canonical(other), do: other

  defp canonical_uri(uri) do
    case Map.fetch(@dialects, dialect_key(uri)) do
      {:ok, {:jsv, meta}} -> meta
      _other -> uri
    end
  end

  defp formats, do: JSV.default_format_validator_modules() ++ [AnyFormat]

  defp build_error(%JSV.BuildError{reason: reason, build_path: at}),
    do: "#{jsv_build_reason(reason)} (at #{at})"

  defp build_error(error), do: Exception.message(error)

  defp jsv_build_reason({:unsupported_format, format}),
    do: "format #{inspect(format)} is not known"

  defp jsv_build_reason({:resolver_error, _}), do: "a $ref names a schema that is not in it"

  defp jsv_build_reason({:invalid_docpath, path, _, _}),
    do: "a $ref names #/#{Enum.join(path, "/")}, which is not in the schema"

  defp jsv_build_reason({:invalid_docpath, path, _}),
    do: "a $ref names #/#{Enum.join(path, "/")}, which is not in the schema"

  defp jsv_build_reason({:invalid_ns_merge, _, ref}),
    do: "a $ref names #{ref}, which is not in the schema"

  defp jsv_build_reason({:invalid_sub_schema, at, _}), do: "#{at} is not a schema"
  defp jsv_build_reason({:invalid_type, type}), do: "#{inspect(type)} is not a type"
  defp jsv_build_reason({:invalid_number, value}), do: "#{inspect(value)} is not a number"
  defp jsv_build_reason({message, _}) when is_list(message), do: "invalid pattern: #{message}"
  defp jsv_build_reason(reason), do: "#{inspect(reason, limit: 5, printable_limit: 200)}"

  defp sorted(errors), do: Enum.sort_by(errors, &{&1.path, &1.message})

  # `JSV` lists the failures of members (properties, items) beside the
  # error of the keyword that holds them, so that keyword's own error is
  # dropped; a combinator keeps its members' failures inside its own.
  @containers ~w(properties patternProperties additionalProperties items prefixItems
                 items_as_prefix additionalItems unevaluatedProperties unevaluatedItems)a

  # A failure `RefOnce` kept stands in the errors once for each way to it
  # and is listed the first time it is met: a later one gives `:listed`,
  # which keeps the keyword around it from adding a message of its own.
  defp listed(errors, under) do
    around = Process.put(@listed, {MapSet.new(), under})

    try do
      errors |> jsv_errors() |> Enum.reject(&(&1 == :listed))
    after
      if around, do: Process.put(@listed, around), else: Process.delete(@listed)
    end
  end

  # `JSV` flattens only the top-level list: a branch's errors (allOf's
  # `invalidated`, if's `after_errors`) are a deep list when the branch
  # failed in more than one place.
  defp jsv_errors(errors), do: errors |> :lists.flatten() |> Enum.flat_map(&jsv_error/1)

  defp jsv_error({RefOnce, number, errors}) do
    {listed, under} = Process.get(@listed)

    if number in listed do
      [:listed]
    else
      Process.put(@listed, {MapSet.put(listed, number), under})
      jsv_errors(errors)
    end
  end

  defp jsv_error(%{kind: kind}) when kind in @containers, do: []

  defp jsv_error(%{kind: :propertyNames, args: args, data_path: data_path}),
    do: [error([Keyword.get(args, :key) | data_path], "name does not match propertyNames")]

  defp jsv_error(%{kind: :allOf, args: args} = error) do
    case inner_errors(Keyword.get(args, :invalidated, [])) do
      [] -> [error(error.data_path, "does not match allOf")]
      errors -> errors
    end
  end

  defp jsv_error(%{kind: :jsv@if, args: args} = error) do
    case args |> Keyword.get(:after_errors, []) |> jsv_errors() do
      [] -> [error(error.data_path, "does not match then or else")]
      errors -> errors
    end
  end

  defp jsv_error(%{eval_path: eval_path} = error) do
    if :propertyNames in List.wrap(eval_path),
      do: [],
      else: [error(error.data_path, jsv_message(error.kind, error.args))]
  end

  # Each failed member as `{index, errors}` (`JSV` 0.28). Another shape,
  # from a later `JSV`, is logged and leaves the keyword's own message.
  defp inner_errors(invalidated) do
    Enum.flat_map(invalidated, fn
      {_index, errors} when is_list(errors) ->
        jsv_errors(errors)

      other ->
        Logger.warning(
          "JSV gave a JSON Schema member failure as #{shape(other)}, not {index, errors}"
        )

        []
    end)
  end

  # What a term is, without its content: a failure carries the data.
  defp shape(term) when is_tuple(term), do: "a tuple of #{tuple_size(term)}"
  defp shape(term) when is_map(term), do: "a map"
  defp shape(term) when is_list(term), do: "a list"
  defp shape(_term), do: "another term"

  defp jsv_message(:type, args), do: "type must be #{type_text(Keyword.get(args, :type))}"

  defp jsv_message(:required, args),
    do: "missing #{Enum.join(Keyword.get(args, :required, []), ", ")}"

  defp jsv_message(:enum, _args), do: "is not one of the allowed values"
  defp jsv_message(:const, _args), do: "is not the required value"
  defp jsv_message(:pattern, args), do: "does not match #{Keyword.get(args, :pattern)}"
  defp jsv_message(:format, args), do: "is not a valid #{Keyword.get(args, :format)}"
  defp jsv_message(:boolean_schema, _args), do: "is not allowed"
  defp jsv_message(:not, _args), do: "matches the schema under not"
  defp jsv_message(:anyOf, _args), do: "matches none of anyOf"
  defp jsv_message(:uniqueItems, _args), do: "items must be unique"
  defp jsv_message(:minContains, _args), do: "has too few items matching contains"
  defp jsv_message(:maxContains, _args), do: "has too many items matching contains"

  defp jsv_message(:oneOf, args) do
    case Keyword.get(args, :validated, []) do
      [] -> "matches none of oneOf"
      _more -> "matches more than one of oneOf"
    end
  end

  defp jsv_message(:dependentRequired, args) do
    "missing #{Enum.join(Keyword.get(args, :missing, []), ", ")} (required with #{Keyword.get(args, :parent)})"
  end

  # minimum, maximum, exclusive*, minLength, maxLength, minItems, maxItems,
  # minProperties, maxProperties, multipleOf: the limit is in the args under
  # the keyword's name, or `n`. `JSV` keeps multipleOf as a `Decimal` when
  # the `decimal` package is loaded, which the SDK does not depend on, so
  # its fields are read rather than its functions called.
  defp jsv_message(kind, args) do
    case Keyword.get(args, kind, Keyword.get(args, :n)) do
      limit when is_number(limit) ->
        "#{kind} #{limit}"

      %{__struct__: Decimal, sign: sign, coef: coef, exp: exp}
      when sign in [1, -1] and is_integer(coef) and is_integer(exp) ->
        "#{kind} #{decimal_text(sign, coef, exp)}"

      _other ->
        "fails #{kind}"
    end
  end

  defp decimal_text(sign, coef, exp) when exp >= 0,
    do: Integer.to_string(sign * coef * Integer.pow(10, exp))

  defp decimal_text(sign, coef, exp) do
    digits = coef |> Integer.to_string() |> String.pad_leading(1 - exp, "0")
    {whole, fraction} = String.split_at(digits, String.length(digits) + exp)
    if(sign < 0, do: "-", else: "") <> whole <> "." <> fraction
  end

  # `JSV`'s data path runs from the value up to the root. Only for `listed/2`,
  # which keeps what this reads while it lists the errors.
  defp error(reversed_path, message) do
    TimeLimit.check!()
    {_listed, under} = Process.get(@listed)
    %{path: path_text(under ++ Enum.reverse(RefOnce.path(reversed_path))), message: message}
  end

  # `JsonXema`'s reason mirrors the value: `properties` and `items` hold the
  # reasons of members, every other key a constraint that failed here.
  # `value` is the offending value and is never shown.
  defp xema_walk(reason, path) when is_map(reason) do
    Enum.flat_map(reason, fn
      {:value, _value} ->
        []

      {:properties, members} when is_map(members) ->
        Enum.flat_map(members, fn {name, sub} -> xema_walk(sub, path ++ [name]) end)

      {:items, members} when is_map(members) ->
        Enum.flat_map(members, fn {index, sub} -> xema_walk(sub, path ++ [index]) end)

      {:items, members} when is_list(members) ->
        members
        |> Enum.with_index()
        |> Enum.flat_map(fn {sub, index} -> xema_walk(sub, path ++ [index]) end)

      {key, expected} ->
        [%{path: path_text(path), message: xema_message(key, expected)}]
    end)
  end

  defp xema_walk(_reason, path),
    do: [%{path: path_text(path), message: "does not match the schema"}]

  defp xema_message(:type, type), do: "type must be #{type_text(type)}"
  defp xema_message(:required, names) when is_list(names), do: "missing #{Enum.join(names, ", ")}"
  defp xema_message(:enum, _values), do: "is not one of the allowed values"
  defp xema_message(:const, _value), do: "is not the required value"
  defp xema_message(:pattern, pattern) when is_binary(pattern), do: "does not match #{pattern}"

  defp xema_message(key, expected) when is_number(expected) or is_boolean(expected),
    do: "#{key} #{expected}"

  defp xema_message(key, _expected), do: "fails #{key}"

  defp type_text(types) when is_list(types), do: Enum.map_join(types, " or ", &to_string/1)
  defp type_text(type), do: to_string(type)

  defp path_text(path) do
    {shown, deeper} = Enum.split(path, @max_path_depth)

    text =
      Enum.reduce(shown, "$", fn
        index, acc when is_integer(index) -> acc <> "[#{index}]"
        name, acc -> acc <> "." <> path_name(to_string(name))
      end)

    if deeper == [], do: text, else: text <> "…"
  end

  defp path_name(name) do
    if byte_size(name) <= @max_path_name and not String.match?(name, ~r/[[:cntrl:]]/u),
      do: name,
      else: "*"
  end
end
