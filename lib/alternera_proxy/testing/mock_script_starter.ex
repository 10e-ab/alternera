defmodule AlterneraProxy.Testing.MockScriptStarter do
  @moduledoc """
  Writes the script the mock editor's *Convert to script* puts in a mock
  (`Testing.MockScript` runs it on every serve): the stored response
  written out as Lua, so the script is the mock and making it dynamic is
  replacing a value with an expression or adding logic around it. The
  status and headers are commented out, so the stored ones are sent; the
  comments show where to set them.

      return {
        -- status = 200,
        -- headers = {},
        body = json.encode(obj(
          "id", 7,
          "lines", arr(
            obj(
              "sku", "a"
            )
          )
        )),
      }

  A JSON body becomes `obj(...)` / `arr(...)` literals, keys in their
  order, `null` as `json.null` and an empty array as `arr()`, so
  `json.encode` returns the same JSON value (compact: whitespace is not
  kept). Other text becomes a Lua string. A body that cannot be written
  out (not UTF-8, not held by the editor because it is a file, or a script
  over `Plugins.Script.Settings.max_source_bytes/0`) is left out of the
  table, and a missing `body` sends the stored one; a comment says so and
  names `res.body`.
  """

  alias AlterneraProxy.Plugins.Script.Settings

  @header """
  -- Runs on every serve of this mock and returns the response it sends.
  -- Replace any value with logic, for example "id", tonumber(req.query.id)
  -- Reads:  req.method, req.path, req.query, req.headers, req.body, req.timestamp
  --         res.status, res.headers, res.body (the stored response)
  --         store.* and tenant.var, as a pipeline Script step does
  -- A field left out of the table keeps the stored one; returning a string
  -- sends it as the body. fail("not_found", "no such id", 404) answers an error.

  """

  # Deeper than this a literal is not written out (and Lua's own parser
  # would struggle long before a real body reaches it).
  @max_depth 64

  @doc """
  The starter script for a mock whose stored response is `response`:
  `:status` (default 200), `:headers` (a flat map of name to value, as
  stored; only its content type is read), `:body` (the stored text body, or nil when the editor does not
  hold it) and `:content_type` (or nil).
  """
  @spec starter(map()) :: String.t()
  def starter(response) when is_map(response) do
    status = Map.get(response, :status) || 200
    headers = Map.get(response, :headers) || %{}
    body = Map.get(response, :body)

    # Status and headers are left to the stored ones; the comments show
    # where to set them, the status with its stored value.
    @header <>
      "return {\n" <>
      "  -- status = #{status},\n" <>
      "  -- headers = {},\n" <>
      body_field(body, Map.get(response, :content_type), headers) <>
      "}\n"
  end

  defp header_value(values) when is_list(values), do: Enum.map_join(values, ", ", &to_string/1)
  defp header_value(value), do: to_string(value)

  defp body_field(body, content_type, headers) do
    case body_literal(body, content_type || header_type(headers)) do
      {:ok, literal} -> "  body = #{literal},\n"
      {:skip, reason} -> "  -- body: the stored body is sent (#{reason}); res.body reads it\n"
    end
  end

  defp header_type(headers) do
    Enum.find_value(headers, fn {name, value} ->
      if String.downcase(to_string(name)) == "content-type", do: header_value(value)
    end)
  end

  # Above this the body is not written out: the script must stay well under
  # the size a step takes, with room for the logic the user adds.
  defp body_budget, do: div(Settings.max_source_bytes(), 2)

  defp body_literal(nil, _type), do: {:skip, "the editor does not hold it"}
  defp body_literal("", _type), do: {:ok, ~s("")}

  defp body_literal(body, type) when is_binary(body) do
    cond do
      not String.valid?(body) ->
        {:skip, "it is not text"}

      byte_size(body) > body_budget() ->
        {:skip, "it is too large to write out here"}

      true ->
        case json_literal(body, type) do
          {:ok, literal} -> {:ok, "json.encode(" <> literal <> ")"}
          :error -> {:ok, text_literal(body)}
        end
    end
  end

  # A JSON document (an object or array) is written out as helpers; a JSON
  # scalar, or a body whose type says it is not JSON, is sent as text.
  defp json_literal(body, type) do
    with true <- json_candidate?(body, type),
         {:ok, value} when is_list(value) or is_struct(value, Jason.OrderedObject) <-
           Jason.decode(body, objects: :ordered_objects),
         {:ok, literal} <- literal(value, 2, 0) do
      if byte_size(literal) <= body_budget(), do: {:ok, literal}, else: :error
    else
      _not_json -> :error
    end
  end

  defp json_candidate?(body, type) do
    trimmed = String.trim_leading(body)

    (String.starts_with?(trimmed, "{") or String.starts_with?(trimmed, "[")) and
      (is_nil(type) or json_type?(type))
  end

  defp literal(_value, _indent, depth) when depth > @max_depth, do: :error

  defp literal(%Jason.OrderedObject{values: []}, _indent, _depth), do: {:ok, "obj()"}

  defp literal(%Jason.OrderedObject{values: values}, indent, depth) do
    pad = String.duplicate(" ", indent + 2)

    values
    |> Enum.reduce_while({:ok, []}, fn {key, value}, {:ok, acc} ->
      case literal(value, indent + 2, depth + 1) do
        {:ok, lit} -> {:cont, {:ok, ["#{pad}#{quote_string(key)}, #{lit}" | acc]}}
        :error -> {:halt, :error}
      end
    end)
    |> wrap("obj(", indent)
  end

  defp literal([], _indent, _depth), do: {:ok, "arr()"}

  defp literal(list, indent, depth) when is_list(list) do
    if Enum.all?(list, &scalar?/1) and length(list) <= 10 do
      {:ok, "arr(" <> Enum.map_join(list, ", ", &scalar_literal/1) <> ")"}
    else
      pad = String.duplicate(" ", indent + 2)

      list
      |> Enum.reduce_while({:ok, []}, fn value, {:ok, acc} ->
        case literal(value, indent + 2, depth + 1) do
          {:ok, lit} -> {:cont, {:ok, [pad <> lit | acc]}}
          :error -> {:halt, :error}
        end
      end)
      |> wrap("arr(", indent)
    end
  end

  defp literal(value, _indent, _depth) do
    if scalar?(value), do: {:ok, scalar_literal(value)}, else: :error
  end

  defp wrap({:ok, lines}, open, indent),
    do:
      {:ok,
       open <>
         "\n" <>
         (lines |> Enum.reverse() |> Enum.join(",\n")) <>
         "\n" <> String.duplicate(" ", indent) <> ")"}

  defp wrap(:error, _open, _indent), do: :error

  # An integer Lua cannot hold exactly is not a scalar it can write back.
  defp scalar?(value) when is_integer(value),
    do: value >= -9_007_199_254_740_992 and value <= 9_007_199_254_740_992

  defp scalar?(value),
    do: is_binary(value) or is_float(value) or is_boolean(value) or is_nil(value)

  defp scalar_literal(nil), do: "json.null"
  defp scalar_literal(true), do: "true"
  defp scalar_literal(false), do: "false"
  defp scalar_literal(value) when is_integer(value), do: Integer.to_string(value)
  defp scalar_literal(value) when is_float(value), do: Float.to_string(value)
  defp scalar_literal(value) when is_binary(value), do: quote_string(value)

  # Text that is not JSON: a quoted string, or a long bracket string when
  # it spans lines, at a level the text does not close.
  defp text_literal(text) do
    if String.contains?(text, "\n") do
      level = long_bracket_level(text, 0)
      eq = String.duplicate("=", level)
      # A long string drops a newline right after its opening bracket.
      "[#{eq}[\n" <> text <> "]#{eq}]"
    else
      quote_string(text)
    end
  end

  defp long_bracket_level(text, level) do
    if String.contains?(text, "]" <> String.duplicate("=", level) <> "]"),
      do: long_bracket_level(text, level + 1),
      else: level
  end

  # A Lua double-quoted string: backslash, quote and control characters
  # escaped (as decimal `\ddd`, which Lua reads in every version); other
  # bytes, UTF-8 included, as they are.
  defp quote_string(string) do
    escaped =
      for <<byte <- string>>, into: "" do
        case byte do
          ?\\ -> "\\\\"
          ?" -> "\\\""
          ?\n -> "\\n"
          ?\r -> "\\r"
          ?\t -> "\\t"
          b when b < 32 or b == 127 -> "\\" <> String.pad_leading(Integer.to_string(b), 3, "0")
          b -> <<b>>
        end
      end

    "\"" <> escaped <> "\""
  end

  defp json_type?(type) when is_binary(type) do
    type = type |> String.downcase() |> String.split(";") |> hd() |> String.trim()
    type == "application/json" or String.ends_with?(type, "+json")
  end
end
