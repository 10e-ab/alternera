defmodule AlterneraProxy.Pipelines.ApiDefinitions.ExampleRequest do
  @moduledoc """
  The request an example (`Pipelines.ApiExample`, a scenario) sends, for
  **Try**: `build/3` reads the example with its operation in the
  definition's document.

    * **Method**: the operation's.
    * **Parameters**: the example's values; one it does not give falls
      back, when the parameter is required, to the parameter's `example`,
      then its schema's `examples[0]`, then its schema's `default`. A
      required one with none is a gap; an optional one is left out.
    * **Path**: the base path joined with the operation's path
      (`BasePath.join/2`), each value percent-encoded in; a gap, an empty
      value included, stays as `{name}`.
    * **Query, headers and cookies**: in the URL, as headers, and as one
      `Cookie` header. A `serializedValue` goes in as it is, never
      percent-encoded again (only a non-ASCII byte is); a header value, or any value written as
      sent, with a control character (a line break), a header name that is not an HTTP token,
      a path value of `.` or `..`, a path value written as sent with a
      `/`, `?`, `#` or a space or that decodes to a `.` or `..` segment, a
      query value written as sent with a `#` or a space (an `&` or `=` stays:
      an exploded value is several pairs as sent), a cookie value written as sent with a `;`, and a second
      spelling of a header name are gaps. The `Cookie` and `Content-Type`
      Try writes win over an example's.
    * **Body**: a `serializedValue` as it is; a `value` or `dataValue`
      JSON-encoded under a JSON media type and sent as it is when it is
      text under any other; anything else, and an `externalValue` (the
      proxy never fetches a URL a document names), is a gap. The media
      type is the `Content-Type`, kept on a gap for the body filled in.
    * **Styles**: a value that is text, a number, a boolean or a list of
      those, in OpenAPI's default style (`simple` for a path or a header,
      `form` for a query or a cookie) or, a query list, in
      `pipeDelimited` or `spaceDelimited`; and an object of such values in
      `simple` (`r,1,g,2`, or `r=1,g=2` with explode), in `form` (a pair
      per property with explode, the default, else `r,1,g,2`) or, in a
      query, `deepObject` (`color[r]=1`). Items joined by a comma
      keep it as sent, each item encoded. Any other style or value (an
      object inside an object) is a gap.

  The host and scheme are the caller's (`host: nil` leaves `<host>`, which
  the Replay refuses to send, `ReplayRequest.unfinished_url?/1`). Pure.
  """

  require Logger

  alias AlterneraProxy.Pipelines.ApiDefinitions.BasePath
  alias AlterneraProxy.Pipelines.ApiDefinitions.Examples
  alias AlterneraProxy.Proxy.Streaming.H1Grammar

  @host_placeholder "<host>"
  @sections [{"path", "path"}, {"query", "query"}, {"headers", "header"}, {"cookies", "cookie"}]
  @default_styles %{
    "path" => "simple",
    "header" => "simple",
    "query" => "form",
    "cookie" => "form"
  }

  @type t :: %{
          method: String.t(),
          url: String.t(),
          headers: %{String.t() => String.t()},
          body: String.t() | nil,
          gaps: [String.t()]
        }

  @doc """
  The request `example` (`%{operation:, body:}`) sends, in `document`:
  `{:ok, request}` (`gaps` says what it could not fill in, each a phrase),
  or `{:error, :no_operation}` when the document has no such operation.
  `opts`: `:base_path`, `:host` (nil for `<host>`) and `:scheme` (default
  `"https"`).
  """
  @spec build(map(), %{operation: String.t(), body: map()}, keyword()) ::
          {:ok, t()} | {:error, :no_operation}
  def build(document, %{operation: operation, body: body}, opts \\ []) do
    case Examples.operation(document, operation) do
      {:ok, %{parameters: parameters, request_body: request_body}} ->
        [method, path] = String.split(operation, " ", parts: 2)
        request = map_or_empty(body["request"])
        values = parameter_values(parameters, request)

        {path, path_gaps} = fill_path(path, values["path"])
        {query, query_gaps} = encode_pairs(values["query"], "query")
        {headers, header_gaps} = header_values(values["header"])
        {cookie, cookie_gaps} = encode_pairs(values["cookie"], "cookie")
        {body_text, content_type, body_gaps} = body(request["body"], request_body)
        {content_type, type_gaps} = content_type(content_type)

        headers =
          headers
          |> put_if("Cookie", cookie != "" && cookie)
          |> put_if("Content-Type", content_type)

        url =
          "#{Keyword.get(opts, :scheme, "https")}://#{Keyword.get(opts, :host) || @host_placeholder}" <>
            BasePath.join(Keyword.get(opts, :base_path), path) <>
            if(query == "", do: "", else: "?" <> query)

        {:ok,
         %{
           method: String.upcase(method),
           url: url,
           headers: headers,
           body: body_text,
           gaps:
             missing_gaps(parameters, values) ++
               path_gaps ++ query_gaps ++ header_gaps ++ cookie_gaps ++ body_gaps ++ type_gaps
         }}

      :error ->
        {:error, :no_operation}
    end
  end

  # ---- Parameters ---------------------------------------------------------------

  # `%{in => [{name, value | :none, parameter | nil}]}`: each declared
  # parameter with the example's value or its fallback, then any value the
  # example gives for one the operation does not declare (sent as given).
  defp parameter_values(parameters, request) do
    declared =
      for parameter <- parameters,
          is_map_key(@default_styles, parameter["in"]),
          # One with no name is nothing to fill in, as in `ExampleFit`.
          is_binary(parameter["name"]),
          do: {parameter["in"], parameter["name"], declared_value(parameter, request), parameter}

    extra =
      for {section, in_} <- @sections,
          {name, value} <- Enum.sort(map_or_empty(request[section])),
          not Enum.any?(declared, fn {i, n, _v, _p} -> i == in_ and same_name?(in_, n, name) end),
          do: {in_, name, example_value(value), nil}

    (declared ++ extra)
    |> Enum.reject(fn {_in, _name, value, _parameter} -> value == :skip end)
    |> Enum.group_by(&elem(&1, 0), fn {_in, name, value, parameter} ->
      {name, value, parameter}
    end)
  end

  defp declared_value(%{"in" => in_, "name" => name} = parameter, request) do
    section = section(in_)

    found =
      Enum.find(map_or_empty(request[section]), fn {given, _value} ->
        same_name?(in_, name, given)
      end)

    cond do
      found != nil -> example_value(elem(found, 1))
      required?(parameter) -> fallback(parameter)
      true -> :skip
    end
  end

  defp section(in_), do: Enum.find_value(@sections, fn {s, i} -> if i == in_, do: s end)

  defp same_name?("header", a, b) when is_binary(a) and is_binary(b),
    do: String.downcase(a) == String.downcase(b)

  defp same_name?(_in, a, b), do: a == b

  defp required?(%{"in" => "path"}), do: true
  defp required?(%{"required" => true}), do: true
  defp required?(_parameter), do: false

  # A short value, or an Example Object's: `serializedValue` as text, else
  # `dataValue` or `value`; `externalValue` is none.
  defp example_value(%{"serializedValue" => text}) when is_binary(text), do: {:raw, text}
  defp example_value(%{"dataValue" => value}), do: {:value, value}
  defp example_value(%{"value" => value}), do: {:value, value}
  defp example_value(%{"externalValue" => _url}), do: :none

  # A map with none of an Example Object's fields is an object written
  # short (`ApiDefinitions.Examples.example_object?/1`).
  defp example_value(%{} = object) do
    if Examples.example_object?(object), do: :none, else: {:value, object}
  end

  defp example_value(value), do: {:value, value}

  defp fallback(parameter) do
    schema = map_or_empty(parameter["schema"])

    cond do
      Map.has_key?(parameter, "example") -> {:value, parameter["example"]}
      match?([_ | _], schema["examples"]) -> {:value, hd(schema["examples"])}
      Map.has_key?(schema, "default") -> {:value, schema["default"]}
      true -> :none
    end
  end

  defp missing_gaps(parameters, values) do
    for parameter <- parameters,
        {name, :none, ^parameter} <- Map.get(values, parameter["in"], []),
        do: "#{parameter["in"]} parameter #{name} has no value"
  end

  # Every `{name}` filled in one pass, so a value written as sent that
  # holds `{other}` is never filled in again; a gap leaves `{name}`.
  defp fill_path(path, values) do
    {texts, gaps} =
      Enum.reduce(values || [], {%{}, []}, fn
        {_name, :none, _parameter}, acc ->
          acc

        {name, value, parameter}, {texts, gaps} ->
          case text(value, parameter, "path") do
            # A path segment cannot be empty (OpenAPI: a path parameter is
            # required); `''` is the skeleton's blank to fill in.
            {:ok, ""} ->
              {texts, gaps ++ ["path parameter #{name} is empty"]}

            # Left as it is by the encoding, it would move up the path.
            {:ok, dots} when dots in [".", ".."] ->
              {texts, gaps ++ ["path parameter #{name} is #{dots}"]}

            {:ok, text} ->
              with :ok <- header_safe("path", value, [text]),
                   :ok <- one_segment(text, value) do
                {Map.put(texts, name, encode(text, value)), gaps}
              else
                {:gap, why} -> {texts, gaps ++ ["path parameter #{name} #{why}"]}
              end

            {:gap, why} ->
              {texts, gaps ++ ["path parameter #{name} #{why}"]}
          end
      end)

    filled =
      Regex.replace(~r/\{([^{}]+)\}/, path, fn whole, name -> Map.get(texts, name, whole) end)

    {filled, gaps}
  end

  defp encode_pairs(values, in_) do
    {pairs, gaps} =
      Enum.reduce(values || [], {[], []}, fn
        {_name, :none, _parameter}, acc ->
          acc

        {name, value, parameter}, {pairs, gaps} ->
          with {:ok, more} <- pairs(name, value, parameter, in_),
               texts = Enum.map(more, &plain(elem(&1, 1))),
               :ok <- header_safe(in_, value, texts),
               :ok <- as_sent(in_, value, texts) do
            {pairs ++ Enum.map(more, fn {name, text} -> {name, encode(text, value)} end), gaps}
          else
            {:gap, why} -> {pairs, gaps ++ ["#{in_} parameter #{name} #{why}"]}
          end
      end)

    text =
      Enum.map_join(pairs, separator(in_), fn {name, text} -> "#{encode(name, :name)}=#{text}" end)

    {text, gaps}
  end

  # Query pairs join with `&`; cookies, one `Cookie` header, with `; `,
  # so an `&` a cookie's `serializedValue` holds goes as written.
  defp separator("cookie"), do: "; "
  defp separator(_in), do: "&"

  defp plain({:joined, items, separator}), do: Enum.join(items, separator)
  defp plain(text), do: text

  # Items joined by a comma keep it as sent, each item encoded, so that an
  # encoded comma stays inside its item (the step splits on literal ones).
  # Percent-encoded into the URL, except a `serializedValue`: that is the
  # text as sent, already encoded, its ASCII kept as written; a byte from
  # 0x80 up, which neither a URL nor a cookie value carries, is encoded.
  defp encode({:joined, items, ","}, value), do: Enum.map_join(items, ",", &encode(&1, value))
  defp encode({:joined, items, separator}, value), do: encode(Enum.join(items, separator), value)
  defp encode(text, {:raw, _text}), do: URI.encode(text, &(&1 < 0x80))
  defp encode(text, _value), do: URI.encode(text, &URI.char_unreserved?/1)

  # A header's value, and any value written as sent (which goes into the
  # URL or the `Cookie` header unencoded), cannot carry a line break or
  # another control character (a tab aside in a header).
  defp header_safe("header", _value, texts), do: no_controls("header", texts)
  defp header_safe(in_, {:raw, _}, texts), do: no_controls(in_, texts)
  defp header_safe(_in, _value, _texts), do: :ok

  defp no_controls(in_, texts) do
    if Enum.any?(texts, &String.match?(&1, controls(in_))),
      do: {:gap, "holds a control character, which #{carrier(in_)} cannot carry"},
      else: :ok
  end

  # A header value may hold a tab (RFC 9110 field-value); a URL may not.
  defp controls(in_) when in_ in ["header", "cookie"], do: ~r/[\x00-\x08\x0A-\x1F\x7F]/
  defp controls(_in), do: ~r/[\x00-\x1F\x7F]/

  defp carrier(in_) when in_ in ["header", "cookie"], do: "a header"
  defp carrier(_in), do: "a URL"

  # A query's or cookie's pairs: a list explodes into one pair per item
  # (`form`, `pipeDelimited` and `spaceDelimited` with explode, which a
  # `form` has unless it says `explode: false`), else joins on its style's
  # separator; an object is a pair per property (`form` with explode), a
  # `name[property]` pair each (`deepObject`) or names and values joined
  # by commas (`form` without explode).
  defp pairs(name, {:value, list}, parameter, in_) when is_list(list) do
    style = style(parameter, in_)

    with :ok <- list_style(style, in_),
         {:ok, items} <- scalars(list) do
      if explode?(parameter, style),
        do: {:ok, Enum.map(items, &{name, &1})},
        else: {:ok, [{name, {:joined, items, list_separator(style)}}]}
    end
  end

  defp pairs(name, {:value, %{} = object}, parameter, in_) do
    style = style(parameter, in_)

    with {:ok, properties} <- properties(object) do
      cond do
        style == "deepObject" and in_ == "query" ->
          {:ok, for({property, text} <- properties, do: {"#{name}[#{property}]", text})}

        style == "form" and explode?(parameter, style) ->
          {:ok, properties}

        style == "form" ->
          {:ok, [{name, {:joined, Enum.flat_map(properties, &Tuple.to_list/1), ","}}]}

        true ->
          {:gap, "is an object in style #{style}, which Try does not write"}
      end
    end
  end

  defp pairs(name, value, parameter, in_) do
    with {:ok, text} <- text(value, parameter, in_), do: {:ok, [{name, text}]}
  end

  defp style(nil, in_), do: @default_styles[in_]
  defp style(parameter, in_), do: parameter["style"] || @default_styles[in_]

  defp explode?(%{"explode" => explode}, _style) when is_boolean(explode), do: explode
  defp explode?(_parameter, style), do: style == "form"

  defp list_style(style, "query") when style in ["form", "pipeDelimited", "spaceDelimited"],
    do: :ok

  defp list_style("form", "cookie"), do: :ok
  defp list_style(style, _in), do: {:gap, "is a list in style #{style}, which Try does not write"}

  defp list_separator("pipeDelimited"), do: "|"
  defp list_separator("spaceDelimited"), do: " "
  defp list_separator(_form), do: ","

  # An object's properties as `{property, text}` pairs, sorted, a list
  # property a pair per item; an object inside it is a gap.
  defp properties(object) do
    object
    |> Enum.sort()
    |> Enum.reduce_while({:ok, []}, fn {property, value}, {:ok, acc} ->
      case scalars(List.wrap(value)) do
        {:ok, texts} ->
          {:cont, {:ok, acc ++ Enum.map(texts, &{property, &1})}}

        {:gap, _why} ->
          {:halt, {:gap, "holds an object in #{property}, which Try does not write"}}
      end
    end)
  end

  defp header_values(values) do
    Enum.reduce(values || [], {%{}, []}, fn
      {_name, :none, _parameter}, acc ->
        acc

      {name, value, parameter}, {headers, gaps} ->
        with :ok <- header_name(name),
             :ok <- once(headers, name),
             {:ok, text} <- text(value, parameter, "header"),
             :ok <- header_safe("header", value, [text]) do
          {Map.put(headers, name, text), gaps}
        else
          # A name that is not one is quoted, its line breaks shown.
          {:gap, why} ->
            shown = if H1Grammar.token?(name), do: name, else: inspect(name)
            {headers, gaps ++ ["header #{shown} #{why}"]}
        end
    end)
  end

  # Header names are case-insensitive: a second spelling of one is not sent.
  defp once(headers, name) do
    if Enum.any?(Map.keys(headers), &(String.downcase(&1) == String.downcase(name))),
      do: {:gap, "is given twice (names do not differ by case)"},
      else: :ok
  end

  # A path value written as sent is not encoded, so it must stay one
  # segment: a `/`, `?`, `#` or a space would end it.
  # Decoded, it must not hold a dot segment either (`%2e%2e`, `..%2F`): a
  # server that decodes before routing would read it as moving up the path.
  defp one_segment(text, {:raw, _text}) do
    cond do
      String.contains?(text, ["/", "?", "#", " "]) ->
        {:gap, "holds /, ?, # or a space, which would end its path segment"}

      text |> decoded() |> String.split("/") |> Enum.any?(&(&1 in [".", ".."])) ->
        {:gap, "decodes to a . or .. segment, which would move up the path"}

      true ->
        :ok
    end
  end

  defp one_segment(_text, _value), do: :ok

  # A malformed escape (`50%`, `%zz`) decodes to nothing; the text as
  # written then holds no dot segment the other checks have not seen.
  defp decoded(text) do
    URI.decode(text)
  rescue
    ArgumentError -> text
  end

  # A query value written as sent is not encoded either: a `#` would end
  # the query and a space the URL.
  defp as_sent("query", {:raw, _text}, texts) do
    if Enum.any?(texts, &String.contains?(&1, ["#", " "])),
      do: {:gap, "holds # or a space, which would end the query"},
      else: :ok
  end

  # A cookie's value written as sent: a `;` would start another cookie.
  defp as_sent("cookie", {:raw, _text}, texts) do
    if Enum.any?(texts, &String.contains?(&1, ";")),
      do: {:gap, "holds ;, which would start another cookie"},
      else: :ok
  end

  defp as_sent(_in, _value, _texts), do: :ok

  # A header's name, which an example may give for a header its operation
  # does not declare: an HTTP token (RFC 9110), or it would not be one
  # header.
  defp header_name(name) do
    if H1Grammar.token?(name),
      do: :ok,
      else: {:gap, "is not a header name (letters, digits and !#$%&'*+-.^_`|~)"}
  end

  # One value as text in its place: a scalar, or a list joined by commas
  # (`simple`), under the default style only.
  defp text({:raw, text}, _parameter, _in), do: {:ok, text}

  defp text({:value, %{} = object}, parameter, in_) when in_ in ["path", "header"] do
    style = style(parameter, in_)

    with :ok <- simple(style),
         {:ok, properties} <- properties(object) do
      if explode?(parameter, style),
        do: {:ok, Enum.map_join(properties, ",", fn {key, text} -> "#{key}=#{text}" end)},
        else: {:ok, properties |> Enum.flat_map(&Tuple.to_list/1) |> Enum.join(",")}
    end
  end

  defp text({:value, value}, parameter, in_) do
    with :ok <- default_style(parameter, in_) do
      case value do
        list when is_list(list) ->
          with {:ok, items} <- scalars(list), do: {:ok, Enum.join(items, ",")}

        value ->
          scalar(value)
      end
    end
  end

  defp simple("simple"), do: :ok
  defp simple(style), do: {:gap, "is an object in style #{style}, which Try does not write"}

  defp default_style(nil, _in), do: :ok

  defp default_style(parameter, in_) do
    case parameter["style"] do
      nil ->
        :ok

      style ->
        if style == @default_styles[in_],
          do: :ok,
          else: {:gap, "has style #{style}, which Try does not write"}
    end
  end

  defp scalars(list) do
    Enum.reduce_while(list, {:ok, []}, fn item, {:ok, acc} ->
      case scalar(item) do
        {:ok, text} -> {:cont, {:ok, [text | acc]}}
        gap -> {:halt, gap}
      end
    end)
    |> case do
      {:ok, items} -> {:ok, Enum.reverse(items)}
      gap -> gap
    end
  end

  defp scalar(value) when is_binary(value), do: {:ok, value}
  defp scalar(value) when is_number(value) or is_boolean(value), do: {:ok, to_string(value)}
  defp scalar(nil), do: {:ok, ""}
  defp scalar(_value), do: {:gap, "is an object, which Try does not write"}

  # ---- Body ---------------------------------------------------------------------

  defp body(nil, _request_body), do: {nil, nil, []}

  defp body(%{} = example, _request_body) do
    media_type = example["mediaType"]

    cond do
      is_binary(example["serializedValue"]) ->
        {example["serializedValue"], media_type, []}

      Map.has_key?(example, "dataValue") or Map.has_key?(example, "value") ->
        value = Map.get(example, "dataValue", example["value"])
        encode_body(value, media_type)

      Map.has_key?(example, "externalValue") ->
        {nil, media_type,
         ["the request body is an external value, which the proxy does not fetch"]}

      true ->
        {nil, media_type, ["the request body has no value"]}
    end
  end

  defp body(_example, _request_body), do: {nil, nil, []}

  defp encode_body(value, media_type) do
    cond do
      Examples.json_media_type?(media_type) ->
        case Jason.encode(value, pretty: true) do
          {:ok, text} ->
            {text, media_type, []}

          {:error, error} ->
            Logger.warning(
              "[ExampleRequest] a request body (#{media_type}) does not encode as JSON: " <>
                inspect(error)
            )

            {nil, media_type, ["the request body does not write as JSON"]}
        end

      is_binary(value) ->
        {value, media_type, []}

      true ->
        {nil, media_type,
         ["the request body is structured and #{media_type || "its media type"} is not JSON"]}
    end
  end

  # The body's media type as its `Content-Type`, held to the rule of every
  # other header value.
  defp content_type(nil), do: {nil, []}

  defp content_type(media_type) when not is_binary(media_type),
    do: {nil, ["the request body's media type is not text"]}

  defp content_type(media_type) do
    case header_safe("header", {:value, media_type}, [media_type]) do
      :ok -> {media_type, []}
      {:gap, why} -> {nil, ["the request body's media type #{why}"]}
    end
  end

  # The header Try writes itself (`Cookie`, `Content-Type`) wins over an
  # example's of the same name in any case.
  defp put_if(map, _key, value) when value in [nil, false], do: map

  defp put_if(map, key, value) do
    map
    |> Map.reject(fn {name, _value} -> String.downcase(name) == String.downcase(key) end)
    |> Map.put(key, value)
  end

  defp map_or_empty(%{} = map), do: map
  defp map_or_empty(_other), do: %{}
end
