defmodule AlterneraProxy.Plugins.Validate do
  @moduledoc """
  Checks the body of its section's message against a JSON Schema (drafts
  4, 6 and 7, `Plugins.Validate.JsonSchema`) and fails with type `validation`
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

  ## Outputs

  The step registers `valid` (`true` or `false`) and `errors` (a list of
  `%{"path" => …, "message" => …}`, empty when valid, at most
  50 entries of at most 500 bytes each and one more saying how many
  were left out), which its To list (`"targets"`, `Plugin.Targets`) may
  write. `on_invalid` says what a mismatch is: `"fail"` (the default, as
  above) fails the step, its rows' values on the error (`error.outputs`);
  `"continue"` makes it a result: the step writes `valid: false` and the
  errors and the walk goes on. A match writes `valid: true` and `[]`. A
  body that could not be checked (not JSON, not held) is a mismatch with
  one error saying why. Without rows the step is what it always was.

  It is shown as "Validate JSON"; its id, `validate`, and this module's
  name stay as they were, since stored and compiled pipelines name them.
  """

  use AlterneraProxy.Plugin,
    id: "validate",
    docs: "../../../docs/validate.md",
    guide: "../../../docs/guide.md",
    recipes: "../../../docs/recipes.md",
    name: "Validate JSON",
    description:
      "Checks a JSON body against a JSON Schema: a mismatch fails the step with type validation, or, with On mismatch: Continue, is written as valid false and the list of errors, each where its To row says.",
    feature: nil,
    directional: true

  @behaviour AlterneraProxy.Plugin.Provisional.Analysis
  @behaviour AlterneraProxy.Plugin.Provisional.Editing

  alias AlterneraProxy.Plugin.Provisional.Analysis
  alias AlterneraProxy.Plugin.Targets
  alias AlterneraProxy.Plugins.Validate.JsonSchema

  @keys ~w(direction schema on_invalid targets)
  @on_invalid ~w(fail continue)
  @max_errors 50
  @max_error_message_bytes 500
  @directions ~w(request response)
  @max_schema_bytes 262_144
  @max_message_bytes 2_000
  @shown_errors 10

  @impl true
  def init(settings) when is_map(settings) do
    with :ok <- known_keys(settings),
         {:ok, direction, access} <- direction(Map.get(settings, "direction")),
         {:ok, schema} <- schema(Map.get(settings, "schema")),
         {:ok, on_invalid} <- on_invalid(Map.get(settings, "on_invalid")),
         {:ok, rows} <- rows(settings, access) do
      {:ok, %{direction: direction, schema: schema, on_invalid: on_invalid, targets: rows}}
    else
      {:error, message} -> {:error, [message]}
    end
  end

  def init(_settings), do: {:error, ["Validate JSON settings must be an object"]}

  defp known_keys(settings) do
    case Enum.map(Map.keys(settings), &to_string/1) -- @keys do
      [] ->
        :ok

      unknown ->
        {:error, "unknown Validate JSON setting(s): #{Enum.join(Enum.sort(unknown), ", ")}"}
    end
  end

  defp direction(direction) when direction in @directions,
    do: {:ok, String.to_existing_atom(direction), String.to_existing_atom(direction)}

  # An Implementation of own steps: it checks the request body,
  # and its rows may write the response its flow makes.
  defp direction("answer"), do: {:ok, :request, :answer}

  defp direction(nil),
    do: {:error, "a Validate JSON step needs a direction (its section gives it)"}

  defp direction(other), do: {:error, "direction #{inspect(other)} is not request or response"}

  defp on_invalid(nil), do: {:ok, :fail}
  defp on_invalid(value) when value in @on_invalid, do: {:ok, String.to_existing_atom(value)}

  defp on_invalid(other),
    do: {:error, "on_invalid #{inspect(other)} is not one of #{Enum.join(@on_invalid, ", ")}"}

  defp rows(settings, direction) do
    case Targets.parse(
           Map.new(settings, fn {k, v} -> {to_string(k), v} end),
           outputs(),
           direction
         ) do
      {:ok, rows} -> {:ok, rows}
      {:error, message} -> {:error, "Validate JSON: " <> message}
    end
  end

  @impl true
  def outputs do
    [
      %{
        name: "valid",
        label: "Valid",
        description: "Whether the body matched the schema: true or false",
        kind: :value,
        keyed?: false,
        default?: false
      },
      %{
        name: "errors",
        label: "Errors",
        description:
          "Where the body failed and what the schema asked for, as a list of {path, message}; empty when valid",
        kind: :value,
        keyed?: false,
        default?: false
      }
    ]
  end

  defp schema(nil), do: {:error, "a Validate JSON step needs a schema"}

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

  defp check(body, opts, context, side, status) do
    case outcome(body, opts, context, side) do
      :valid ->
        settle(body, opts, %{validated: true}, %{"valid" => true, "errors" => []})

      {:invalid, message, errors} ->
        values = %{"valid" => false, "errors" => errors}

        case Map.get(opts, :on_invalid, :fail) do
          :continue ->
            settle(body, opts, %{validated: false, errors: length(errors)}, values)

          :fail ->
            case Targets.selected(rows(opts), values) do
              selected when selected == %{} -> {:error, "validation", message, status}
              selected -> {:error, "validation", message, %{status: status, outputs: selected}}
            end
        end
    end
  end

  # A step prepared before outputs has no rows.
  defp rows(opts), do: Map.get(opts, :targets, [])

  # `valid` and `errors` are the step's outputs too (`Plugin.StepOutputs`).
  defp settle(body, opts, summary, values) do
    case Targets.writes(rows(opts), values) do
      [] -> {:ok, body, summary, %{values: values}}
      writes -> {:ok, body, summary, %{writes: writes, values: values}}
    end
  end

  # `:valid`, or `{:invalid, message, errors}`: the error message the step
  # fails with and the errors as its `errors` output holds them.
  defp outcome(_body, _opts, %{unheld: reason}, side) when is_binary(reason),
    do: unchecked("the #{side} body could not be checked: #{reason}")

  defp outcome(body, opts, _context, side) do
    case Jason.decode(body) do
      {:ok, value} -> validate(opts.schema, value, side)
      {:error, _reason} -> unchecked("the #{side} body is not JSON")
    end
  end

  defp unchecked(message), do: {:invalid, message, [%{"path" => "", "message" => message}]}

  defp validate(schema, value, side) do
    case JsonSchema.validate(schema, value) do
      :ok ->
        :valid

      {:error, errors} ->
        shown =
          errors
          |> Enum.take(@shown_errors)
          |> Enum.map_join("; ", &"#{&1.path}: #{&1.message}")

        more =
          if length(errors) > @shown_errors,
            do: " (and #{length(errors) - @shown_errors} more)",
            else: ""

        message = truncate("the #{side} body does not match the schema: " <> shown <> more)
        {:invalid, message, error_entries(errors)}
    end
  end

  # At most @max_errors entries, each message cut to its byte cap, and one
  # more saying how many were left out.
  defp error_entries(errors) do
    entries =
      errors
      |> Enum.take(@max_errors)
      |> Enum.map(fn error ->
        %{
          "path" => to_string(error.path),
          "message" => truncate(to_string(error.message), @max_error_message_bytes)
        }
      end)

    case length(errors) - @max_errors do
      left when left > 0 -> entries ++ [%{"path" => "", "message" => "… and #{left} more"}]
      _none -> entries
    end
  end

  defp truncate(message, max \\ @max_message_bytes)
  defp truncate(message, max) when byte_size(message) <= max, do: message

  # At most the limit in bytes, cut on a character boundary.
  defp truncate(message, max), do: prefix(message, max - byte_size("…")) <> "…"

  defp prefix(text, bytes) do
    head = binary_part(text, 0, bytes)
    if String.valid?(head), do: head, else: prefix(text, bytes - 1)
  end

  # What the step writes, for the proxy's secret analysis: the places its
  # To rows name, and the variables. Its schema resolves no template, so it
  # stamps a secret reference only where the exchange already holds one.
  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def writes(settings, _direction), do: Enum.uniq(Analysis.target_parts(settings) ++ [:variables])

  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def secret_references?(_settings), do: false

  @impl true
  def editor, do: AlterneraProxy.Plugins.Validate.Editor

  @impl AlterneraProxy.Plugin.Provisional.Editing
  def initial_settings(_side), do: %{"schema" => %{"type" => "object"}}

  @impl AlterneraProxy.Plugin.Provisional.Editing
  def configuration_toggle?, do: true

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
      },
      %{
        key: "on_invalid",
        type: :enum,
        required: false,
        values: @on_invalid,
        description:
          "What a mismatch is: `fail` (default) fails the step with type validation, the To rows' values on the error (error.outputs); `continue` writes valid false and the errors and goes on."
      },
      Targets.schema_field(
        outputs(),
        "`valid` is true or false; `errors` a list of {path, message} (at most #{@max_errors}), empty when valid."
      )
    ]
  end

  @impl true
  def describe(%{"schema" => %{"type" => type}}) when is_binary(type),
    do: "Validates the body against a JSON Schema (#{type})"

  def describe(_settings), do: "Validates the body against a JSON Schema"

  @impl true
  def raises(_settings), do: ["validation"]
end
