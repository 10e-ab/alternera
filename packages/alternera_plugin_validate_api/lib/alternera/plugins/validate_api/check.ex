defmodule Alternera.Plugins.ValidateApi.Check do
  @moduledoc """
  The checks of a Validate API definition step
  (`Alternera.Plugins.ValidateApi`), pure: the definition as the host
  compiled it (`Alternera.Plugin.schema_field`, `api_definition`),
  prepared once by `prepare/1` into plain data (the compiler embeds
  prepared settings), against what the step read of the exchange.

  ## Finding the operation

  The request's path, its escapes decoded (an escaped `/` stays inside
  its segment) and less the definition's base path, is matched against
  each operation's path, a `{name}` standing for one non-empty segment
  (or part of one: `/files/{name}.json`) and every other character for
  itself; a trailing `/` that no path has is dropped. A path with fewer
  parameters wins over one with more, as OpenAPI's concrete paths win
  over templated ones. Among the operations at the matching path, the
  request's method picks one; a `HEAD` the definition has no operation
  for is checked as its `GET`. A path outside the base path, or none that
  matches, is a mismatch with status 404; a path that matches with no
  operation for the method, 405. On the response side (`outside_base:
  :as_is`) a path outside the base path is matched as it stands, since a
  rewrite may have stripped the base path from the forwarded request.

  ## Parameters

  A parameter's value is text in the request, read as its schema's `type`
  says before the schema checks it: `integer`, `number` and `boolean`
  parse (text that does not parse stays text, so the schema says why), an
  `array` splits as its `style` does (a query in `form` style with
  `explode`, the default, takes each value its name is sent with; without
  explode, and `simple` style, on commas; `pipeDelimited` on `|`,
  `spaceDelimited` on spaces), each item read by the items' schema. An
  `object` is read into its properties as its style writes them, each by
  its property's schema (or `additionalProperties`'): `deepObject`
  (whatever its schema's type) from the query's `name[property]` pairs,
  `form` with explode from a pair for each property the schema names (not
  checked when it names none), `form` without explode and `simple`
  without it from alternating names and values (`r,1,g,2`), `simple` with
  explode from `r=1,g=2`; an empty value is the empty object, and a
  property sent more than once is a list. A
  parameter given by `content` (the host names its media type) is decoded
  as JSON when that type is JSON, and not checked otherwise. A parameter
  whose schema has no `type` (a `oneOf`, say) is checked for being there,
  not against its schema. A required parameter that is missing is a
  mismatch; a path parameter always is.

  ## Bodies

  The body's media type (its `Content-Type`, without parameters, any case)
  picks the operation's content: the exact type, else `type/*`, else
  `*/*`; a type none of these lists is a mismatch, which a run without
  the body (`media_type` among the checks, `body` not: the head run)
  reports from the head. A JSON type (`application/json` or a `+json` type) is decoded and
  checked against its schema; any other type is accepted as it is. An
  empty body is a mismatch only when the request body is required. A
  request body to an operation that takes none is a mismatch.

  ## Responses

  The response's status picks the operation's response: the exact status,
  else its class (`2XX`), else `default`; none is a mismatch. Its declared
  headers are checked as parameters are, and its body as a request body
  is, except that an empty body is accepted (a `HEAD`, a `204`, a `304`,
  or a body the definition leaves out).
  """

  alias Alternera.JsonSchema

  @type error :: %{String.t() => String.t()}

  @doc """
  The definition compiled by the host, prepared for `run_request/3` and
  `run_response/3`: each operation's path as a pattern, each schema
  checked. `{:ok, definition}` or `{:error, [message]}`. The definition's
  `unbounded` holds `{side, check}` for each check (`"query"`, `"body"`, ...)
  that has a schema whose check may pass its time (`JsonSchema.bounded?/1`).
  """
  @spec prepare(map()) :: {:ok, map()} | {:error, [String.t()]}
  def prepare(%{"operations" => operations} = definition) when is_list(operations) do
    errors =
      for operation <- operations,
          {_side, _check, where, schema} <- schemas(operation),
          {:error, reason} <- [JsonSchema.check(schema)],
          do:
            "#{operation["method"]} #{operation["path"]}: #{where}: the schema is not valid: #{reason}"

    case errors do
      [] ->
        {:ok,
         %{
           name: definition["name"],
           revision: definition["revision"],
           version: definition["version"],
           base_path: definition["base_path"],
           unbounded: unbounded(operations),
           operations:
             operations
             |> Enum.map(&prepare_operation/1)
             |> Enum.sort_by(&{&1.params, -&1.literal})
         }}

      errors ->
        {:error, errors}
    end
  end

  def prepare(_definition), do: {:error, ["the API definition has no operations list"]}

  defp unbounded(operations) do
    for operation <- operations,
        {side, check, _where, schema} <- schemas(operation),
        not JsonSchema.bounded?(schema),
        uniq: true,
        do: {side, check}
  end

  # Every schema of an operation, with the side and the check that uses it.
  defp schemas(operation) do
    parameters =
      for %{"schema" => %{} = schema} = parameter <- List.wrap(operation["parameters"]),
          do:
            {:request, place_check(parameter["in"]),
             "#{parameter["in"]} parameter #{parameter["name"]}", schema}

    body =
      case operation["request_body"] do
        %{"content" => %{} = content} ->
          for {type, %{} = schema} <- content,
              do: {:request, "body", "request body #{type}", schema}

        _none ->
          []
      end

    responses =
      for {status, response} <- Map.get(operation, "responses") || %{},
          {check, where, schema} <- response_schemas(response),
          do: {:response, check, "response #{status} #{where}", schema}

    parameters ++ body ++ responses
  end

  # A parameter's place as the check that reads it names it.
  defp place_check("header"), do: "headers"
  defp place_check("cookie"), do: "cookies"
  defp place_check(place), do: place

  defp response_schemas(%{} = response) do
    content = for {type, %{} = schema} <- response["content"] || %{}, do: {"body", type, schema}

    headers =
      for %{"schema" => %{} = schema} = header <- List.wrap(response["headers"]),
          do: {"headers", "header #{header["name"]}", schema}

    content ++ headers
  end

  defp response_schemas(_response), do: []

  defp prepare_operation(operation) do
    tokens = tokens(operation["path"])
    names = for {:param, name} <- tokens, do: name

    %{
      key: "#{operation["method"]} #{operation["path"]}",
      method: operation["method"],
      path: operation["path"],
      names: names,
      segments: segments(tokens),
      params: length(names),
      literal: Enum.sum(for {:lit, text} <- tokens, do: String.length(text)),
      parameters: List.wrap(operation["parameters"]),
      request_body: operation["request_body"],
      responses: Map.get(operation, "responses") || %{}
    }
  end

  # `/files/{name}.json` as `[{:lit, "/files/"}, {:param, "name"}, {:lit,
  # ".json"}]`: plain data, which prepared settings must be.
  defp tokens(path) do
    ~r/\{[^}]*\}/
    |> Regex.split(path, include_captures: true, trim: true)
    |> Enum.map(fn part ->
      case Regex.run(~r/^\{([^}]*)\}$/, part) do
        [_, name] -> {:param, name}
        nil -> {:lit, part}
      end
    end)
  end

  # The tokens cut at each `/` of their literal text: one list of tokens
  # per segment of the path, since a parameter never takes a `/`.
  defp segments(tokens) do
    {last, done} =
      Enum.reduce(tokens, {[], []}, fn
        {:param, _name} = param, {current, done} ->
          {[param | current], done}

        {:lit, text}, {current, done} ->
          [first | rest] = String.split(text, "/")

          Enum.reduce(rest, {literal(first, current), done}, fn part, {current, done} ->
            {literal(part, []), [Enum.reverse(current) | done]}
          end)
      end)

    Enum.reverse([Enum.reverse(last) | done])
  end

  defp literal("", tokens), do: tokens
  defp literal(text, tokens), do: [{:lit, text} | tokens]

  # The values of the parameters when the path's `parts` (the path split at
  # `/`) match `segments`, else nil: a parameter takes one or more
  # characters other than `/`, the shortest that lets the rest match first.
  # Each segment is matched on its own and read once from the left
  # (`match_segment/2`), so the time grows with the path, never with the
  # ways to share a segment among its parameters.
  defp match([], [], acc), do: Enum.reverse(acc)

  defp match([segment | segments], [part | parts], acc) do
    case match_segment(segment, part, acc) do
      nil -> nil
      acc -> match(segments, parts, acc)
    end
  end

  defp match(_segments, _parts, _acc), do: nil

  # A parameter ends at the first place its following literal is found: an
  # earlier end leaves the most text for the rest, so a later one matches
  # nothing an earlier one does not. A literal that starts or ends the
  # segment is held to that end, and the parameter before an ending one
  # takes what is between.
  defp match_segment([], "", acc), do: acc
  defp match_segment([{:lit, text}], text, acc), do: acc
  defp match_segment([{:param, _name}], part, acc) when part != "", do: [part | acc]

  defp match_segment([{:lit, text} | tokens], part, acc) do
    if String.starts_with?(part, text),
      do: match_segment(tokens, drop(part, byte_size(text)), acc)
  end

  defp match_segment([{:param, _name}, {:lit, text}], part, acc) do
    length = byte_size(part) - byte_size(text)

    if length > 0 and String.ends_with?(part, text),
      do: [binary_part(part, 0, length) | acc]
  end

  defp match_segment([{:param, _name}, {:lit, text} | tokens], part, acc)
       when byte_size(part) > 1 do
    case :binary.match(part, text, scope: {1, byte_size(part) - 1}) do
      {at, length} ->
        match_segment(tokens, drop(part, at + length), [binary_part(part, 0, at) | acc])

      :nomatch ->
        nil
    end
  end

  # Two parameters with nothing between them: the first takes one byte.
  defp match_segment([{:param, _name}, {:param, _next} = next | tokens], part, acc)
       when byte_size(part) > 1,
       do: match_segment([next | tokens], drop(part, 1), [binary_part(part, 0, 1) | acc])

  defp match_segment(_tokens, _part, _acc), do: nil

  defp drop(part, length), do: binary_part(part, length, byte_size(part) - length)

  # ---- Finding the operation -------------------------------------------------------

  @doc """
  The operation `method` and `path` (the request's, raw) reach, with its
  path parameters: `{:ok, operation, path_params}` or `{:error, status,
  message}`.
  """
  @spec find(map(), String.t(), String.t(), keyword()) ::
          {:ok, map(), %{String.t() => String.t()}} | {:error, pos_integer(), String.t()}
  def find(definition, method, path, opts \\ []) do
    with {:ok, relative} <- relative(definition.base_path, readable(path), opts[:outside_base]) do
      matching = matching(definition.operations, relative)

      case matching do
        [] ->
          {:error, 404, "the definition has no path that matches #{relative}"}

        [{first, _captures} | _rest] ->
          # The most concrete path matched first; its operations only.
          at_path = Enum.filter(matching, fn {operation, _} -> operation.path == first.path end)
          by_method(at_path, String.upcase(method), first.path)
      end
    end
  end

  # The operations whose path matches, the most concrete first; a path
  # with a trailing slash none matches is tried without it.
  defp matching(operations, relative) do
    parts = String.split(relative, "/")

    found =
      for operation <- operations,
          captures = match(operation.segments, parts, []),
          captures != nil,
          do: {operation, captures}

    if found == [] and relative != "/" and String.ends_with?(relative, "/"),
      do: matching(operations, String.trim_trailing(relative, "/")),
      else: found
  end

  # The request's path with its escapes decoded, so a definition's
  # literal `/café` matches `/caf%C3%A9`, except an escaped `/` (`%2F`),
  # which stays escaped inside its segment. A malformed escape is left as
  # it was sent.
  defp readable(path) do
    path
    |> String.split(["%2F", "%2f"])
    |> Enum.map_join("%2F", fn part ->
      try do
        URI.decode(part)
      rescue
        ArgumentError -> part
      end
    end)
  end

  # The path less the base path. `outside_base: :as_is` reads a path
  # outside it as an operation's path itself: on the response side, where
  # the path is the one forwarded, a rewrite may have stripped the base.
  defp relative(base, path, _outside) when base in [nil, "", "/"], do: {:ok, path}

  defp relative(base, path, outside) do
    cond do
      path == base -> {:ok, "/"}
      String.starts_with?(path, base <> "/") -> {:ok, String.replace_prefix(path, base, "")}
      outside == :as_is -> {:ok, path}
      true -> {:error, 404, "the request path is not under the definition's base path #{base}"}
    end
  end

  defp by_method(at_path, method, path) do
    found =
      Enum.find(at_path, fn {operation, _} -> operation.method == method end) ||
        (method == "HEAD" &&
           Enum.find(at_path, fn {operation, _} -> operation.method == "GET" end))

    case found do
      {operation, captures} ->
        {:ok, operation, Map.new(Enum.zip(operation.names, Enum.map(captures, &decode/1)))}

      _none ->
        methods = Enum.map_join(at_path, ", ", fn {operation, _} -> operation.method end)
        {:error, 405, "the definition has no #{method} for #{path}, only #{methods}"}
    end
  end

  # The path is decoded already (`readable/1`) but for its `%2F`s.
  defp decode(segment), do: String.replace(segment, "%2F", "/")

  @doc """
  The operation of `definition` whose key (`"GET /orders/{id}"`) is `key`,
  or nil: what a step's body run finds again from what its head run found.
  """
  @spec operation(map(), String.t()) :: map() | nil
  def operation(definition, key), do: Enum.find(definition.operations, &(&1.key == key))

  # ---- The request -------------------------------------------------------------------

  @doc """
  The errors of a request to `operation`: `checks` says which parts are
  checked (`"path"`, `"query"`, `"headers"`, `"cookies"`, `"body"`),
  `request` holds what was read (`path_params`, `query` the raw query
  string or nil, `headers` lower-cased names to values, the `Cookie`
  header among them, `body` the body or nil, and
  `body_declared?`, false when the head declares no body).
  """
  @spec request_errors(map(), MapSet.t(), map()) :: [error()]
  def request_errors(operation, checks, request) do
    places = checked_places(checks)

    read = %{
      query: if("query" in places, do: query_values(request.query), else: %{}),
      cookies: if("cookie" in places, do: cookie_values(request.headers), else: %{})
    }

    parameter_errors =
      for parameter <- operation.parameters,
          parameter["in"] in places,
          error <- parameter_errors(parameter, values(parameter, request, read)),
          do: error

    body_errors =
      cond do
        MapSet.member?(checks, "body") ->
          request_body_errors(operation.request_body, request)

        MapSet.member?(checks, "media_type") and Map.get(request, :body_declared?) != false ->
          request_media_type_errors(operation.request_body, request.headers)

        true ->
          []
      end

    parameter_errors ++ body_errors
  end

  # The head's part of the body check, in a run without the body (the
  # head run, or one a `skip_body` left alone): a Content-Type the
  # operation's request body does not list. No Content-Type, a body the
  # operation does not describe, a head that declares no body
  # (`body_declared?` false) and an empty body (Content-Length 0) are the
  # body check's to judge.
  defp request_media_type_errors(%{"content" => content}, headers)
       when map_size(content) > 0 do
    if empty_body?(headers), do: [], else: media_type_errors(content, headers, "request")
  end

  defp request_media_type_errors(_request_body, _headers), do: []

  defp checked_places(checks) do
    for {check, place} <- [
          {"path", "path"},
          {"query", "query"},
          {"headers", "header"},
          {"cookies", "cookie"}
        ],
        MapSet.member?(checks, check),
        do: place
  end

  defp values(%{"in" => "path", "name" => name}, request, _read),
    do: List.wrap(Map.get(request.path_params, name))

  defp values(%{"in" => "query"} = parameter, _request, read),
    do: place_values(parameter, read.query)

  defp values(%{"in" => "header", "name" => name}, request, _read),
    do: header_values(request.headers, name)

  defp values(%{"in" => "cookie"} = parameter, _request, read),
    do: place_values(parameter, read.cookies)

  # A query's or cookies' values of the parameter: those sent under its
  # name, or, for an object spread over several names (`spread_object?/1`),
  # `{:pairs, [{property, value}]}`, each property's name decoded and its
  # value as sent.
  defp place_values(%{"name" => name} = parameter, source) do
    cond do
      not spread_object?(parameter) ->
        Map.get(source, name, [])

      parameter["style"] == "deepObject" ->
        pairs =
          for {key, values} <- Enum.sort(source),
              property = deep_property(key, name),
              property != nil,
              value <- values,
              do: {property, value}

        {:pairs, pairs}

      true ->
        case properties(parameter["schema"]) do
          [] ->
            :unchecked

          properties ->
            pairs =
              for property <- properties,
                  value <- Map.get(source, property, []),
                  do: {property, value}

            {:pairs, pairs}
        end
    end
  end

  # An object sent as several pairs rather than under its own name:
  # `deepObject` (`color[r]=1&color[g]=2`, an object whatever its schema
  # says), or an object in `form` with `explode` (`r=1&g=2`, a pair for
  # each property the schema names; one that names none is not checked,
  # as its pairs cannot be told from the query's others).
  defp spread_object?(%{"schema" => %{} = schema} = parameter) do
    not Map.has_key?(parameter, "content") and
      (parameter["style"] == "deepObject" or
         (parameter["style"] == "form" and parameter["explode"] == true and object?(schema)))
  end

  defp spread_object?(_parameter), do: false

  # `name[property]`'s property, or nil for another name or an empty one.
  # OpenAPI does not say how a nested key reads; `name[a][b]` is kept as
  # the property `a[b]`, so a schema that does not allow it names it so.
  defp deep_property(key, name) do
    prefix = name <> "["

    with true <- String.starts_with?(key, prefix),
         rest = binary_part(key, byte_size(prefix), byte_size(key) - byte_size(prefix)),
         true <- String.ends_with?(rest, "]"),
         inner when inner != "" <- binary_part(rest, 0, byte_size(rest) - 1) do
      case String.split(inner, "][", parts: 2) do
        [property] -> property
        [property, nested] -> property <> "[" <> nested <> "]"
      end
    else
      _other -> nil
    end
  end

  # The query's pairs by decoded name, each value as sent: it is decoded
  # after a list is split on its separator (`decode/2`), so an encoded
  # `,` inside an item stays in it. A pair without `=` has an empty value;
  # an empty piece (`a=1&&b=2`) is none.
  defp query_values(nil), do: %{}
  defp query_values(""), do: %{}

  defp query_values(query) do
    query
    |> String.split("&")
    |> Enum.reduce(%{}, fn piece, acc ->
      case String.split(piece, "=", parts: 2) do
        [""] -> acc
        [name] -> add_value(acc, decode("query", name), "")
        [name, value] -> add_value(acc, decode("query", name), value)
      end
    end)
    |> in_order()
  end

  # The `Cookie` header's pairs (`name=value`, split on `;`, every `Cookie`
  # header a request sent, as HTTP/2 may split them), by name, case kept,
  # in the order sent, each value as sent but for the double quotes RFC
  # 6265 lets one stand in (`decode/2` decodes it after any split). A pair
  # without `=` is no cookie.
  defp cookie_values(headers) do
    headers
    |> header_values("cookie")
    |> Enum.flat_map(&String.split(&1, ";"))
    |> Enum.reduce(%{}, fn pair, acc ->
      case String.split(String.trim(pair), "=", parts: 2) do
        [name, value] when name != "" -> add_value(acc, name, unquote_cookie(value))
        _no_pair -> acc
      end
    end)
    |> in_order()
  end

  # A name's values are gathered last first, so that a name repeated many
  # times costs no copy of its list each time, and turned once at the end.
  defp add_value(values, name, value), do: Map.update(values, name, [value], &[value | &1])

  defp in_order(values),
    do: Map.new(values, fn {name, values} -> {name, Enum.reverse(values)} end)

  defp unquote_cookie(<<?", rest::binary>> = value) when byte_size(rest) > 0 do
    if String.ends_with?(rest, "\""), do: binary_part(rest, 0, byte_size(rest) - 1), else: value
  end

  defp unquote_cookie(value), do: value

  # A query or cookie value's text as its place encodes it: a query's as a
  # form (`+` a space), a cookie's percent-encoded; one that does not
  # decode stays as sent. Path and header values arrive decoded already.
  defp decode("query", text) do
    URI.decode_www_form(text)
  rescue
    ArgumentError -> text
  end

  defp decode("cookie", text) do
    URI.decode(text)
  rescue
    ArgumentError -> text
  end

  defp decode(_place, text), do: text

  defp header_values(headers, name) do
    case Map.get(headers, String.downcase(name)) do
      nil -> []
      values when is_list(values) -> values
      value -> [to_string(value)]
    end
  end

  defp parameter_errors(_parameter, :unchecked), do: []

  defp parameter_errors(%{"in" => place, "name" => name} = parameter, missing)
       when missing in [[], {:pairs, []}] do
    if parameter["required"],
      do: [error(where(place, name), "is required and missing")],
      else: []
  end

  defp parameter_errors(%{"in" => place, "name" => name} = parameter, raw) do
    case parameter["schema"] do
      %{} = schema ->
        case read(schema, raw, parameter) do
          :unchecked -> []
          value -> schema_errors(schema, value, where(place, name))
        end

      _none ->
        []
    end
  end

  defp where("header", name), do: "header " <> String.downcase(name)
  defp where(place, name), do: "#{place} #{name}"

  # The text of a parameter as its schema's type reads it, or `:unchecked`.
  defp read(schema, {:pairs, pairs}, parameter), do: object(schema, pairs, parameter["in"])

  # A parameter given by `content` rather than a style: a JSON media type
  # is decoded (text that is not JSON stays text, so the schema says why);
  # any other is not checked.
  defp read(_schema, raw, %{"content" => media_type} = parameter) do
    if json_type?(media_type) do
      text = decode(parameter["in"], hd(raw))

      case Jason.decode(text) do
        {:ok, value} -> value
        {:error, _not_json} -> text
      end
    else
      :unchecked
    end
  end

  defp read(schema, raw, parameter) do
    case type(schema, schema) do
      "array" ->
        item_type = type(schema["items"] || %{}, schema)

        Enum.map(split(raw, parameter), &scalar(item_type, decode(parameter["in"], &1)))

      "object" ->
        read_object(schema, raw, parameter)

      nil ->
        if object?(schema), do: read_object(schema, raw, parameter), else: :unchecked

      type ->
        scalar(type, decode(parameter["in"], hd(raw)))
    end
  end

  # The schema's type: its own, the first that is not "null" of a list,
  # or the type of the `$defs` entry it refers to.
  defp type(%{"type" => type}, _root) when is_binary(type), do: type

  defp type(%{"type" => types}, _root) when is_list(types),
    do: Enum.find(types, &(&1 != "null"))

  defp type(%{"$ref" => "#/$defs/" <> name}, root) do
    case get_in(root, ["$defs", unescape(name)]) do
      %{} = target -> type(Map.delete(target, "$ref"), root)
      _missing -> nil
    end
  end

  defp type(_schema, _root), do: nil

  defp unescape(segment), do: segment |> String.replace("~1", "/") |> String.replace("~0", "~")

  defp split(raw, %{"in" => place, "style" => "form", "explode" => true})
       when place in ["query", "cookie"],
       do: raw

  # A list's items, cut at its separator as the text arrives: a query's is
  # still encoded, so a space is `%20` or `+` and a pipe may be `%7C`; a
  # comma is one only when literal, so an encoded `,` stays in its item.
  defp split(raw, parameter) do
    separators = separators(parameter["style"], parameter["in"])
    raw |> Enum.join(hd(separators)) |> String.split(separators)
  end

  defp read_object(schema, raw, parameter) do
    case object_pairs(raw, parameter) do
      {:ok, pairs} -> object(schema, pairs, parameter["in"])
      :text -> decode(parameter["in"], Enum.join(raw, ","))
      :unchecked -> :unchecked
    end
  end

  # An object schema: its type says so, or it has none and describes
  # properties (a `$defs` reference followed).
  defp object?(schema) do
    case type(schema, schema) do
      "object" ->
        true

      nil ->
        object = resolve(schema, schema)
        Map.has_key?(object, "properties") or Map.has_key?(object, "additionalProperties")

      _other ->
        false
    end
  end

  # An object sent under its own name, as its style writes it, cut before
  # its parts are decoded (an encoded `,` or `=` stays in its part):
  # `form` without explode and `simple` without it alternate names and
  # values (`r,1,g,2`), `simple` with explode writes `r=1,g=2`; an empty
  # value is the empty object. Text that is not of that shape is `:text`
  # (the schema says it is not an object); any other style, `:unchecked`.
  defp object_pairs(raw, %{"style" => style} = parameter) do
    place = parameter["in"]
    parts = raw |> Enum.join(",") |> String.split(",")

    cond do
      style not in ["form", "simple"] ->
        :unchecked

      parts == [""] ->
        {:ok, []}

      parameter["explode"] != true ->
        if rem(length(parts), 2) == 0,
          do:
            {:ok,
             for([key, value] <- Enum.chunk_every(parts, 2), do: {decode(place, key), value})},
          else: :text

      style == "simple" ->
        pairs = Enum.map(parts, &String.split(&1, "=", parts: 2))

        if Enum.all?(pairs, &match?([_key, _value], &1)),
          do: {:ok, for([key, value] <- pairs, do: {decode(place, key), value})},
          else: :text

      true ->
        :unchecked
    end
  end

  defp object_pairs(_raw, _parameter), do: :unchecked

  # The object `pairs` (`{property, value as sent}`) make, each value read
  # by its property's schema: a property sent more than once is a list,
  # which an `array` property reads item by item and any other type's
  # schema refuses.
  defp object(schema, pairs, place) do
    pairs
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {property, values} ->
      property_schema = property_schema(schema, property)

      value =
        case {type(property_schema, schema), values} do
          {"array", values} ->
            item_type = type(property_schema["items"] || %{}, schema)
            Enum.map(values, &scalar(item_type, decode(place, &1)))

          {type, [value]} ->
            scalar(type, decode(place, value))

          {type, values} ->
            Enum.map(values, &scalar(type, decode(place, &1)))
        end

      {property, value}
    end)
  end

  # The names an object schema gives its properties (a `$defs` reference
  # followed), sorted.
  defp properties(schema) do
    case resolve(schema, schema)["properties"] do
      %{} = properties -> properties |> Map.keys() |> Enum.sort()
      _none -> []
    end
  end

  # A property's schema (a `$defs` reference followed): its own, else
  # `additionalProperties` when that is one, else none.
  defp property_schema(schema, property) do
    object = resolve(schema, schema)

    case object["properties"] do
      %{^property => %{} = property_schema} ->
        resolve(property_schema, schema)

      _other ->
        case object["additionalProperties"] do
          %{} = additional -> resolve(additional, schema)
          _none -> %{}
        end
    end
  end

  defp resolve(%{"$ref" => "#/$defs/" <> name} = schema, root) do
    case get_in(root, ["$defs", unescape(name)]) do
      %{} = target -> target
      _missing -> schema
    end
  end

  defp resolve(schema, _root), do: schema

  defp separators("spaceDelimited", "query"), do: [" ", "%20", "+"]
  defp separators("spaceDelimited", _place), do: [" "]
  defp separators("pipeDelimited", "query"), do: ["|", "%7C", "%7c"]
  defp separators("pipeDelimited", _place), do: ["|"]
  defp separators(_form_or_simple, _place), do: [","]

  defp scalar("integer", text) do
    case Integer.parse(text) do
      {integer, ""} -> integer
      _other -> text
    end
  end

  defp scalar("number", text) do
    case {Integer.parse(text), Float.parse(text)} do
      {{integer, ""}, _} -> integer
      {_, {float, ""}} -> float
      _other -> text
    end
  end

  defp scalar("boolean", "true"), do: true
  defp scalar("boolean", "false"), do: false
  defp scalar(_type, text), do: text

  defp request_body_errors(nil, %{body: body}) when body in [nil, ""], do: []

  defp request_body_errors(nil, _request),
    do: [error("body", "the operation takes no request body")]

  defp request_body_errors(%{"required" => required}, %{body: body}) when body in [nil, ""] do
    if required, do: [error("body", "the request body is required and empty")], else: []
  end

  defp request_body_errors(%{"content" => content}, request),
    do: body_errors(content, request.headers, request.body, "request")

  # ---- The response ------------------------------------------------------------------

  @doc """
  The errors of a response from `operation`: `checks` says which parts
  are checked (`"status"`, `"headers"`, `"body"`), `response` holds what
  was read (`method`, `status`, `headers`, `body`).
  """
  @spec response_errors(map(), MapSet.t(), map()) :: [error()]
  def response_errors(operation, checks, response) do
    case declared_response(operation.responses, response.status) do
      nil ->
        if MapSet.member?(checks, "status"),
          do: [error("status", "the definition gives no response for status #{response.status}")],
          else: []

      declared ->
        declared_header_errors(declared, checks, response) ++
          declared_body_errors(declared, checks, response)
    end
  end

  defp declared_header_errors(declared, checks, response) do
    if MapSet.member?(checks, "headers"),
      do:
        Enum.flat_map(declared["headers"] || [], fn header ->
          parameter_errors(
            Map.merge(%{"explode" => false}, header)
            |> Map.merge(%{"in" => "header", "style" => "simple"}),
            header_values(response.headers, header["name"])
          )
        end),
      else: []
  end

  # A response the definition gives no content describes no body:
  # many definitions leave `content` out of responses that have one,
  # so its body is not checked (`unchecked_body/3` says so). Without
  # the body (the head run, a `skip_body`), its Content-Type is.
  defp declared_body_errors(declared, checks, response) do
    content = declared["content"] || %{}

    cond do
      map_size(content) == 0 ->
        []

      body_to_check?(checks, response) ->
        body_errors(content, response.headers, response.body, "response")

      response_media_type?(checks, response) ->
        media_type_errors(content, response.headers, "response")

      true ->
        []
    end
  end

  @doc """
  Why a response's body was not checked although the step checks bodies:
  the response the definition gives for its status describes no content.
  `nil` when it was checked, or had nothing to check.
  """
  @spec unchecked_body(map(), MapSet.t(), map()) :: String.t() | nil
  def unchecked_body(operation, checks, response) do
    declared = declared_response(operation.responses, response.status)

    if declared != nil and body_to_check?(checks, response) and
         map_size(declared["content"] || %{}) == 0,
       do: "the definition describes no body for status #{response.status}"
  end

  # The step checks bodies and the response has one: not empty, not to HEAD.
  defp body_to_check?(checks, response),
    do:
      MapSet.member?(checks, "body") and response.body not in [nil, ""] and
        response.method != "HEAD"

  defp declared_response(responses, status) do
    Map.get(responses, Integer.to_string(status)) ||
      Enum.find_value(responses, fn {key, response} ->
        if String.upcase(key) == "#{div(status, 100)}XX", do: response
      end) ||
      Map.get(responses, "default")
  end

  # ---- Bodies ------------------------------------------------------------------------

  # A request body whose `content` lists no media type takes none (a
  # response's is not checked, `response_errors/3`).
  defp body_errors(content, _headers, _body, side) when map_size(content) == 0,
    do: [error("body", "the definition gives this #{side} no body")]

  defp body_errors(content, headers, body, side) do
    case header_values(headers, "content-type") do
      [] ->
        [error("header content-type", "the #{side} has a body and no Content-Type")]

      [content_type | _] ->
        type = media_type(content_type)

        case pick(content, type) do
          nil ->
            unlisted_media_type(content, type, side)

          {declared, schema} ->
            json_errors(json_type?(declared) or json_type?(type), schema, body, side)
        end
    end
  end

  defp media_type(content_type),
    do: content_type |> String.split(";") |> hd() |> String.trim() |> String.downcase()

  # The media type of a response without its body: not to HEAD, whose
  # Content-Type describes a body it does not carry, nor of a status that
  # has no body (1xx, 204, 304), nor of an empty body.
  defp response_media_type?(checks, response),
    do:
      MapSet.member?(checks, "media_type") and not MapSet.member?(checks, "body") and
        response.method != "HEAD" and not bodiless_status?(response.status) and
        not empty_body?(response.headers)

  defp bodiless_status?(status), do: status in 100..199 or status in [204, 304]

  defp empty_body?(headers), do: header_values(headers, "content-length") == ["0"]

  # The Content-Type against the content the definition lists, when there
  # is one: the same error the body check gives, so a body run after a
  # head run that reported it does not report it twice. Placed at the
  # header, as a parameter's error is, since the head run reports it.
  defp media_type_errors(content, headers, side) do
    case header_values(headers, "content-type") do
      [] -> []
      [content_type | _] -> unlisted_media_type(content, media_type(content_type), side)
    end
  end

  defp unlisted_media_type(content, type, side) do
    case pick(content, type) do
      nil ->
        [
          error(
            "header content-type",
            "the definition gives this #{side} no #{type} body, only " <>
              Enum.join(Enum.sort(Map.keys(content)), ", ")
          )
        ]

      _listed ->
        []
    end
  end

  # The exact type, else `type/*`, else `*/*`.
  defp pick(content, type) do
    by_type = Map.new(content, fn {key, schema} -> {media_type(key), {key, schema}} end)
    [main | _] = String.split(type, "/")

    Map.get(by_type, type) || Map.get(by_type, main <> "/*") || Map.get(by_type, "*/*")
  end

  defp json_type?(type) do
    base = media_type(type)
    base == "application/json" or String.ends_with?(base, "+json")
  end

  defp json_errors(false, _schema, _body, _side), do: []
  defp json_errors(true, nil, _body, _side), do: []

  # A body the step was handed unread (`ValidateApi`'s `held_body`): as
  # its document, checked piece by piece, or for a schema that does not
  # split through `whole`, which checks its text claimed and bounded; or
  # one that is not JSON, never read.
  defp json_errors(true, schema, {:doc, doc, whole}, side) do
    case JsonSchema.validate_doc(schema, doc) do
      :whole -> whole.(&json_errors(true, schema, &1, side))
      result -> result_errors(result, "body")
    end
  end

  defp json_errors(true, _schema, :not_json, side),
    do: [error("body", "the #{side} body is not JSON")]

  defp json_errors(true, schema, body, side) do
    case decode_json(body) do
      {:ok, value} -> schema_errors(schema, value, "body")
      {:error, _not_json} -> [error("body", "the #{side} body is not JSON")]
    end
  end

  defp schema_errors(schema, value, where),
    do: schema |> JsonSchema.validate(value) |> result_errors(where)

  # JSON.decode/1, refusing a number literal over @max_number_bytes bytes:
  # stdlib's decoder turns a literal of any length into a bignum with
  # binary_to_integer, about 136 ms of CPU per MiB of digits, and raises
  # system_limit past about 1.26 million digits instead of answering an
  # error. No JSON a client means sends a number that long.
  #
  # The same in `Matching.Body`, `Plugins.Validate` and `ValidateApi.Check`,
  # which reach no module in common but the SDK's, so it is copied:
  # test/alternera/bounded_json_decode_copies_test.exs fails when the copies
  # differ. Change all three, or move it into the SDK.
  @max_number_bytes 400

  defp decode_json(body) do
    case JSON.decode(body, :ok, integer: &bounded_integer/1, float: &bounded_float/1) do
      {decoded, :ok, ""} ->
        {:ok, decoded}

      {_decoded, :ok, rest} ->
        {:error, {:invalid_byte, byte_size(body) - byte_size(rest), :binary.at(rest, 0)}}

      {:error, _reason} = error ->
        error
    end
  catch
    :throw, {:number_too_long, size} -> {:error, {:number_too_long, size}}
  end

  defp bounded_integer(literal) when byte_size(literal) <= @max_number_bytes,
    do: String.to_integer(literal)

  defp bounded_integer(literal), do: throw({:number_too_long, byte_size(literal)})

  defp bounded_float(literal) when byte_size(literal) <= @max_number_bytes,
    do: String.to_float(literal)

  defp bounded_float(literal), do: throw({:number_too_long, byte_size(literal)})

  defp result_errors(result, where) do
    case result do
      :ok ->
        []

      {:error, errors} ->
        Enum.map(errors, fn %{path: path, message: message} ->
          error(where <> String.trim_leading(to_string(path), "$"), to_string(message))
        end)
    end
  end

  defp error(where, message), do: %{"path" => where, "message" => message}
end
