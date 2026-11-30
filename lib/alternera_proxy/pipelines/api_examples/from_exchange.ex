defmodule AlterneraProxy.Pipelines.ApiExamples.FromExchange do
  @moduledoc """
  **Save as example**: a scenario (`ApiDefinitions.Examples`) written from
  one request and its response, for a new example's tab to open filled in.

  The operation is found as the drift report's traffic check finds one
  (`TrafficDrift.find/2`): the path less the definition's base path,
  against each operation's path template, the template with fewest
  parameters first, then the method (`HEAD` falling back to `GET`). A
  request under none, or outside the base path, is refused with the reason.

  What is taken is what the operation declares: its path, query and header
  parameters, its request body, and for the response its status, its
  content type, its body and the response headers it declares. A body is
  taken only under a media type the operation lists for it (the request
  body's, or the content of the response that describes the status), and
  the status is written as the document keys that response: the status,
  its range (`4XX`) or `default`, as the save's check matches them
  (`ApiDefinitions.Examples.missing/2`). A parameter's or header's value is
  read from its text as its schema and style say (`ParameterRead`): an
  integer path id is `2`, not `"2"`, and a `deepObject` or exploded
  `form` object is gathered from its pairs, which are then not listed as
  undeclared. Anything else of the request is listed, not kept. An
  example is plain text that Serve API may publish, so:

    * the caller hands the exchange in as the viewer may read it (masked
      within their access); a masked value (`DataMasker.mask_value/0`, a
      `MaskToken`, a redacted `[REDACTED]`) is **left out**, never written
      as a stand-in, and listed;
    * `Authorization`, `Proxy-Authorization`, `Cookie`, `Set-Cookie` and
      the names the caller passes as masked headers (the tenant's) are
      never taken, declared or not, so no cookie parameter is; each one the
      request carried is listed.

  A JSON body (by its content type) is written as its value, its masked
  members left out by place; a text body as text; any other body is left
  out. The summary names where it came from, for the author to rewrite.
  Pure.
  """

  alias AlterneraProxy.DataMasker
  alias AlterneraProxy.MaskToken
  alias AlterneraProxy.Matching.PathTemplate
  alias AlterneraProxy.Pipelines.ApiDefinitions.BasePath
  alias AlterneraProxy.Pipelines.ApiDefinitions.ExampleFit
  alias AlterneraProxy.Pipelines.ApiDefinitions.Examples
  alias AlterneraProxy.Pipelines.ApiDefinitions.ParameterRead
  alias AlterneraProxy.Pipelines.ApiDefinitions.TrafficDrift

  @never_taken ~w(authorization proxy-authorization cookie set-cookie)

  @typedoc """
  The request and its response as the viewer may read them: headers as
  `{name, value}` pairs, `path` without the query, `query` as `{name,
  value}` pairs, bodies as stored (inflated), `response` nil for none.
  """
  @type exchange :: %{
          method: String.t(),
          path: String.t(),
          query: [{String.t(), String.t()}],
          headers: [{String.t(), String.t()}],
          body: binary() | nil,
          response:
            %{status: integer(), headers: [{String.t(), String.t()}], body: binary() | nil}
            | nil
        }

  @type scenario :: %{operation: String.t(), body: map(), left_out: [String.t()]}

  @doc """
  The scenario of `exchange` under `compiled` (`Compile.compile/2`'s map),
  never taking a header named in `masked_headers` (any case).
  """
  @spec scenario(map(), exchange(), [String.t()]) :: {:ok, scenario()} | {:error, String.t()}
  def scenario(compiled, exchange, masked_headers \\ []) do
    never = MapSet.new(@never_taken ++ Enum.map(masked_headers, &String.downcase/1))
    method = String.upcase(exchange.method)

    with {:ok, path} <- under_base(compiled["base_path"], exchange.path),
         {:ok, op} <- operation(compiled["operations"], method, path) do
      {request, request_left} = request(op, path, exchange, never)
      {responses, response_left} = responses(op, exchange.response, never)

      body =
        %{"summary" => summary(method, exchange.path, exchange.response), "request" => request}
        |> put_unless_empty("responses", responses)

      {:ok,
       %{
         operation: op["method"] <> " " <> op["path"],
         body: body,
         left_out: request_left ++ response_left
       }}
    end
  end

  defp under_base(base, path) do
    case BasePath.strip(base, path) do
      {:ok, path} -> {:ok, path}
      :outside -> {:error, "#{path} is outside the definition's base path #{base}"}
    end
  end

  defp operation(operations, method, path) do
    case TrafficDrift.find(List.wrap(operations), %{method: method, path: path}) do
      %{} = op -> {:ok, op}
      nil -> {:error, "#{method} #{path} is no operation of the definition"}
    end
  end

  defp summary(method, path, %{status: status}), do: "Recorded #{method} #{path} (#{status})"
  defp summary(method, path, _response), do: "Recorded #{method} #{path}"

  # ---- Request ---------------------------------------------------------------

  defp request(op, path, exchange, never) do
    parameters = for %{"name" => name} = p <- List.wrap(op["parameters"]), is_binary(name), do: p
    declared = &Enum.filter(parameters, fn p -> p["in"] == &1 end)

    path_values =
      case PathTemplate.match(trim(path), op["path"]) do
        {:ok, values} -> values
        :no_match -> %{}
      end

    {path_section, path_left} =
      section(declared.("path"), "path parameter", fn p ->
        texts(decoded(path_values[p["name"]]), p)
      end)

    {query_section, query_left} =
      section(declared.("query"), "query parameter", &query_value(exchange.query, &1))

    {header_section, header_left} =
      declared.("header")
      |> Enum.reject(&MapSet.member?(never, String.downcase(&1["name"])))
      |> section("header", fn p -> texts(header(exchange.headers, p["name"]), p) end)

    {body, body_left} = request_body(op["request_body"], exchange)

    request =
      %{}
      |> put_unless_empty("path", path_section)
      |> put_unless_empty("query", query_section)
      |> put_unless_empty("headers", header_section)
      |> put_unless_empty("body", body)

    left =
      path_left ++
        query_left ++
        header_left ++
        never_taken(exchange.headers, never) ++
        undeclared_query(exchange.query, declared.("query")) ++ body_left

    {request, left}
  end

  # Each declared parameter the request gives a value, read as its schema
  # and style say (`ParameterRead`): kept, or listed when a text it was
  # read from is masked.
  defp section(parameters, word, value_of) do
    Enum.reduce(parameters, {%{}, []}, fn p, {kept, left} ->
      case value_of.(p) do
        nil -> {kept, left}
        {texts, value} -> keep(kept, left, p["name"], texts, value, "#{word} #{p["name"]}")
      end
    end)
  end

  defp keep(kept, left, name, texts, value, label) do
    if masked?(texts),
      do: {kept, left ++ ["#{label} (masked)"]},
      else: {Map.put(kept, name, value), left}
  end

  defp texts(nil, _parameter), do: nil
  defp texts(text, parameter), do: {[text], ParameterRead.read(parameter, [text])}

  # A query parameter's texts and value: those sent under its name, or an
  # object spread over several names, its pairs.
  defp query_value(query, parameter) do
    if ParameterRead.spread?(parameter) do
      case ParameterRead.spread_pairs(parameter, query) do
        [] ->
          nil

        pairs ->
          {Enum.map(pairs, &elem(&1, 2)),
           ParameterRead.read(parameter, {:pairs, Enum.map(pairs, &{elem(&1, 1), elem(&1, 2)})})}
      end
    else
      name = parameter["name"]

      case for({^name, value} <- query, do: value) do
        [] -> nil
        texts -> {texts, ParameterRead.read(parameter, texts)}
      end
    end
  end

  defp header(headers, name) do
    down = String.downcase(name)

    Enum.find_value(headers, fn {given, value} -> if String.downcase(given) == down, do: value end)
  end

  # What the request had that is never taken, declared or not: its
  # credentials, its cookies (so no cookie parameter) and the tenant's
  # masked headers, each named once.
  defp never_taken(headers, never) do
    for {name, _value} <- headers,
        MapSet.member?(never, String.downcase(name)),
        uniq: true,
        do: "header #{name} (never taken)"
  end

  # The query's names no declared parameter takes: not its own name, nor
  # one of the pairs of an object spread over several.
  defp undeclared_query(query, declared) do
    names = MapSet.new(declared, & &1["name"])

    spread =
      for p <- declared,
          ParameterRead.spread?(p),
          {key, _property, _text} <- ParameterRead.spread_pairs(p, query),
          into: MapSet.new(),
          do: key

    for name <- query |> Enum.map(&elem(&1, 0)) |> Enum.uniq(),
        not MapSet.member?(names, name),
        not MapSet.member?(spread, name),
        do: "query parameter #{name} (the operation does not declare it)"
  end

  defp request_body(%{"content" => %{} = content}, %{body: body} = exchange)
       when is_binary(body) and body != "" do
    media_type = content_type(exchange.headers)

    listed = Enum.find(Map.keys(content), &(base(&1) == media_type))

    case listed && value(media_type, body, "the request body") do
      nil when is_nil(media_type) ->
        {nil, ["the request body (the request names no content type)"]}

      nil ->
        {nil, ["the request body (the operation takes none as #{media_type})"]}

      {:ok, value, left} ->
        {%{"mediaType" => listed} |> Map.merge(example_value(value)), left}

      {:left_out, why} ->
        {nil, ["the request body (#{why})"]}
    end
  end

  defp request_body(_request_body, %{body: body}) when is_binary(body) and body != "",
    do: {nil, ["the request body (the operation takes none)"]}

  defp request_body(_request_body, _exchange), do: {nil, []}

  # ---- Response --------------------------------------------------------------

  defp responses(_op, nil, _never), do: {[], []}

  defp responses(op, response, never) do
    status = to_string(response.status)
    responses = op["responses"] || %{}
    described = ExampleFit.response_for(responses, status) || %{}
    media_type = content_type(response.headers)
    listed = Enum.find(Map.keys(described["content"] || %{}), &(base(&1) == media_type))

    {body, body_left} = response_body(listed, media_type, status, response.body)
    {headers, headers_left} = response_headers(described, response.headers, never)

    entry =
      %{"status" => status_key(responses, status), "mediaType" => if(body != %{}, do: listed)}
      |> Map.merge(body)
      |> put_unless_empty("headers", headers)
      |> drop_nil()

    {[entry], body_left ++ headers_left}
  end

  # The status as the document keys the response that describes it: the
  # status itself, its range (`4XX`, as written) or `default`; the status
  # when none describes it.
  defp status_key(responses, status) do
    range = String.slice(status, 0, 1) <> "XX"

    Enum.find([status, range, String.downcase(range), "default"], status, fn key ->
      Map.has_key?(responses, key)
    end)
  end

  defp response_body(_listed, _media_type, _status, body) when body in [nil, ""], do: {%{}, []}

  defp response_body(nil, nil, _status, _body),
    do: {%{}, ["the response body (the response names no content type)"]}

  defp response_body(nil, media_type, status, _body),
    do: {%{}, ["the response body (response #{status} has no content as #{media_type})"]}

  defp response_body(_listed, media_type, _status, body) do
    case value(media_type, body, "the response body") do
      {:ok, value, left} -> {example_value(value), left}
      {:left_out, why} -> {%{}, ["the response body (#{why})"]}
    end
  end

  # The response headers the status declares, read by their schemas
  # (`simple`, as a header is written), kept or listed when masked.
  defp response_headers(described, headers, never) do
    for(
      %{"name" => name} = declared <- List.wrap(described["headers"]),
      is_binary(name),
      do: declared
    )
    |> Enum.reject(&MapSet.member?(never, String.downcase(&1["name"])))
    |> Enum.reduce({%{}, []}, fn %{"name" => name} = declared, {kept, left} ->
      case header(headers, name) do
        nil ->
          {kept, left}

        text ->
          value = ParameterRead.read(Map.put(declared, "style", "simple"), [text])
          keep(kept, left, name, [text], value, "response header #{name}")
      end
    end)
  end

  # ---- Values ----------------------------------------------------------------

  # A body as the example's value: JSON by its type (masked members left
  # out by place), text as it is, anything else not at all.
  defp value(media_type, body, label) do
    cond do
      Examples.json_media_type?(media_type) ->
        case Jason.decode(body) do
          {:ok, decoded} ->
            {value, places} = unmasked(decoded, "$")
            {:ok, value, Enum.map(places, &"#{label} at #{&1} (masked)")}

          {:error, _reason} ->
            {:left_out, "not valid JSON under #{media_type}"}
        end

      not String.valid?(body) ->
        {:left_out, "not text"}

      masked_text?(body) ->
        {:left_out, "masked"}

      true ->
        {:ok, body, []}
    end
  end

  defp example_value(value), do: %{"value" => value}

  # `value` with its masked members and items taken out, and their places.
  defp unmasked(%{} = map, at) do
    Enum.reduce(Enum.sort(map), {%{}, []}, fn {key, value}, {kept, places} ->
      place = "#{at}.#{key}"

      if masked_text?(value) do
        {kept, places ++ [place]}
      else
        {value, inner} = unmasked(value, place)
        {Map.put(kept, key, value), places ++ inner}
      end
    end)
  end

  defp unmasked(list, at) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.reduce({[], []}, fn {value, index}, {kept, places} ->
      place = "#{at}[#{index}]"

      if masked_text?(value) do
        {kept, places ++ [place]}
      else
        {value, inner} = unmasked(value, place)
        {kept ++ [value], places ++ inner}
      end
    end)
  end

  defp unmasked(value, _at), do: {value, []}

  # The texts a value was read from.
  defp masked?(texts), do: Enum.any?(texts, &masked_text?/1)

  defp masked_text?(value) when is_binary(value),
    do:
      value == DataMasker.mask_value() or value == "[REDACTED]" or
        MaskToken.token?(value)

  defp masked_text?(_value), do: false

  # ---- Shared ----------------------------------------------------------------

  defp content_type(headers), do: base(header(headers, "content-type"))

  defp base(type) when is_binary(type) do
    case type |> String.split(";") |> hd() |> String.trim() |> String.downcase() do
      "" -> nil
      base -> base
    end
  end

  defp base(_type), do: nil

  defp decoded(nil), do: nil

  defp decoded(text) do
    URI.decode(text)
  rescue
    # A malformed escape: the segment as it came.
    ArgumentError -> text
  end

  defp trim("/"), do: "/"
  defp trim(path), do: String.trim_trailing(path, "/")

  defp put_unless_empty(map, _key, empty) when empty in [nil, [], %{}], do: map
  defp put_unless_empty(map, key, value), do: Map.put(map, key, value)

  defp drop_nil(map), do: map |> Enum.reject(fn {_key, value} -> is_nil(value) end) |> Map.new()
end
