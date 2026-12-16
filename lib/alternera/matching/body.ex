defmodule Alternera.Matching.Body do
  @moduledoc """
  The three body condition types — `request_body`, `request_body_json`,
  `request_body_xml` — and the parsing they need.

  `Alternera.Matching.Conditions` answers a body condition from
  `:body_match` when the request's body has not been read (see
  `Alternera.Testing.BodyMatch` and `Alternera.Pipelines.BodyMatch`)
  and calls `evaluate/2` here only when it has. The request carries the
  decoded body under `:body` (or `:request_body`).

  Each evaluation returns `{:match, details}` or `:no_match`. A body that
  does not parse, or a path that does not evaluate, is logged and does not
  match.
  """

  require Logger

  alias Alternera.RegexCache

  @doc """
  Evaluates one body condition against the request's body.
  """
  @spec evaluate(map(), map()) :: {:match, map()} | :no_match
  def evaluate(%{"type" => "request_body"} = condition, request) do
    operator = Map.get(condition, "operator", "contains")
    expected_value = Map.get(condition, "value", "")

    body = get_request_body_as_string(request)

    if match_body_text?(body, expected_value, operator) do
      {:match, %{request_body: %{operator: operator, expected: expected_value, matched: true}}}
    else
      :no_match
    end
  rescue
    error ->
      Logger.error("[Matching] Error evaluating request_body condition: #{inspect(error)}")
      :no_match
  end

  def evaluate(%{"type" => "request_body_json"} = condition, request) do
    operator = Map.get(condition, "operator", "json_path")
    json_path = Map.get(condition, "json_path", "$")
    # An empty expected value is an existence check.
    expected_value =
      case Map.get(condition, "expected_value") do
        "" -> nil
        val -> val
      end

    body = get_request_body_as_string(request)

    case parse_json_body(body) do
      {:ok, json_data} ->
        case evaluate_json_path(json_data, json_path, expected_value, operator) do
          {:match, details} -> {:match, %{request_body_json: details}}
          :no_match -> :no_match
        end

      {:error, reason} ->
        Logger.warning("[Matching] Failed to parse JSON body: #{reason}")
        :no_match
    end
  rescue
    error ->
      Logger.error("[Matching] Error evaluating request_body_json condition: #{inspect(error)}")
      :no_match
  end

  def evaluate(%{"type" => "request_body_xml"} = condition, request) do
    operator = Map.get(condition, "operator", "xpath")
    xpath = Map.get(condition, "xpath", "//root")
    # An empty expected value is an existence check.
    expected_value =
      case Map.get(condition, "expected_value") do
        "" -> nil
        val -> val
      end

    body = get_request_body_as_string(request)

    case parse_xml_body(body) do
      {:ok, xml_doc} ->
        case evaluate_xpath(xml_doc, xpath, expected_value, operator) do
          {:match, details} -> {:match, %{request_body_xml: details}}
          :no_match -> :no_match
        end

      {:error, reason} ->
        Logger.warning("[Matching] Failed to parse XML body: #{reason}")
        :no_match
    end
  rescue
    error ->
      Logger.error("[Matching] Error evaluating request_body_xml condition: #{inspect(error)}")
      :no_match
  end

  @doc """
  Returns the request body as a binary, checking `:body` then
  `:request_body`.
  """
  @spec get_request_body_as_string(map()) :: binary()
  def get_request_body_as_string(request) do
    cond do
      Map.has_key?(request, :body) && request.body != nil ->
        ensure_string(request.body)

      Map.has_key?(request, :request_body) && request.request_body != nil ->
        ensure_string(request.request_body)

      true ->
        ""
    end
  end

  defp ensure_string(body) when is_binary(body), do: body
  defp ensure_string(body) when is_list(body), do: IO.iodata_to_binary(body)
  defp ensure_string(_body), do: ""

  defp match_body_text?(body, expected, operator) do
    case operator do
      "equals" ->
        body == expected

      "contains" ->
        String.contains?(body, expected)

      # A body is the largest input any user pattern runs on, so this one
      # goes through RegexCache's backtracking limit: a pattern that exceeds
      # it does not match (logged), rather than holding the codec.
      "regex" ->
        RegexCache.match?(expected, body)

      _ ->
        String.contains?(body, expected)
    end
  end

  @doc """
  Parses a JSON body. Returns `{:ok, data}` or `{:error, reason}`.
  """
  def parse_json_body(body) when body == "" or body == nil do
    {:error, "Empty body"}
  end

  # Plain maps are what Warpath queries. Through a `Plugin.JsonDoc` a
  # condition would cost more, not less: the body is in memory and at most
  # `body_match_max_bytes` (1 MiB), and the document's validating scan
  # alone takes longer than this decode and the query together (0.65
  # against 0.53 ms at 64 KB, 11 against 9.4 ms at 1 MiB).
  def parse_json_body(body) when is_binary(body) do
    case decode_json(body) do
      {:ok, data} -> {:ok, data}
      {:error, error} -> {:error, "JSON parse error: #{inspect(error)}"}
    end
  end

  def parse_json_body(_body) do
    {:error, "Invalid body type"}
  end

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

  defp evaluate_json_path(json_data, json_path, expected_value, operator) do
    case Warpath.query(json_data, json_path) do
      {:ok, nil} ->
        :no_match

      {:ok, actual_value} ->
        matched =
          case operator do
            # Path exists with a non-nil value ({:ok, nil} is handled above)
            "json_path" when expected_value == nil ->
              true

            "json_path" ->
              if is_list(actual_value) do
                Enum.any?(actual_value, &match_json_value?(&1, expected_value))
              else
                match_json_value?(actual_value, expected_value)
              end

            _ ->
              false
          end

        if matched do
          {:match,
           %{
             json_path: json_path,
             expected: expected_value,
             actual: actual_value,
             operator: operator
           }}
        else
          :no_match
        end

      {:error, error} ->
        Logger.warning("[Matching] JSON path query failed: #{inspect(error)}")
        :no_match
    end
  end

  defp match_json_value?(actual, expected) when actual == expected, do: true

  defp match_json_value?(actual, expected)
       when (is_map(actual) or is_list(actual)) and is_binary(expected) do
    if String.starts_with?(expected, ["{", "["]) do
      match_json_structure(actual, expected)
    else
      serialize_json_value(actual) == expected
    end
  end

  defp match_json_value?(actual, expected) when is_binary(actual) and is_binary(expected) do
    String.downcase(actual) == String.downcase(expected)
  end

  defp match_json_value?(actual, expected) when is_number(actual) or is_number(expected) do
    to_string(actual) == to_string(expected)
  end

  defp match_json_value?(actual, expected), do: actual == expected

  defp match_json_structure(actual, expected) do
    case Jason.decode(expected) do
      {:ok, expected_structure} ->
        actual == expected_structure

      # Not JSON after all: compared as the serialized text instead.
      {:error, _not_json} ->
        serialize_json_value(actual) == expected
    end
  end

  defp serialize_json_value(value) when is_map(value) or is_list(value) do
    case Jason.encode(value) do
      {:ok, json_string} ->
        json_string

      {:error, reason} ->
        Logger.debug(
          "[Matching] JSON value not encodable, compared by inspect: #{inspect(reason)}"
        )

        inspect(value)
    end
  end

  defp serialize_json_value(value), do: to_string(value)

  @doc """
  Parses an XML body. Returns `{:ok, doc}` or `{:error, reason}`.
  """
  def parse_xml_body(body) when body == "" or body == nil do
    {:error, "Empty body"}
  end

  # The body is traffic: `SafeXml` refuses a DOCTYPE and bounds the atoms a
  # document may create before xmerl sees it.
  def parse_xml_body(body) when is_binary(body) do
    case Alternera.SafeXml.scan(body) do
      {:ok, doc} -> {:ok, doc}
      {:error, reason} -> {:error, "XML parse error: #{inspect(reason)}"}
    end
  end

  def parse_xml_body(_body) do
    {:error, "Invalid body type"}
  end

  defp evaluate_xpath(xml_doc, xpath, expected_value, operator) do
    # A refused or unparsable expression matches nothing (`SafeXml.xpath/3`
    # has logged why).
    raw_result =
      case Alternera.SafeXml.xpath(xml_doc, xpath) do
        {:ok, result} -> result
        {:error, _reason} -> []
      end

    {matched, actual_value} =
      case expected_value do
        # Existence check: the XPath returned any node.
        nil -> {raw_result != [], "exists"}
        expected when is_binary(expected) -> evaluate_xpath_value(raw_result, expected)
      end

    if matched do
      {:match,
       %{
         xpath: xpath,
         expected: expected_value,
         actual: actual_value,
         operator: operator
       }}
    else
      :no_match
    end
  rescue
    error ->
      Logger.warning("[Matching] XPath evaluation failed: #{inspect(error)}")
      :no_match
  catch
    :exit, error ->
      Logger.warning("[Matching] XPath evaluation failed: #{inspect(error)}")
      :no_match
  end

  # An expected value that looks like XML is compared with the serialized
  # result elements; anything else with their text values.
  defp evaluate_xpath_value(raw_result, expected) do
    if String.starts_with?(expected, ["<?xml", "<"]) do
      serialized_results =
        raw_result
        |> Enum.map(&serialize_xml_element/1)
        |> Enum.reject(&is_nil/1)

      is_match = Enum.any?(serialized_results, &match_xml_value?(&1, expected))

      {is_match, List.first(serialized_results)}
    else
      normalized_result =
        raw_result
        |> Enum.map(&extract_xml_node_value/1)
        |> Enum.reject(&(&1 == nil || &1 == ""))

      is_match =
        case normalized_result do
          [] -> false
          results -> Enum.any?(results, &match_xml_value?(&1, expected))
        end

      {is_match, normalized_result}
    end
  end

  @doc """
  Extracts the text value from an xmerl XPath result node.
  """
  def extract_xml_node_value({:xmlElement, _, _, _, _, _, _, _, text_nodes, _, _, _}) do
    text_nodes
    |> Enum.filter(fn
      {:xmlText, _, _, _, _, _} -> true
      _ -> false
    end)
    |> Enum.map_join("", fn {:xmlText, _, _, _, value, _} ->
      if is_list(value), do: List.to_string(value), else: ""
    end)
    |> case do
      "" -> nil
      text -> text
    end
  end

  def extract_xml_node_value({:xmlAttribute, _, _, _, _, _, _, _, value, _})
      when is_list(value) do
    List.to_string(value)
  end

  def extract_xml_node_value({:xmlText, _, _, _, value, _}) when is_list(value) do
    List.to_string(value)
  end

  def extract_xml_node_value(_), do: nil

  @doc """
  Serializes an xmerl XML element to a string for comparison, or nil when it
  cannot be serialized (logged).
  """
  def serialize_xml_element({:xmlElement, _, _, _, _, _, _, _, _, _, _, _} = element) do
    [element]
    |> :xmerl.export_simple(:xmerl_xml)
    |> IO.iodata_to_binary()
  rescue
    error ->
      Logger.warning("[Matching] Could not serialize an XML element: #{inspect(error)}")
      nil
  end

  def serialize_xml_element(_), do: nil

  defp match_xml_value?(actual, expected) do
    cond do
      actual == expected ->
        true

      is_binary(actual) && is_binary(expected) ->
        String.downcase(String.trim(actual)) == String.downcase(String.trim(expected))

      is_number(actual) || is_number(expected) ->
        to_string(actual) == to_string(expected)

      true ->
        actual == expected
    end
  end
end
