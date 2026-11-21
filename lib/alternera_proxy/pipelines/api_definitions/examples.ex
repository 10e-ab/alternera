defmodule AlterneraProxy.Pipelines.ApiDefinitions.Examples do
  @moduledoc """
  An API definition's examples (`Pipelines.ApiExample`) in and out of its
  OpenAPI document. An example is a scenario: one use case of one
  operation, its request and the responses it expects, named by the key
  OpenAPI's named examples share (the convention of the mock tools: every
  `examples.<key>` of one operation is one scenario).

    * `extract/1` reads every named Example Object out of the document's
      operations and groups them into scenarios, one per operation and key,
      and gives back the document without them;
    * `expand/2` is the way back: each scenario written as Example Objects
      under its key at their positions, inline; `order/2` is the order a
      writer gives the keys of each `examples` map it wrote, the examples'
      own, and `in_order/2` the document with those maps in it;
    * `check_body/1` is a scenario's save check, and `missing/2` what of
      it the document no longer has (a detached example).

  ## Where named examples are read

  On every operation under `paths` (a path item reached by `$ref` under
  `components.pathItems` too; one referring to another path is read there):
  its parameters and its path item's (the operation's win by `name` and
  `in`, as OpenAPI says), its request body's media types, its responses'
  media types and their headers. A `$ref` to `#/components/parameters`,
  `requestBodies`, `responses`, `headers` or `examples` is followed, so a
  shared component's examples are copied into each operation that uses
  it. A `$ref` that does not resolve inside the document is left out and
  named in the notes. The stored document keeps none of them: their
  `examples` maps go from the operations and from those components, and
  `components.examples` keeps only the entries something still refers to
  (a callback, a webhook, which are not read). A component a webhook or a
  callback reaches by `$ref` keeps its examples. The singular `example`, and
  a schema's `examples`, are not named examples and stay.

  ## A scenario

      %{
        "summary" => "A customer's open orders",
        "description" => "Only orders not yet shipped…",
        "request" => %{
          "path" => %{"id" => "ord_1042"},
          "query" => %{"status" => "open"},
          "headers" => %{"Accept-Language" => "en"},
          "cookies" => %{},
          "body" => %{"mediaType" => "application/json", "value" => %{…}}
        },
        "responses" => [
          %{"status" => "200", "mediaType" => "application/json", "value" => […],
            "headers" => %{"X-Total-Count" => 1}}
        ]
      }

  A parameter's or header's value is written as the value; a map is
  always the long form, an Example Object (`value`, `dataValue`,
  `serializedValue`, `externalValue`, `summary`, `description`), so an
  object value is written `%{"value" => %{…}}`. A body and a response
  carry the Example Object's fields beside `mediaType` (and `status`); a
  response may have no media type (a `204`, or only header examples).

  The scenario's `summary` and `description` come from the request body's
  Example Object, else the first response's, else a parameter's; a part
  whose own text is the same does not keep a copy. `expand/2` puts them on
  the request body's Example Object and on each response's, unless the
  part has its own, so the tools that show examples show the use case.

  When one key is on two request body media types, the first is kept
  (JSON first, then by name) and the others named in the notes: a
  scenario sends one body.
  """

  alias AlterneraProxy.Pipelines.ApiDefinitions.Operations

  @methods Operations.methods()
  @sections %{"path" => "path", "query" => "query", "header" => "headers", "cookie" => "cookies"}
  @section_names ~w(path query headers cookies)
  @value_fields ~w(value dataValue serializedValue externalValue)
  @text_fields ~w(summary description)
  @example_fields @value_fields ++ @text_fields
  @examples_prefix "#/components/examples/"

  @type example :: %{operation: String.t(), key: String.t(), body: map()}

  # ---- Reading them out ---------------------------------------------------------

  @doc """
  `{document, examples, notes}`: `document` without its named examples
  (see the moduledoc), the scenarios they make, sorted by operation and
  key, and a sentence for each part that could not be read or kept.
  """
  @spec extract(map()) :: {map(), [example()], [String.t()]}
  def extract(%{} = document) do
    {examples, notes} =
      document
      |> operations()
      |> Enum.map(fn {operation, item, op} ->
        {parts, part_notes} = parts(document, item, op, operation)
        {body_notes, scenarios} = scenarios(operation, parts)
        {scenarios, part_notes ++ body_notes}
      end)
      |> Enum.unzip()

    {strip(document), examples |> List.flatten() |> Enum.sort_by(&{&1.operation, &1.key}),
     List.flatten(notes)}
  end

  @doc "Whether `document` holds a named example at a position `extract/1` reads."
  @spec named_examples?(map()) :: boolean()
  def named_examples?(%{} = document), do: strip(document) != document
  def named_examples?(_document), do: false

  defp operations(document) do
    paths = map_or_empty(document["paths"])

    # A path item as `expand/2` writes back into it (`path_item/2`): inline,
    # or by `$ref` under `components.pathItems`. One that refers to another
    # path's item is that path's, read there.
    for {path, _item} <- Enum.sort(paths),
        {:ok, _where, item} <- [path_item(document, path)],
        method <- @methods,
        %{} = op <- [item[method]],
        do: {String.upcase(method) <> " " <> path, item, op}
  end

  # Each named Example Object of the operation as `{key, part}`.
  defp parts(document, item, op, operation) do
    {param_parts, param_notes} = param_parts(document, item, op, operation)
    {body_parts, body_notes} = body_parts(document, op["requestBody"], operation)
    {response_parts, response_notes} = response_parts(document, op["responses"], operation)

    {param_parts ++ body_parts ++ response_parts, param_notes ++ body_notes ++ response_notes}
  end

  defp param_parts(document, item, op, operation) do
    document
    |> parameters(item, op)
    |> Enum.flat_map(fn param ->
      case Map.fetch(@sections, param["in"]) do
        {:ok, section} ->
          for {key, example} <- named(param), do: {key, example, {:param, section, param["name"]}}

        :error ->
          []
      end
    end)
    |> resolve_all(document, operation)
  end

  defp body_parts(document, body, operation) do
    case follow(document, body) do
      %{"content" => %{} = content} ->
        content
        |> media_order()
        |> Enum.flat_map(fn {media_type, media} ->
          for {key, example} <- named(media), do: {key, example, {:body, media_type}}
        end)
        |> resolve_all(document, operation)

      _none ->
        {[], []}
    end
  end

  defp response_parts(document, %{} = responses, operation) do
    responses
    |> Enum.sort_by(fn {status, _response} -> to_string(status) end)
    |> Enum.flat_map(fn {status, response} ->
      status = to_string(status)

      case follow(document, response) do
        %{} = response ->
          content =
            for {media_type, media} <- media_order(map_or_empty(response["content"])),
                {key, example} <- named(media),
                do: {key, example, {:response, status, media_type}}

          headers =
            for {name, header} <- Enum.sort(map_or_empty(response["headers"])),
                %{} = header <- [follow(document, header)],
                {key, example} <- named(header),
                do: {key, example, {:header, status, name}}

          content ++ headers

        _other ->
          []
      end
    end)
    |> resolve_all(document, operation)
  end

  defp response_parts(_document, _responses, _operation), do: {[], []}

  defp resolve_all(parts, document, operation) do
    parts
    |> Enum.reduce({[], []}, fn {key, example, at}, {parts, notes} ->
      case follow_example(document, example) do
        %{} = example ->
          {[{key, at, Map.take(example, @example_fields ++ extensions(example))} | parts], notes}

        _unresolved ->
          {parts,
           ["#{operation} #{key}: #{where(at)} refers to an example not in the file" | notes]}
      end
    end)
    |> then(fn {parts, notes} -> {Enum.reverse(parts), Enum.reverse(notes)} end)
  end

  defp where({:param, section, name}), do: "#{section} parameter #{name}"
  defp where({:body, media_type}), do: "the request body (#{media_type})"
  defp where({:response, status, media_type}), do: "response #{status} (#{media_type})"
  defp where({:header, status, name}), do: "header #{name} of response #{status}"

  # The parameters of the path item and the operation, the operation's
  # winning by name and in, each followed when it is a `$ref`.
  defp parameters(document, item, op) do
    (List.wrap(item["parameters"]) ++ List.wrap(op["parameters"]))
    |> Enum.map(&follow(document, &1))
    |> Enum.filter(
      &match?(%{"name" => name, "in" => in_} when is_binary(name) and is_binary(in_), &1)
    )
    |> Enum.reverse()
    |> Enum.uniq_by(&{&1["name"], &1["in"]})
    |> Enum.reverse()
  end

  defp scenarios(operation, parts) do
    parts
    |> Enum.group_by(&elem(&1, 0), &Tuple.delete_at(&1, 0))
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {key, parts} ->
      {body, body_notes} = scenario(operation, key, parts)
      {%{operation: operation, key: key, body: body}, body_notes}
    end)
    |> Enum.unzip()
    |> then(fn {examples, notes} -> {List.flatten(notes), examples} end)
  end

  defp scenario(operation, key, parts) do
    params = for {{:param, section, name}, example} <- parts, do: {section, name, example}
    bodies = for {{:body, media_type}, example} <- parts, do: {media_type, example}

    response_entries =
      for {{:response, status, media_type}, example} <- parts,
          do: {status, Map.put(example, "mediaType", media_type)}

    header_values = for {{:header, status, name}, example} <- parts, do: {status, name, example}

    {body, notes} =
      case bodies do
        [] ->
          {nil, []}

        [{media_type, example} | others] ->
          {Map.put(example, "mediaType", media_type),
           for(
             {other, _example} <- others,
             do:
               "#{operation} #{key}: the request body as #{other} is left out, a scenario sends one body (#{media_type} kept)"
           )}
      end

    responses = responses(response_entries, header_values)

    texts =
      Enum.find_value(
        [body | Enum.map(responses, &Map.drop(&1, ["headers"]))] ++
          Enum.map(params, &elem(&1, 2)),
        %{},
        fn
          %{} = part -> part |> Map.take(@text_fields) |> non_empty()
          _none -> nil
        end
      )

    request =
      @section_names
      |> Map.new(fn section ->
        values =
          for {^section, name, example} <- params,
              into: %{},
              do: {name, short(drop_same(example, texts))}

        {section, values}
      end)
      |> then(fn request ->
        if body, do: Map.put(request, "body", drop_same(body, texts)), else: request
      end)

    responses = Enum.map(responses, &drop_same(&1, texts))

    {texts |> Map.put("request", request) |> Map.put("responses", responses), notes}
  end

  defp non_empty(map), do: if(map == %{}, do: nil, else: map)

  # One entry per response media type, the header values of its status on
  # each; a status with only header values gets an entry of its own.
  defp responses(entries, header_values) do
    statuses = Enum.uniq(Enum.map(entries, &elem(&1, 0)) ++ Enum.map(header_values, &elem(&1, 0)))

    statuses
    |> Enum.sort()
    |> Enum.flat_map(fn status ->
      headers =
        for {^status, name, example} <- header_values, into: %{}, do: {name, short(example)}

      entries =
        case for {^status, entry} <- entries, do: entry do
          [] -> [%{"status" => status}]
          list -> list
        end

      Enum.map(entries, fn entry ->
        entry = Map.put(entry, "status", status)
        if headers == %{}, do: entry, else: Map.put(entry, "headers", headers)
      end)
    end)
  end

  defp drop_same(part, texts) do
    Enum.reduce(@text_fields, part, fn field, part ->
      if Map.has_key?(texts, field) and Map.get(part, field) == texts[field],
        do: Map.delete(part, field),
        else: part
    end)
  end

  # A parameter's or header's Example Object as a scenario writes it: the
  # bare value when that is all it holds and it is no map.
  defp short(%{"value" => value} = example) when map_size(example) == 1 and not is_map(value),
    do: value

  defp short(example), do: example

  # ---- Taking them out ------------------------------------------------------------

  defp strip(document) do
    kept = outside_refs(document)

    document
    |> update_map("paths", &map_values(&1, fn item -> strip_item(item) end))
    |> update_map("components", &strip_components(&1, kept))
    |> keep_referred_examples()
  end

  # A component a webhook or a callback reaches keeps its examples: they
  # are not read (only `paths` operations are), so taking them out would
  # lose them.
  defp strip_components(components, kept) do
    components
    |> strip_section("parameters", kept, &strip_param/1)
    |> strip_section("requestBodies", kept, &strip_content/1)
    |> strip_section("responses", kept, &strip_response/1)
    |> strip_section("headers", kept, &strip_param/1)
    |> strip_section("pathItems", kept, &strip_item/1)
  end

  defp strip_section(components, section, kept, strip) do
    update_map(components, section, fn entries ->
      Map.new(entries, fn {name, value} ->
        if MapSet.member?(kept, {section, to_string(name)}),
          do: {name, value},
          else: {name, strip.(value)}
      end)
    end)
  end

  # Every `{section, name}` of `components` that the webhooks and callbacks
  # reach by `$ref`, through other components too.
  defp outside_refs(document) do
    components = map_or_empty(document["components"])

    callbacks =
      for item <- path_items(document),
          method <- @methods,
          %{} = op <- [item[method]],
          do: op["callbacks"]

    roots = [document["webhooks"], components["callbacks"] | callbacks]
    reach(component_refs(roots, MapSet.new()), components, MapSet.new())
  end

  defp path_items(document) do
    Map.values(map_or_empty(document["paths"])) ++
      Map.values(map_or_empty(at(document, ["components", "pathItems"])))
  end

  defp reach(found, components, seen) do
    new = MapSet.difference(found, seen)

    if MapSet.size(new) == 0 do
      seen
    else
      seen = MapSet.union(seen, new)

      more =
        Enum.reduce(new, MapSet.new(), fn {section, name}, acc ->
          component_refs(at(components, [section, name]), acc)
        end)

      reach(more, components, seen)
    end
  end

  defp component_refs(%{"$ref" => "#/components/" <> rest} = map, acc) do
    acc =
      case String.split(rest, "/", parts: 2) do
        [section, name] -> MapSet.put(acc, {section, unescape(name)})
        _other -> acc
      end

    component_refs(Map.delete(map, "$ref"), acc)
  end

  defp component_refs(%{} = map, acc),
    do: Enum.reduce(map, acc, fn {_key, value}, acc -> component_refs(value, acc) end)

  defp component_refs(list, acc) when is_list(list), do: Enum.reduce(list, acc, &component_refs/2)
  defp component_refs(_value, acc), do: acc

  defp strip_item(%{"$ref" => _ref} = item), do: item

  defp strip_item(%{} = item) do
    item = update_list(item, "parameters", &strip_param/1)

    Enum.reduce(@methods, item, fn method, item ->
      case item do
        %{^method => %{} = op} -> Map.put(item, method, strip_op(op))
        _other -> item
      end
    end)
  end

  defp strip_item(item), do: item

  defp strip_op(op) do
    op
    |> update_list("parameters", &strip_param/1)
    |> update_map("requestBody", &strip_content/1)
    |> update_map("responses", &map_values(&1, fn response -> strip_response(response) end))
  end

  defp strip_param(%{"$ref" => _ref} = param), do: param
  defp strip_param(%{} = param), do: Map.delete(param, "examples")
  defp strip_param(param), do: param

  defp strip_content(%{"$ref" => _ref} = body), do: body

  defp strip_content(%{} = body),
    do: update_map(body, "content", &map_values(&1, fn media -> strip_param(media) end))

  defp strip_content(body), do: body

  defp strip_response(%{"$ref" => _ref} = response), do: response

  defp strip_response(%{} = response) do
    response
    |> strip_content()
    |> update_map("headers", &map_values(&1, fn header -> strip_param(header) end))
  end

  defp strip_response(response), do: response

  # `components.examples` keeps what something left in the document still
  # refers to (a callback, a webhook); it goes when nothing is left.
  defp keep_referred_examples(
         %{"components" => %{"examples" => %{} = examples} = components} = document
       ) do
    referred =
      document |> Map.put("components", Map.delete(components, "examples")) |> example_refs()

    kept = Map.take(examples, MapSet.to_list(referred))

    components =
      if kept == %{},
        do: Map.delete(components, "examples"),
        else: Map.put(components, "examples", kept)

    if components == %{},
      do: Map.delete(document, "components"),
      else: Map.put(document, "components", components)
  end

  defp keep_referred_examples(document), do: document

  defp example_refs(value, acc \\ MapSet.new())

  defp example_refs(%{"$ref" => @examples_prefix <> name} = map, acc),
    do: map |> Map.delete("$ref") |> example_refs(MapSet.put(acc, unescape(name)))

  defp example_refs(%{} = map, acc),
    do: Enum.reduce(map, acc, fn {_key, value}, acc -> example_refs(value, acc) end)

  defp example_refs(list, acc) when is_list(list), do: Enum.reduce(list, acc, &example_refs/2)
  defp example_refs(_value, acc), do: acc

  # ---- Writing them back ------------------------------------------------------------

  @doc """
  `{document, missing}`: `document` with each of `examples` written as
  Example Objects under its key (see the moduledoc), inline. A parameter
  the operation has only by `$ref` or from its path item, a request body
  or a response by `$ref`, and a header by `$ref`, is copied into the
  operation to carry the example (OpenAPI has no per-operation example on
  a shared component). `missing` is `[{example, [what]}]` for every
  example whose operation, or a part of it, the document no longer has;
  such an example is left out whole (detached).
  """
  @spec expand(map(), [example()]) :: {map(), [{example(), [String.t()]}]}
  def expand(%{} = document, examples) do
    Enum.reduce(examples, {document, []}, fn example, {document, missing} ->
      case put_example(document, example) do
        {document, []} -> {document, missing}
        # Detached: left out whole, not half written.
        {_partial, what} -> {document, missing ++ [{example, what}]}
      end
    end)
  end

  @typedoc """
  The order of the keys of one `examples` map: `%{"path" => path, "keys" =>
  keys}`, `path` the map's place in the document from the top (a key, or a
  list index as an integer). Plain data, as a step's settings carry it.
  """
  @type order :: [%{String.t() => [String.t() | non_neg_integer()]}]

  @doc """
  The order to write the named examples of `document` in (`expand/2`'s,
  with the same `examples`): for each `examples` map of an operation that
  holds two or more of the operation's keys, where it is and those keys in
  the order `examples` lists them (`ApiExamples.stored/2` lists an
  operation's by position, then key). A map is plain, so `expand/2`'s
  document has no order of its own; a writer takes it from here
  (`in_order/2`, `SourceText.put_examples/4`).

  Only what `expand/2` writes is read: an operation's own parameters,
  request body media types, responses' media types and headers, inline
  (`expand/2` copies a shared one into the operation). An operation's
  order is its own: the same keys under another operation follow that
  operation's examples. A path item two paths share by `$ref` takes the
  order of the last path that has one.
  """
  @spec order(map(), [example()]) :: order()
  def order(%{} = document, examples) do
    by_operation = Enum.group_by(examples, & &1.operation, & &1.key)

    for {path, _item} <- Enum.sort(map_or_empty(document["paths"])),
        {:ok, where, item} <- [path_item(document, path)],
        method <- @methods,
        %{} = op <- [item[method]],
        keys = Map.get(by_operation, String.upcase(method) <> " " <> path),
        keys != nil,
        {at, %{} = named} <- examples_maps(op),
        present = Enum.filter(keys, &Map.has_key?(named, &1)),
        match?([_one, _two | _more], present),
        do: %{"path" => item_path(where) ++ [method | at], "keys" => present}
  end

  defp item_path({:path, path}), do: ["paths", path]
  defp item_path({:component, name}), do: ["components", "pathItems", name]

  # Each `examples` value of the operation at a place `expand/2` writes,
  # with its path under the operation.
  defp examples_maps(op) do
    params =
      for {%{"examples" => named}, index} <- Enum.with_index(List.wrap(op["parameters"])),
          do: {["parameters", index, "examples"], named}

    body =
      for {media_type, %{"examples" => named}} <- map_or_empty(at(op, ["requestBody", "content"])),
          do: {["requestBody", "content", media_type, "examples"], named}

    responses =
      for {status, %{} = response} <- map_or_empty(op["responses"]),
          {section, name, named} <- response_examples(response),
          do: {["responses", status, section, name, "examples"], named}

    params ++ body ++ responses
  end

  defp response_examples(response) do
    for section <- ~w(content headers),
        {name, %{"examples" => named}} <- map_or_empty(response[section]),
        do: {section, name, named}
  end

  @doc """
  `document` with the map at each path of `order` (`order/2`) as a
  `Jason.OrderedObject`, its keys as `keyed/2` puts them: what a writer
  that keeps such an object's order (`Jason`, `YamlSource.write/1`) is
  given (`SourceText.put_examples/4`, and a Serve API step through
  `StepSettings.document/3`). It reads back as `document`; it is for
  writing only, as nothing else expects the struct in a document. A path
  that names no map is passed over.
  """
  @spec in_order(map(), order()) :: map()
  def in_order(%{} = document, order) do
    Enum.reduce(order, document, fn %{"path" => path, "keys" => keys}, document ->
      update_at(document, path, &keyed(&1, keys))
    end)
  end

  @doc """
  `map` as a `Jason.OrderedObject`: the keys `keys` names that it has
  first, in that order, then its others alphabetically.
  """
  @spec keyed(map(), [String.t()]) :: Jason.OrderedObject.t()
  def keyed(%{} = map, keys) do
    first = for key <- keys, is_map_key(map, key), do: {key, Map.fetch!(map, key)}
    Jason.OrderedObject.new(first ++ Enum.sort(Map.drop(map, keys)))
  end

  defp update_at(%{} = map, [], fun) when not is_struct(map), do: fun.(map)

  defp update_at(%{} = map, [key | rest], fun) when not is_struct(map) do
    case map do
      %{^key => value} -> Map.put(map, key, update_at(value, rest, fun))
      _missing -> map
    end
  end

  defp update_at(list, [index | rest], fun) when is_list(list) and is_integer(index),
    do: List.update_at(list, index, &update_at(&1, rest, fun))

  defp update_at(value, _path, _fun), do: value

  @example_object_fields ~w(summary description value dataValue serializedValue externalValue)

  @doc """
  Whether `map` is an Example Object (it has one of its fields: `summary`,
  `description`, `value`, `dataValue`, `serializedValue`,
  `externalValue`), rather than an object value written short.
  """
  @spec example_object?(map()) :: boolean()
  def example_object?(map) when is_map(map),
    do: Enum.any?(@example_object_fields, &Map.has_key?(map, &1))

  @doc """
  The operation `operation` (`GET /orders/{id}`) of `document`: `{:ok,
  %{op:, parameters:, request_body:}}`, its parameters the path item's and
  its own (its own winning by name and `in`) and its request body, each
  followed when it is a `$ref`; `:error` when the document has no such
  operation.
  """
  @spec operation(map(), String.t()) ::
          {:ok, %{op: map(), parameters: [map()], request_body: map() | nil}} | :error
  def operation(%{} = document, operation) when is_binary(operation) do
    with [method, path] <- String.split(operation, " ", parts: 2),
         {:ok, _where, item} <- path_item(document, path),
         %{} = op <- item[String.downcase(method)] do
      body =
        case follow(document, op["requestBody"]) do
          %{} = body -> body
          _none -> nil
        end

      {:ok, %{op: op, parameters: parameters(document, item, op), request_body: body}}
    else
      _missing -> :error
    end
  end

  def operation(_document, _operation), do: :error

  @doc """
  What of `example` (`operation`, `body`) `document` does not have: the
  operation, a parameter, a request body media type, a response status or
  media type, a response header. `[]` when it has it all.
  """
  @spec missing(map(), %{operation: String.t(), body: map()}) :: [String.t()]
  def missing(document, example) do
    {_document, what} = put_example(document, Map.put_new(example, :key, "check"))
    what
  end

  defp put_example(document, %{operation: operation, key: key, body: body}) do
    with [method, path] <- String.split(operation, " ", parts: 2),
         method = String.downcase(method),
         {:ok, item_key, item} <- path_item(document, path),
         %{} = op <- item[method] do
      texts = Map.take(body, @text_fields)
      request = map_or_empty(body["request"])
      {op, what} = put_params(document, item, op, key, request)
      {op, body_what} = put_body(document, op, key, request["body"], texts)

      {op, response_what} =
        put_responses(document, op, key, List.wrap(body["responses"]), texts)

      item = Map.put(item, method, op)
      document = put_path_item(document, item_key, item)
      {document, what ++ body_what ++ response_what}
    else
      _missing -> {document, ["operation #{operation}"]}
    end
  end

  # The path item under `path`, followed into `components.pathItems` when
  # it is a `$ref` there: `{:ok, where, item}`.
  defp path_item(document, path) do
    case at(document, ["paths", path]) do
      %{"$ref" => "#/components/pathItems/" <> name} ->
        name = unescape(name)

        case at(document, ["components", "pathItems", name]) do
          %{} = item -> {:ok, {:component, name}, item}
          _missing -> :error
        end

      %{} = item ->
        {:ok, {:path, path}, item}

      _missing ->
        :error
    end
  end

  defp put_path_item(document, {:path, path}, item),
    do: put_in(document, ["paths", path], item)

  defp put_path_item(document, {:component, name}, item),
    do: put_in(document, ["components", "pathItems", name], item)

  defp put_params(document, item, op, key, request) do
    for {section, in_} <- [
          {"path", "path"},
          {"query", "query"},
          {"headers", "header"},
          {"cookies", "cookie"}
        ],
        {name, value} <- Enum.sort(map_or_empty(request[section])),
        reduce: {op, []} do
      {op, what} ->
        case put_param(document, item, op, {name, in_}, key, long(value)) do
          {:ok, op} -> {op, what}
          :error -> {op, what ++ ["#{section} parameter #{name}"]}
        end
    end
  end

  defp put_param(document, item, op, {name, in_}, key, example) do
    params = List.wrap(op["parameters"])
    matches? = &match?(%{"name" => ^name, "in" => ^in_}, follow(document, &1))

    case Enum.find_index(params, matches?) do
      nil ->
        # From the path item: an operation-level parameter of the same
        # name and in overrides it, the example on the copy.
        case Enum.find(List.wrap(item["parameters"]), matches?) do
          nil ->
            :error

          shared ->
            param = with_example(follow(document, shared), key, example)
            {:ok, Map.put(op, "parameters", params ++ [param])}
        end

      index ->
        param = with_example(follow(document, Enum.at(params, index)), key, example)
        {:ok, Map.put(op, "parameters", List.replace_at(params, index, param))}
    end
  end

  defp put_body(_document, op, _key, nil, _texts), do: {op, []}

  defp put_body(document, op, key, %{} = body, texts) do
    media_type = body["mediaType"]

    case follow(document, op["requestBody"]) do
      %{"content" => %{^media_type => %{} = media}} = request_body ->
        example = body |> Map.delete("mediaType") |> with_texts(texts)
        content = Map.put(request_body["content"], media_type, with_example(media, key, example))
        {Map.put(op, "requestBody", Map.put(request_body, "content", content)), []}

      _missing ->
        {op, ["the request body as #{media_type}"]}
    end
  end

  defp put_body(_document, op, _key, _body, _texts), do: {op, ["the request body"]}

  defp put_responses(document, op, key, responses, texts) do
    Enum.reduce(responses, {op, []}, fn entry, {op, what} ->
      case put_response(document, op, key, entry, texts) do
        {:ok, op} -> {op, what}
        {:error, more} -> {op, what ++ more}
      end
    end)
  end

  defp put_response(document, op, key, %{"status" => status} = entry, texts) do
    status = to_string(status)

    case response_at(document, op, status) do
      {:ok, status_key, response} ->
        {response, content_what} = put_response_content(response, key, entry, texts)
        {response, header_what} = put_response_headers(document, response, key, entry)
        op = Map.put(op, "responses", Map.put(op["responses"], status_key, response))

        case content_what ++ header_what do
          [] -> {:ok, op}
          what -> {:error, Enum.map(what, &"#{&1} of response #{status}")}
        end

      :error ->
        {:error, ["response #{status}"]}
    end
  end

  defp put_response(_document, _op, _key, _entry, _texts), do: {:error, ["a response"]}

  # The response for `status` and the key the document has it under (YAML
  # may read `200:` as an integer), followed when it is a `$ref`.
  defp response_at(document, op, status) do
    with {status_key, response} <-
           Enum.find(map_or_empty(op["responses"]), fn {key, _} -> to_string(key) == status end),
         %{} = response <- follow(document, response) do
      {:ok, status_key, response}
    else
      _missing -> :error
    end
  end

  defp put_response_content(response, key, %{"mediaType" => media_type} = entry, texts)
       when is_binary(media_type) do
    case response do
      %{"content" => %{^media_type => %{} = media} = content} ->
        example = entry |> Map.drop(["status", "mediaType", "headers"]) |> with_texts(texts)

        {Map.put(
           response,
           "content",
           Map.put(content, media_type, with_example(media, key, example))
         ), []}

      _missing ->
        {response, ["#{media_type}"]}
    end
  end

  defp put_response_content(response, _key, _entry, _texts), do: {response, []}

  defp put_response_headers(document, response, key, entry) do
    for {name, value} <- Enum.sort(map_or_empty(entry["headers"])), reduce: {response, []} do
      {response, what} ->
        case follow(document, at(response, ["headers", name])) do
          %{} = header ->
            headers = Map.put(response["headers"], name, with_example(header, key, long(value)))
            {Map.put(response, "headers", headers), what}

          _missing ->
            {response, what ++ ["header #{name}"]}
        end
    end
  end

  defp with_example(object, key, example),
    do: Map.put(object, "examples", Map.put(map_or_empty(object["examples"]), key, example))

  defp with_texts(example, texts), do: Map.merge(texts, example)

  defp long(%{} = example), do: example
  defp long(value), do: %{"value" => value}

  # ---- The save check -----------------------------------------------------------------

  @doc """
  The save check of a scenario's body: `:ok` or `{:error, messages}`.
  The shape in the moduledoc, each Example Object with at most one value
  field (`serializedValue` may go with `dataValue`, as OpenAPI 3.2 has
  it), no `$ref` in an Example Object (a scenario holds its values), and
  keys OpenAPI does not define only as `x-` extensions.
  """
  @spec check_body(term()) :: :ok | {:error, [String.t()]}
  def check_body(%{} = body) do
    errors =
      unknown(body, ~w(summary description request responses), "the example") ++
        texts(body, "the example") ++
        request_errors(body["request"]) ++
        responses_errors(body["responses"])

    if errors == [], do: :ok, else: {:error, errors}
  end

  def check_body(_body), do: {:error, ["the example must be a map"]}

  defp request_errors(nil), do: []

  defp request_errors(%{} = request) do
    unknown(request, @section_names ++ ["body"], "request") ++
      Enum.flat_map(@section_names, fn section ->
        case request[section] do
          nil ->
            []

          %{} = values ->
            Enum.flat_map(values, fn {name, value} ->
              value_errors(value, "#{section} #{name}")
            end)

          _other ->
            ["request.#{section} must be a map of names to values"]
        end
      end) ++ body_errors(request["body"])
  end

  defp request_errors(_request), do: ["request must be a map"]

  defp body_errors(nil), do: []

  defp body_errors(%{} = body) do
    unknown(body, ["mediaType" | @example_fields], "request.body") ++
      media_type_errors(body["mediaType"], "request.body", true) ++
      example_errors(body, "request.body")
  end

  defp body_errors(_body), do: ["request.body must be a map"]

  defp responses_errors(nil), do: []

  defp responses_errors(list) when is_list(list) do
    list
    |> Enum.with_index(1)
    |> Enum.flat_map(fn
      {%{} = entry, n} ->
        at = "responses[#{n}]"

        unknown(entry, ["status", "mediaType", "headers" | @example_fields], at) ++
          status_errors(entry["status"], at) ++
          media_type_errors(entry["mediaType"], at, false) ++
          example_errors(entry, at) ++
          headers_errors(entry["headers"], at)

      {_other, n} ->
        ["responses[#{n}] must be a map"]
    end)
  end

  defp responses_errors(_other), do: ["responses must be a list"]

  defp headers_errors(nil, _at), do: []

  defp headers_errors(%{} = headers, at),
    do:
      Enum.flat_map(headers, fn {name, value} -> value_errors(value, "#{at} header #{name}") end)

  defp headers_errors(_other, at), do: ["#{at}.headers must be a map of names to values"]

  defp status_errors(status, at) when is_binary(status) or is_integer(status) do
    if Regex.match?(~r/\A([1-5]([0-9]{2}|XX)|default)\z/, to_string(status)),
      do: [],
      else: ["#{at}.status must be a status such as 200, 4XX or default"]
  end

  defp status_errors(_status, at), do: ["#{at} needs a status"]

  defp media_type_errors(media_type, _at, _required?)
       when is_binary(media_type) and media_type != "",
       do: []

  defp media_type_errors(nil, _at, false), do: []
  defp media_type_errors(_media_type, at, _required?), do: ["#{at} needs a mediaType"]

  defp value_errors(%{} = example, at),
    do: unknown(example, @example_fields, at) ++ example_errors(example, at)

  defp value_errors(_value, _at), do: []

  defp example_errors(example, at) do
    given = Enum.filter(@value_fields, &Map.has_key?(example, &1))

    count =
      case given do
        [] -> []
        [_one] -> []
        two when two == ["dataValue", "serializedValue"] -> []
        more -> ["#{at} has #{Enum.join(more, " and ")}: give one"]
      end

    refs = if Map.has_key?(example, "$ref"), do: ["#{at} is a $ref: write the value in"], else: []

    external =
      case example["externalValue"] do
        nil -> []
        url when is_binary(url) -> []
        _other -> ["#{at}.externalValue must be a URL"]
      end

    count ++ refs ++ external ++ texts(example, at)
  end

  defp texts(map, at) do
    for field <- @text_fields,
        Map.has_key?(map, field),
        not is_binary(map[field]),
        do: "#{at}.#{field} must be text"
  end

  defp unknown(map, known, at) do
    for key <- Map.keys(map),
        key not in known,
        key != "$ref",
        not String.starts_with?(to_string(key), "x-"),
        do: "#{at} has #{key}, which an example does not take"
  end

  # ---- Helpers --------------------------------------------------------------------------

  defp named(%{"examples" => %{} = examples}), do: Enum.sort(examples)
  defp named(_object), do: []

  # An Example Object, or a `$ref` to one under `components.examples`,
  # followed through a chain of them; nil for one that names nothing or
  # leaves the document.
  defp follow_example(document, %{"$ref" => @examples_prefix <> _name} = ref) do
    case follow(document, ref) do
      %{"$ref" => _elsewhere} -> nil
      %{} = example -> example
      _missing -> nil
    end
  end

  defp follow_example(_document, %{"$ref" => _elsewhere}), do: nil
  defp follow_example(_document, %{} = example), do: example
  defp follow_example(_document, _other), do: nil

  # A local `$ref` followed to what it names, through a chain of them (a
  # component that is itself a `$ref`) up to `@max_ref_hops`; nil for one
  # that names nothing, or a chain that goes round.
  @max_ref_hops 16

  defp follow(document, value, hops \\ 0)

  defp follow(_document, %{"$ref" => "#/" <> _pointer}, hops) when hops >= @max_ref_hops,
    do: nil

  defp follow(document, %{"$ref" => "#/" <> pointer}, hops) do
    keys = pointer |> String.split("/") |> Enum.map(&unescape/1)

    case at(document, keys) do
      %{} = target -> follow(document, target, hops + 1)
      _missing -> nil
    end
  end

  defp follow(_document, value, _hops), do: value

  # `value` at `keys`, a JSON pointer's segments: a map by key, a list by
  # an index written as digits; nil where the path names nothing (a scalar
  # on the way, a key a list does not have), never a raise.
  defp at(value, []), do: value

  defp at(%{} = map, [key | rest]) do
    case Map.fetch(map, key) do
      {:ok, value} -> at(value, rest)
      :error -> nil
    end
  end

  defp at(list, [index | rest]) when is_list(list) and is_binary(index) do
    case Integer.parse(index) do
      {i, ""} when i >= 0 -> list |> Enum.at(i) |> at(rest)
      _other -> nil
    end
  end

  defp at(_value, _keys), do: nil

  # A `$ref` is a URI fragment: percent-decoded first (`%7Bid%7D`), then
  # the JSON pointer's `~1` and `~0` (RFC 6901, section 6). A segment with
  # a malformed escape (`%zz`) is taken as written: it then names nothing.
  defp unescape(segment),
    do: segment |> percent_decode() |> String.replace("~1", "/") |> String.replace("~0", "~")

  defp percent_decode(segment) do
    URI.decode(segment)
  rescue
    ArgumentError -> segment
  end

  defp extensions(map), do: Enum.filter(Map.keys(map), &String.starts_with?(to_string(&1), "x-"))

  # JSON media types first, then by name.
  defp media_order(content),
    do:
      content
      |> Enum.filter(&match?({_, %{}}, &1))
      |> Enum.sort_by(fn {type, _} -> {not json_media_type?(type), type} end)

  @doc """
  Whether `media_type` is JSON: `application/json` or a `+json` type, its
  parameters and case aside.
  """
  @spec json_media_type?(term()) :: boolean()
  def json_media_type?(media_type) when is_binary(media_type) do
    base = media_type |> String.split(";") |> hd() |> String.trim() |> String.downcase()
    base == "application/json" or String.ends_with?(base, "+json")
  end

  def json_media_type?(_media_type), do: false

  defp map_or_empty(%{} = map), do: map
  defp map_or_empty(_other), do: %{}

  defp map_values(%{} = map, fun), do: Map.new(map, fn {key, value} -> {key, fun.(value)} end)
  defp map_values(other, _fun), do: other

  defp update_map(map, key, fun) do
    case map do
      %{^key => %{} = value} -> Map.put(map, key, fun.(value))
      _other -> map
    end
  end

  defp update_list(map, key, fun) do
    case map do
      %{^key => list} when is_list(list) -> Map.put(map, key, Enum.map(list, fun))
      _other -> map
    end
  end
end
