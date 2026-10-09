defmodule ReactiveProxy.Plugins.Validate do
  @moduledoc """
  Checks the body of its section's message against a JSON Schema (drafts
  4, 6 and 7, `ReactiveProxy.JsonSchema`) and fails with type `validation`
  when it does not hold (FR-091). The error's `status` is 400 for a
  request body and 502 for a response body (the upstream's): an On error
  answering with `${error.status}` uses it; uncaught, the step fails closed
  (502) as any step does. The body is not changed.

      %{"schema" => %{"type" => "object", "required" => ["texts"]}}

  A body that is not JSON fails the same way. The message names where the
  body failed and what the schema asked for, never a value from the body.

  The body is required (`body_required?/1`): when the proxy cannot hold it
  (body transformations off for the tenant, a body over the tenant's body
  inspection cap, a coding it cannot decode) the step fails with
  `validation` instead of being skipped, since a schema that was not
  checked is not satisfied.

  The schema is kept in the prepared settings as given (plain data the
  compiler can embed) and compiled once per distinct schema when a step
  first runs it.
  """

  use ReactiveProxy.Plugin,
    id: "validate",
    name: "Validate",
    description:
      "Checks the body against a JSON Schema and fails with type validation when it does not match.",
    feature: nil,
    directional: true

  alias ReactiveProxy.JsonSchema

  @keys ~w(direction schema)
  @directions ~w(request response)
  @max_schema_bytes 262_144
  @max_message_bytes 2_000
  @shown_errors 10

  @impl true
  def init(settings) when is_map(settings) do
    with :ok <- known_keys(settings),
         {:ok, direction} <- direction(Map.get(settings, "direction")),
         {:ok, schema} <- schema(Map.get(settings, "schema")) do
      {:ok, %{direction: direction, schema: schema}}
    else
      {:error, message} -> {:error, [message]}
    end
  end

  def init(_settings), do: {:error, ["Validate settings must be an object"]}

  defp known_keys(settings) do
    case Enum.map(Map.keys(settings), &to_string/1) -- @keys do
      [] -> :ok
      unknown -> {:error, "unknown Validate setting(s): #{Enum.join(Enum.sort(unknown), ", ")}"}
    end
  end

  defp direction(direction) when direction in @directions,
    do: {:ok, String.to_existing_atom(direction)}

  defp direction(nil), do: {:error, "a Validate step needs a direction (its section gives it)"}
  defp direction(other), do: {:error, "direction #{inspect(other)} is not request or response"}

  defp schema(nil), do: {:error, "a Validate step needs a schema"}

  # A schema that cannot be written as JSON (a term no encoder takes, text
  # that is not UTF-8) is refused, not raised.
  defp schema(schema) when is_map(schema) do
    with {:ok, json} <- encode(schema),
         :ok <- size(byte_size(json)),
         :ok <- JsonSchema.check(schema) |> describe_schema_error() do
      {:ok, schema}
    end
  end

  defp schema(_other), do: {:error, "the schema must be a JSON object"}

  defp encode(schema) do
    case Jason.encode(schema) do
      {:ok, json} -> {:ok, json}
      {:error, _reason} -> {:error, "the schema is not JSON"}
    end
  rescue
    Protocol.UndefinedError -> {:error, "the schema is not JSON"}
  end

  defp size(bytes) when bytes > @max_schema_bytes,
    do: {:error, "the schema is #{bytes} bytes as JSON, over #{@max_schema_bytes}"}

  defp size(_bytes), do: :ok

  defp describe_schema_error(:ok), do: :ok
  defp describe_schema_error({:error, reason}), do: {:error, "the schema is not valid: #{reason}"}

  @impl true
  def requirements(%{direction: :request}), do: [:request_body]
  def requirements(%{direction: :response}), do: [:response_body]
  def requirements(_opts), do: []

  @impl true
  def stoppable?(_opts), do: false

  @impl true
  def body_required?(_opts), do: true

  @impl true
  def request_body(body, opts, context), do: check(body, opts, context, "request", 400)

  @impl true
  def response_body(body, opts, context), do: check(body, opts, context, "response", 502)

  defp check(_body, _opts, %{unheld: reason}, side, status) when is_binary(reason),
    do: {:error, "validation", "the #{side} body could not be checked: #{reason}", status}

  defp check(body, opts, _context, side, status) do
    with {:ok, value} <- decode(body, side),
         :ok <- validate(opts.schema, value, side) do
      {:ok, body, %{validated: true}}
    else
      {:error, message} -> {:error, "validation", message, status}
    end
  end

  defp decode(body, side) do
    case Jason.decode(body) do
      {:ok, value} -> {:ok, value}
      {:error, _reason} -> {:error, "the #{side} body is not JSON"}
    end
  end

  defp validate(schema, value, side) do
    case JsonSchema.validate(schema, value) do
      :ok ->
        :ok

      {:error, errors} ->
        shown =
          errors
          |> Enum.take(@shown_errors)
          |> Enum.map_join("; ", &"#{&1.path}: #{&1.message}")

        more =
          if length(errors) > @shown_errors,
            do: " (and #{length(errors) - @shown_errors} more)",
            else: ""

        {:error, truncate("the #{side} body does not match the schema: " <> shown <> more)}
    end
  end

  defp truncate(message) when byte_size(message) <= @max_message_bytes, do: message

  # At most the limit in bytes, cut on a character boundary.
  defp truncate(message), do: prefix(message, @max_message_bytes - byte_size("…")) <> "…"

  defp prefix(text, bytes) do
    head = binary_part(text, 0, bytes)
    if String.valid?(head), do: head, else: prefix(text, bytes - 1)
  end

  @impl true
  def editor, do: ReactiveProxyWeb.PipelinesLive.Plugins.ValidateEditor

  @impl true
  def settings_schema do
    [
      %{
        key: "direction",
        type: :enum,
        required: true,
        values: @directions,
        description: "The message whose body the step checks, and so the one phase it runs in."
      },
      %{
        key: "schema",
        type: :map,
        required: true,
        description:
          "A JSON Schema (draft 4, 6 or 7), at most #{@max_schema_bytes} bytes as JSON. The body must be JSON and match it."
      }
    ]
  end

  @impl true
  def describe(%{"schema" => %{"type" => type}}) when is_binary(type),
    do: "Validates the body against a JSON Schema (#{type})"

  def describe(_settings), do: "Validates the body against a JSON Schema"
end
