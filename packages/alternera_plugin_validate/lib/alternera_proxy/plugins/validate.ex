defmodule AlterneraProxy.Plugins.Validate do
  @moduledoc """
  Checks the body of its section's message against a JSON Schema (2020-12
  and drafts 4, 6 and 7, `Plugin.Provisional.JsonSchema`) and fails with
  type `validation` when it does not hold (FR-091). The error's `status` is 400 for a
  request body and 502 for a response body (the upstream's), and 502 on
  either side for a body the host did not hold or could not read. The client
  gets it when nothing answers the error (`raises/1` declares it), and an
  On error answering with `${error.status}` gets it too. The body is not
  changed.

      %{"schema" => %{"type" => "object", "required" => ["texts"]}}

  A body that is not JSON fails the same way. The message names where the
  body failed and what the schema asked for, never a value from the body.

  The step is a `call/3` step (`AlterneraProxy.Plugin`'s plugin model): it
  reads its side's body through its inputs (a read its `signature/2` adds,
  so it runs in its side's body phase) and answers its outputs, which the
  SDK writes through its To rows.

  The body is required (`body_required: true`): when the proxy cannot hold it
  (body transformations off for the tenant, a body over the tenant's body
  inspection cap, a coding it cannot decode) the step fails with
  `validation` instead of being skipped, since a schema that was not
  checked is not satisfied.

  The schema is kept in the prepared settings as given (plain data the
  compiler can embed) and compiled once per distinct schema when a step
  first runs it.

  ## Outputs

  On a response, `schemas` may replace `schema`: a schema per status,
  keyed by an exact status (`"200"`), a class (`"4XX"`, any case) or
  `"default"`. The step then reads the response status too
  (`signature/2`) and checks the body against the exact status's schema,
  else its class's, else the default; a status none covers is not checked
  and writes `valid: true`, its summary naming the status.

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
    directional: true,
    body_required: true,
    json_doc: true

  @behaviour AlterneraProxy.Plugin.Provisional.Editing

  require Logger

  alias AlterneraProxy.Plugin.Host
  alias AlterneraProxy.Plugin.Inputs
  alias AlterneraProxy.Plugin.JsonDoc
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Provisional.JsonSchema
  alias AlterneraProxy.Plugin.Targets

  @keys ~w(direction schema schemas on_invalid targets)
  @on_invalid ~w(fail continue)
  @max_errors 50
  @max_error_message_bytes 500
  @directions ~w(request response)
  @max_schema_bytes 262_144
  @max_message_bytes 2_000
  @shown_errors 10

  # Measured with `Plugin.Provisional.HeapPeak` on 8 MB of JSON objects: a
  # parse and a schema check peak at 11 times the body. The runner claims
  # this much before the step runs (`Plugin.memory_factor/1`).
  @impl true
  def memory_factor(_settings), do: 14

  @impl true
  def init(settings) when is_map(settings) do
    with :ok <- known_keys(settings),
         {:ok, direction, access} <- direction(Map.get(settings, "direction")),
         {:ok, schema, schemas} <- schemas(settings, direction),
         {:ok, on_invalid} <- on_invalid(Map.get(settings, "on_invalid")),
         {:ok, rows} <- rows(settings, access) do
      {:ok,
       %{
         direction: direction,
         schema: schema,
         schemas: schemas,
         on_invalid: on_invalid,
         targets: rows
       }}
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

  # One schema (`schema`), or on the response side one per status
  # (`schemas`), never both.
  defp schemas(%{"schema" => _, "schemas" => _}, _direction),
    do: {:error, "a Validate JSON step has a schema or schemas by status, not both"}

  defp schemas(%{"schemas" => by_status}, :response) when is_map(by_status) do
    with {:ok, json} <- encode(by_status),
         :ok <- size(byte_size(json)),
         {:ok, schemas} <- status_schemas(by_status) do
      {:ok, nil, schemas}
    end
  end

  defp schemas(%{"schemas" => by_status}, :response) when not is_map(by_status),
    do: {:error, "schemas must be an object of a status (200, 4XX or default) to a schema"}

  defp schemas(%{"schemas" => _}, _request),
    do: {:error, "schemas by status are for a response; a request has one schema"}

  defp schemas(settings, _direction) do
    with {:ok, schema} <- schema(Map.get(settings, "schema")), do: {:ok, schema, nil}
  end

  defp status_schemas(by_status) when map_size(by_status) == 0,
    do: {:error, "schemas by status needs at least one status"}

  defp status_schemas(by_status) do
    Enum.reduce_while(by_status, {:ok, %{}}, fn {key, schema}, {:ok, acc} ->
      with {:ok, status} <- status_key(to_string(key)),
           :ok <- unique_status(acc, status),
           {:ok, schema} <- schema(schema) do
        {:cont, {:ok, Map.put(acc, status, schema)}}
      else
        {:error, message} -> {:halt, {:error, "status #{to_string(key)}: " <> message}}
      end
    end)
  end

  # `200` (an exact status), `4XX` (a class, any case) or `default`.
  defp status_key(key) do
    cond do
      String.downcase(key) == "default" -> {:ok, "default"}
      key =~ ~r/^[1-5][0-9][0-9]$/ -> {:ok, key}
      key =~ ~r/^[1-5][xX][xX]$/ -> {:ok, String.upcase(key)}
      true -> {:error, "is not a status (100..599), a class (1XX..5XX) or default"}
    end
  end

  defp unique_status(acc, status) do
    if Map.has_key?(acc, status), do: {:error, "is listed twice"}, else: :ok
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

  # The body it checks is its side's own: the read puts the step in that
  # side's body phase (`Plugin.Signature`).
  # Schemas by status read the response's status too, to pick one.
  @impl AlterneraProxy.Plugin
  def signature(settings, derived) do
    status =
      if is_map(settings) and Map.has_key?(settings, "schemas"),
        do: [%{location: %{in: :response_status}, at: []}],
        else: []

    %{
      derived
      | reads: derived.reads ++ status ++ [%{location: own_body(derived.direction), at: []}]
    }
  end

  defp own_body(direction),
    do: %{in: Location.own_body(Location.phase_side(direction || :request)), path: nil}

  # `valid` and `errors` are the step's outputs (`Plugin.StepOutputs`); its
  # To rows write them (`Plugin.Targets`, routed by the SDK). A mismatch
  # that fails gives them to the error, whose `outputs` the rows pick.
  @impl true
  def call(inputs, opts, context) do
    side = Location.phase_side(opts.direction)
    status = if side == :request, do: 400, else: 502

    case outcome(inputs, opts, context, Atom.to_string(side)) do
      :valid ->
        {:ok, [], %{validated: true}, %{outputs: %{"valid" => true, "errors" => []}}}

      {:unchecked, status} ->
        {:ok, [], %{validated: false, no_schema_for_status: status},
         %{outputs: %{"valid" => true, "errors" => []}}}

      {:invalid, message, errors} ->
        failed(opts, status, message, errors)

      # A body the host did not hold or could not read: its fault, not the
      # client's, so 502 on either side.
      {:unread, message, errors} ->
        failed(opts, 502, message, errors)

      # No room to read a body handed unread whole (a schema that does not
      # split): the application's load, answered as it answers its own.
      {:refused, kind, message} ->
        {type, extras} = Map.pop!(Host.claim_refusal(kind, Map.get(context, :phase)), :type)
        {:error, type, "the #{side} body could not be checked: #{message}", extras}

      {:memory_limit, message} ->
        {:error, "memory_limit", message, %{}}
    end
  end

  defp failed(opts, status, message, errors) do
    values = %{"valid" => false, "errors" => errors}

    case opts.on_invalid do
      :continue ->
        {:ok, [], %{validated: false, errors: length(errors)}, %{outputs: values}}

      :fail ->
        {:error, "validation", message, %{status: status, outputs: values}}
    end
  end

  # `:valid`, `{:invalid, message, errors}` (the error message the step
  # fails with and the errors as its `errors` output holds them), or
  # `{:unchecked, status}` when no schema by status covers the response's.
  # The status picks the schema before anything else, so a response no
  # schema covers is left alone even when its body is not held.
  defp outcome(inputs, %{schemas: by_status} = opts, context, side) when is_map(by_status) do
    case Inputs.read(inputs, %{in: :response_status}) do
      {:ok, status} when is_integer(status) ->
        case status_schema(by_status, status) do
          nil -> {:unchecked, status}
          schema -> outcome(inputs, %{opts | schemas: nil, schema: schema}, context, side)
        end

      other ->
        Logger.error("Validate could not read the response status: #{inspect(other)}")
        unchecked("the response status could not be read")
    end
  end

  # No body at all (a request sent without one): a schema describes a
  # JSON value, so there is nothing for it to accept. Validate API
  # definition is the step for a body an operation makes optional.
  defp outcome(_inputs, _opts, %{body_absent?: true}, side),
    do: unchecked("the #{side} has no body for the schema to check")

  defp outcome(_inputs, _opts, %{unheld: reason}, side) when is_binary(reason),
    do: unread("the #{side} body could not be checked: #{reason}")

  # A body held in a file, or as a document a step before kept, is checked
  # through its document, piece by piece (`JsonSchema.validate_doc/2`),
  # unless the schema cannot be split at its root.
  defp outcome(inputs, opts, %{view: %{} = view}, side) do
    own = own_body(opts.direction)

    with true <- through_doc?(Map.get(view, own.in)),
         {:ok, doc} <- Inputs.json_doc(inputs, own),
         result when result != :whole <- JsonSchema.validate_doc(opts.schema, doc) do
      validated(result, side)
    else
      {:error, "the body is not JSON"} ->
        unchecked("the #{side} body is not JSON")

      {:error, reason} ->
        Logger.error("Validate could not read the #{side} body: #{reason}")
        unread("the #{side} body could not be read: #{reason}")

      _whole ->
        whole(inputs, opts, side)
    end
  end

  defp outcome(inputs, opts, _context, side), do: whole(inputs, opts, side)

  # The body decoded whole and checked. A body the runner handed unread
  # (a file, a document over one) is read, decoded and checked in a
  # process of its own, its size claimed and that process under the heap
  # limit for it (`Inputs.with_text/3`), since the runner accounted for
  # none of it. A body the step cannot read is not reported as not JSON:
  # the read's reason is logged and named, since it is the host's or the
  # signature's fault, not the client's.
  defp whole(inputs, opts, side) do
    checked =
      Inputs.with_text(inputs, own_body(opts.direction), fn body ->
        case Jason.decode(body) do
          {:ok, value} -> validate(opts.schema, value, side)
          {:error, _not_json} -> unchecked("the #{side} body is not JSON")
        end
      end)

    case checked do
      {:ok, outcome} ->
        outcome

      :missing ->
        unchecked("the #{side} body is not JSON")

      {:error, {:claim_refused, kind, message}} ->
        Logger.warning("Validate could not claim room for the #{side} body: #{message}")
        {:refused, kind, message}

      {:error, {:memory_limit, message}} ->
        {:memory_limit, message}

      {:error, reason} ->
        Logger.error("Validate could not read the #{side} body: #{reason}")
        unread("the #{side} body could not be read: #{reason}")
    end
  end

  # An exact status, else its class, else `default`.
  defp status_schema(by_status, status) do
    Map.get(by_status, Integer.to_string(status)) ||
      Map.get(by_status, "#{div(status, 100)}XX") ||
      Map.get(by_status, "default")
  end

  defp unchecked(message), do: {:invalid, message, [%{"path" => "", "message" => message}]}
  defp unread(message), do: {:unread, message, [%{"path" => "", "message" => message}]}

  defp through_doc?(%JsonDoc{}), do: true
  defp through_doc?({:file, _path, size}), do: size > 0
  defp through_doc?(_body), do: false

  defp validate(schema, value, side), do: schema |> JsonSchema.validate(value) |> validated(side)

  defp validated(result, side) do
    case result do
      :ok ->
        :valid

      {:error, errors} ->
        shown = JsonSchema.summary(errors, @shown_errors)
        message = truncate("the #{side} body does not match the schema: " <> shown)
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
        configurable: false,
        type: :map,
        json_schema: :one,
        required: true,
        description:
          "A JSON Schema (2020-12 or draft 7 by its $schema, none meaning draft 7; also 2019-09, 6 and 4), at most #{@max_schema_bytes} bytes as JSON. The body must be JSON and match it. Not with schemas. {\"$ref\": \"registry:<name>\"} names a stored schema (an API definition's Schemas tab), anywhere in it."
      },
      %{
        key: "schemas",
        configurable: false,
        type: :map,
        json_schema: :by_key,
        required: false,
        description:
          "On a response only, instead of schema: a schema per status, keyed by an exact status (\"200\"), a class (\"4XX\") or \"default\", at most #{@max_schema_bytes} bytes as JSON in all. An exact status wins over its class, a class over default; a response whose status none covers is not checked and writes valid true."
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
  def describe(%{"schemas" => by_status}) when is_map(by_status),
    do:
      "Validates the body against a JSON Schema per status (#{Enum.join(Enum.sort(Map.keys(by_status)), ", ")})"

  def describe(%{"schema" => %{"type" => type}}) when is_binary(type),
    do: "Validates the body against a JSON Schema (#{type})"

  def describe(_settings), do: "Validates the body against a JSON Schema"

  @impl true
  # 400 on a request, kept by the error answer; 502, any failure's
  # default, on a response.
  def raises(%{"direction" => direction}) when direction in ["request", "answer"],
    do: [{"validation", 400}]

  def raises(_settings), do: ["validation"]
end
