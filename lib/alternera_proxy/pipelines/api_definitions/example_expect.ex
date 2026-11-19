defmodule AlterneraProxy.Pipelines.ApiDefinitions.ExampleExpect do
  @moduledoc """
  What an example (`Pipelines.ApiExample`, a scenario) expects back, held
  against the response a **Try** got: the **Expected** panel beside the
  Replay's response.

  `expected/2` takes, when the Try opens, what the checks need from the
  example and its operation (the example's responses, and the operation's
  response schemas from the compiled definition, `ApiDefinitions.Compile`),
  so the dialog holds no definition. `compare/2` then gives one check each,
  in this order, a check left out when it has nothing to hold the response
  against:

    * **Status**: one the example lists, matched as OpenAPI's are (`404`,
      then `4XX`, then `default`).
    * **Content type**: one the example lists for that status (its
      parameters aside, case aside).
    * **Schema**: the body, as JSON under a JSON media type, validates
      against the operation's schema for that status and content type, with
      the code the fit check uses (`Plugin.Provisional.JsonSchema`).
    * **Value**: how the body differs from the example's value for that
      status and content type, counted by place. Information only, never a
      failure: an example shows one answer, not the only one.

  A pass or a failure reads in words; the colours are the caller's. Pure.
  """

  alias AlterneraProxy.Pipelines.ApiDefinitions.ExampleFit
  alias AlterneraProxy.Pipelines.ApiDefinitions.Examples
  alias AlterneraProxy.Plugin.Provisional.JsonSchema

  @typedoc "An example's responses and its operation's response schemas."
  @type expected :: %{responses: [map()], schemas: map()}

  @type check :: %{
          check: :status | :content_type | :schema | :value,
          outcome: :pass | :fail | :info,
          text: String.t()
        }

  @type response :: %{status: integer(), content_type: String.t() | nil, body: binary() | nil}

  # How many differing places the Value check names.
  @named_places 3

  @doc """
  What `compare/2` needs of `example` (its stored `body`, the scenario) and
  its operation in `compiled` (`Compile.compile/2`'s map, or nil when the
  definition did not compile): the example's responses, and the operation's
  responses by status with each content type's schema.
  """
  @spec expected(map() | nil, %{operation: String.t(), body: map()}) :: expected()
  def expected(compiled, %{operation: operation, body: body}) do
    responses =
      for %{"status" => status} = entry <- List.wrap(body["responses"]),
          do: Map.put(entry, "status", to_string(status))

    %{responses: responses, schemas: operation_responses(compiled, operation)}
  end

  defp operation_responses(%{"operations" => operations}, operation) do
    with [method, path] <- String.split(operation, " ", parts: 2),
         %{"responses" => %{} = responses} <-
           Enum.find(operations, &(&1["method"] == method and &1["path"] == path)) do
      responses
    else
      _missing -> %{}
    end
  end

  defp operation_responses(_compiled, _operation), do: %{}

  @doc """
  The checks of `response` against `expected`; `[]` when the example lists
  no response.
  """
  @spec compare(expected(), response()) :: [check()]
  def compare(%{responses: []}, _response), do: []

  def compare(%{responses: entries, schemas: schemas}, %{status: status} = response) do
    status = to_string(status)
    for_status = matching_status(entries, status)
    media_type = media_type(response.content_type)

    [
      status_check(entries, for_status, status),
      content_type_check(for_status, media_type, response.content_type),
      schema_check(schemas, status, media_type, response),
      value_check(for_status, media_type, response)
    ]
    |> Enum.reject(&is_nil/1)
  end

  # ---- Status --------------------------------------------------------------

  # The entries for `status`, as OpenAPI picks a response: the exact
  # status, else its range, else `default`.
  defp matching_status(entries, status) do
    range = String.slice(status, 0, 1) <> "XX"

    Enum.find_value(
      [&(&1 == status), &(String.upcase(&1) == range), &(&1 == "default")],
      [],
      fn match ->
        case Enum.filter(entries, &match.(&1["status"])) do
          [] -> nil
          found -> found
        end
      end
    )
  end

  defp status_check(entries, [], status) do
    listed = entries |> Enum.map(& &1["status"]) |> Enum.uniq() |> Enum.join(", ")

    %{
      check: :status,
      outcome: :fail,
      text: "Status #{status} is not one the example lists (#{listed})"
    }
  end

  defp status_check(_entries, [entry | _], status),
    do: %{
      check: :status,
      outcome: :pass,
      text: "Status #{status} is expected" <> as_listed(entry["status"], status)
    }

  defp as_listed(listed, status) when listed == status, do: ""
  defp as_listed(listed, _status), do: " (as #{listed})"

  # ---- Content type --------------------------------------------------------

  defp content_type_check(for_status, media_type, raw) do
    case for_status |> Enum.map(&media_type(&1["mediaType"])) |> Enum.reject(&is_nil/1) do
      [] ->
        nil

      listed when media_type != nil ->
        if media_type in listed,
          do: %{check: :content_type, outcome: :pass, text: "Content type #{raw} is expected"},
          else: %{
            check: :content_type,
            outcome: :fail,
            text: "Content type #{raw} is not one listed (#{Enum.join(Enum.uniq(listed), ", ")})"
          }

      listed ->
        %{
          check: :content_type,
          outcome: :fail,
          text: "No content type, where one of #{Enum.join(Enum.uniq(listed), ", ")} is listed"
        }
    end
  end

  # ---- Schema --------------------------------------------------------------

  defp schema_check(schemas, status, media_type, response) do
    with %{} = described <- ExampleFit.response_for(schemas, status),
         %{} = schema <- schema_for(described["content"], media_type) do
      case json_body(media_type, response.body) do
        {:ok, value} -> run(schema, value)
        :not_json -> nil
        :invalid -> %{check: :schema, outcome: :fail, text: "The body is not valid JSON"}
      end
    else
      _none -> nil
    end
  end

  defp schema_for(%{} = content, media_type) when is_binary(media_type) do
    Enum.find_value(content, fn {listed, schema} ->
      if media_type(listed) == media_type and is_map(schema), do: schema
    end)
  end

  defp schema_for(_content, _media_type), do: nil

  defp run(schema, value) do
    case JsonSchema.run(schema, value) do
      :ok ->
        %{check: :schema, outcome: :pass, text: "The body fits the operation's schema"}

      {:error, [first | _] = errors} ->
        %{
          check: :schema,
          outcome: :fail,
          text:
            "The body does not fit the operation's schema " <>
              "(#{length(errors)} #{plural(length(errors), "place")}; " <>
              "#{first.path}: #{first.message})"
        }

      {:invalid_schema, reason} ->
        %{
          check: :schema,
          outcome: :fail,
          text: "The operation's schema does not build: #{reason}"
        }
    end
  end

  # ---- Value ---------------------------------------------------------------

  defp value_check(for_status, media_type, response) do
    entry =
      Enum.find(for_status, &(media_type(&1["mediaType"]) == media_type)) ||
        Enum.find(for_status, &is_nil(media_type(&1["mediaType"])))

    case entry && expected_value(entry) do
      {:text, text} -> text_check(text, response.body || "")
      {:value, value} -> structure_check(value, media_type, response.body)
      _none -> nil
    end
  end

  defp expected_value(%{"serializedValue" => text}) when is_binary(text), do: {:text, text}

  defp expected_value(entry) do
    cond do
      Map.has_key?(entry, "dataValue") -> {:value, entry["dataValue"]}
      Map.has_key?(entry, "value") -> {:value, entry["value"]}
      true -> nil
    end
  end

  defp text_check(text, body) when text == body,
    do: %{check: :value, outcome: :info, text: "The body is the example's, as written"}

  defp text_check(_text, _body),
    do: %{check: :value, outcome: :info, text: "The body differs from the example's text"}

  defp structure_check(value, media_type, body) do
    case json_body(media_type, body) do
      {:ok, got} ->
        case differences(value, got, "$") do
          [] ->
            %{check: :value, outcome: :info, text: "The body is the example's value"}

          places ->
            count = length(places)
            named = places |> Enum.take(@named_places) |> Enum.join(", ")
            more = if count > @named_places, do: ", …", else: ""

            %{
              check: :value,
              outcome: :info,
              text:
                "The body differs from the example's value at #{count} " <>
                  "#{plural(count, "place")} (#{named}#{more})"
            }
        end

      _not_json ->
        if is_binary(value), do: text_check(value, body || ""), else: nil
    end
  end

  # The places where `got` differs from `expected`, as JSON paths: a value
  # that differs, a key one has and the other lacks, a list item past the
  # other's end.
  defp differences(%{} = expected, %{} = got, at) do
    expected
    |> Map.keys()
    |> Enum.concat(Map.keys(got))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.flat_map(fn key ->
      place = "#{at}.#{key}"

      case {Map.fetch(expected, key), Map.fetch(got, key)} do
        {{:ok, a}, {:ok, b}} -> differences(a, b, place)
        _one_side -> [place]
      end
    end)
  end

  defp differences(expected, got, at) when is_list(expected) and is_list(got) do
    longest = max(length(expected), length(got))

    Enum.flat_map(Enum.to_list(0..(longest - 1)//1), fn index ->
      place = "#{at}[#{index}]"

      case {Enum.fetch(expected, index), Enum.fetch(got, index)} do
        {{:ok, a}, {:ok, b}} -> differences(a, b, place)
        _one_side -> [place]
      end
    end)
  end

  # A number compares by value (`1` and `1.0` are one JSON number).
  defp differences(expected, got, _at)
       when is_number(expected) and is_number(got) and expected == got,
       do: []

  defp differences(same, same, _at), do: []
  defp differences(_expected, _got, at), do: [at]

  # ---- Shared --------------------------------------------------------------

  # A media type without its parameters, in lower case; nil for none.
  defp media_type(type) when is_binary(type) do
    case type |> String.split(";") |> hd() |> String.trim() |> String.downcase() do
      "" -> nil
      media_type -> media_type
    end
  end

  defp media_type(_type), do: nil

  defp json_body(media_type, body) do
    if Examples.json_media_type?(media_type) do
      case Jason.decode(body || "") do
        {:ok, value} -> {:ok, value}
        {:error, _reason} -> :invalid
      end
    else
      :not_json
    end
  end

  defp plural(1, word), do: word
  defp plural(_count, word), do: word <> "s"
end
