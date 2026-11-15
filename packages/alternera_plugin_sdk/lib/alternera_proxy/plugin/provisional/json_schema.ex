defmodule AlterneraProxy.Plugin.Provisional.JsonSchema do
  @moduledoc """
  Provisional: added for Validate JSON and the proxy's `json_schema` test
  assertions, so that every JSON Schema check reads a schema the same way,
  reports a mismatch the same way and compiles a schema once. A change to it
  needs a changelog line but no new major (`docs/USER_PLUGINS_DESIGN.md`).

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
  * drafts 4 and 6 are read by `JsonXema`, as they were before `JSV`;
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

  alias AlterneraProxy.Plugin.Provisional.Cache
  alias AlterneraProxy.Plugin.Provisional.JsonSchema.AnyFormat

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

  @cache "json_schema"

  # Keywords whose value is data, not a schema: a `$schema` inside one is
  # left as written.
  @data_keywords ~w(const enum default examples)

  @registry "registry:"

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

  defp check_value({:jsv, root}, value) do
    case JSV.validate(value, root) do
      {:ok, _cast} -> :ok
      {:error, %JSV.ValidationError{errors: errors}} -> {:error, sorted(jsv_errors(errors))}
    end
  end

  defp check_value({:xema, xema}, value) do
    case JsonXema.validate(xema, value) do
      :ok ->
        :ok

      {:error, %JsonXema.ValidationError{reason: reason}} ->
        {:error, sorted(xema_walk(reason, []))}
    end
  end

  # The key is the schema as given, so two tenants with the same schema
  # share its build and a tenant's schema never reaches another's. A schema
  # that does not build is not kept; a failure of the cache itself raises.
  defp compiled(schema) do
    case Cache.get(@cache, schema) do
      {:ok, compiled} ->
        {:ok, compiled}

      :miss ->
        with {:ok, compiled} <- build(schema) do
          :ok = Cache.put(@cache, schema, compiled)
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
    case JSV.build(schema, default_meta: @draft_07, formats: formats()) do
      {:ok, root} ->
        {:ok, {:jsv, root}}

      # `AnyFormat` claims every format; should `JSV` stop asking it the way
      # it does, the schema is built with formats as annotations rather
      # than refused.
      {:error, %JSV.BuildError{reason: {:unsupported_format, format}}} ->
        Logger.warning(
          "JSON Schema: JSV refused format #{inspect(format)}, which AnyFormat claims; " <>
            "this schema's formats are not checked"
        )

        case JSV.build(schema, default_meta: @draft_07, formats: false) do
          {:ok, root} -> {:ok, {:jsv, root}}
          {:error, error} -> {:error, build_error(error)}
        end

      {:error, error} ->
        {:error, build_error(error)}
    end
  rescue
    error -> {:error, build_error(error)}
  end

  defp build_xema(schema) do
    {:ok, {:xema, JsonXema.new(schema)}}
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

  defp jsv_errors(errors), do: Enum.flat_map(errors, &jsv_error/1)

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
    case args |> Keyword.get(:after_err_vctx) |> context_errors() do
      [] -> [error(error.data_path, "does not match then or else")]
      errors -> errors
    end
  end

  defp jsv_error(%{eval_path: eval_path} = error) do
    if :propertyNames in List.wrap(eval_path),
      do: [],
      else: [error(error.data_path, jsv_message(error.kind, error.args))]
  end

  defp inner_errors(invalidated) do
    Enum.flat_map(invalidated, fn
      {_index, context} -> context_errors(context)
      _other -> []
    end)
  end

  defp context_errors(%{errors: errors}) when is_list(errors), do: jsv_errors(errors)
  defp context_errors(_other), do: []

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

  # `JSV`'s data path runs from the value up to the root.
  defp error(reversed_path, message),
    do: %{path: path_text(Enum.reverse(reversed_path)), message: message}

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
    Enum.reduce(path, "$", fn
      index, acc when is_integer(index) -> acc <> "[#{index}]"
      name, acc -> acc <> "." <> path_name(to_string(name))
    end)
  end

  defp path_name(name) do
    if byte_size(name) <= @max_path_name and not String.match?(name, ~r/[[:cntrl:]]/u),
      do: name,
      else: "*"
  end
end
