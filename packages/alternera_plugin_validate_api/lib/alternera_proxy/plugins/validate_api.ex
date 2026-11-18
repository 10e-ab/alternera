defmodule AlterneraProxy.Plugins.ValidateApi do
  @moduledoc """
  Checks its section's message against one of the tenant's API
  definitions (an OpenAPI document on the APIs tab) and fails with type
  `validation` when it does not hold, as Validate JSON does for one
  schema.

      %{"api_definition" => "Orders API", "headers" => false}

  In Before (or an Implementation of own steps) it checks the request: the
  operation its method and path reach under the definition's base path,
  then that operation's path, query and header parameters and its request
  body, each check on unless its setting is `false` (`path`, `query`,
  `headers`, `body`). In After it checks the response of the request's
  operation: that the definition gives its status (`status`), its declared
  headers (`headers`) and its body (`body`). `AlterneraProxy.Plugins.ValidateApi.Check`
  says how.

  The definition is read when the pipeline is prepared, not while it
  runs: `api_definition` is marked `api_definition: true`
  (`AlterneraProxy.Plugin.schema_field`), so the host hands `init/1` the
  definition compiled: the release that `api_definition_version` (a
  version range, `^1.4`) picks, or with `draft` or none the revision the
  traffic reads (the active release's on live traffic under release
  control). Where no tenant is at
  hand (a save's checks, the editor) `init/1` sees the name and checks
  the rest.

  A mismatch fails with status 400 on a request (404 when no path of the
  definition matches, 405 when the path has no operation for the method)
  and 502 on a response, the upstream's fault; a definition the host did
  not read, or a part of the message the step could not read, 502 on
  either side, as does a body the host did not hold or could not read
  when nothing else failed. The client gets that status when nothing
  answers the error (`raises/1` declares them), and an On error
  answering with `${error.status}` gets it too. The message names the
  operation and where each check failed, never a value from the
  exchange. Nothing is changed.

  ## Outputs

  As Validate JSON's: `valid` (`true` or `false`) and `errors` (a list of
  `%{"path" => …, "message" => …}`, `path` such as `query page`,
  `header x-request-id` or `body.items[0]`, at most 50 entries), which the
  To rows (`"targets"`) may write. `on_invalid` `"continue"` reports a
  mismatch instead of failing: the step writes `valid: false` and the
  errors and the walk goes on.

  ## Turned off by match

  `request_check` and `response_check` are set only by a Configuration
  step (`configurable: :only`), each for the steps of its side
  (`configurable_on`): `skip` turns the steps that check requests (in
  Before, and in an Implementation of own steps) or responses (in After)
  off for the requests the Configuration step matches, so a pipeline
  matching production's hosts keeps the response checks out of there, and
  `run` turns them back on. The runner reads them before the step runs
  (the fields' `skips`): a skipped step does not run and the proxy holds
  no body for it. Each reaches only its own side's steps.
  """

  use AlterneraProxy.Plugin,
    id: "validate_api",
    docs: "../../../docs/validate_api.md",
    guide: "../../../docs/guide.md",
    name: "Validate API definition",
    description:
      "Checks the request (in Before) or the response (in After) against an API definition from the APIs tab: the operation, its parameters, headers and body. A mismatch fails the step with type validation, or, with On mismatch: Continue, is written as valid false and the list of errors.",
    feature: nil,
    directional: true,
    body_required: true,
    runs_bodiless: true

  require Logger

  alias AlterneraProxy.Plugin.Inputs
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Targets
  alias AlterneraProxy.Plugins.ValidateApi.Check

  @request_checks ~w(path query headers body)
  @response_checks ~w(status headers body)
  @keys ~w(direction api_definition api_definition_version on_invalid targets) ++
          ~w(request_check response_check) ++
          Enum.uniq(@request_checks ++ @response_checks)
  @on_invalid ~w(fail continue)
  @run_or_skip ~w(run skip)
  @directions ~w(request response)
  @max_errors 50
  @max_error_message_bytes 500
  @max_message_bytes 2_000
  @shown_errors 10

  @impl true
  def init(settings) when is_map(settings) do
    settings = Map.new(settings, fn {key, value} -> {to_string(key), value} end)

    with :ok <- known_keys(settings),
         {:ok, direction, access} <- direction(Map.get(settings, "direction")),
         {:ok, checks} <- checks(settings, direction),
         {:ok, definition} <- definition(Map.get(settings, "api_definition")),
         {:ok, on_invalid} <- on_invalid(Map.get(settings, "on_invalid")),
         :ok <- run_or_skip(settings, "request_check"),
         :ok <- run_or_skip(settings, "response_check"),
         {:ok, rows} <- rows(settings, access) do
      {:ok,
       %{
         direction: direction,
         definition: definition,
         checks: checks,
         on_invalid: on_invalid,
         targets: rows
       }}
    else
      {:error, messages} when is_list(messages) -> {:error, messages}
      {:error, message} -> {:error, [message]}
    end
  end

  def init(_settings), do: {:error, ["Validate API definition settings must be an object"]}

  defp known_keys(settings) do
    case Map.keys(settings) -- @keys do
      [] ->
        :ok

      unknown ->
        {:error,
         "unknown Validate API definition setting(s): #{Enum.join(Enum.sort(unknown), ", ")}"}
    end
  end

  defp direction(direction) when direction in @directions,
    do: {:ok, String.to_existing_atom(direction), String.to_existing_atom(direction)}

  # An Implementation of own steps: it checks the request, and its rows may
  # write the response its flow makes.
  defp direction("answer"), do: {:ok, :request, :answer}

  defp direction(nil),
    do: {:error, "a Validate API definition step needs a direction (its section gives it)"}

  defp direction(other), do: {:error, "direction #{inspect(other)} is not request or response"}

  # Each check of the step's side is on unless its setting is `false`; a
  # check of the other side is refused.
  defp checks(settings, direction) do
    {own, other} =
      if direction == :request,
        do: {@request_checks, @response_checks -- @request_checks},
        else: {@response_checks, @request_checks -- @response_checks}

    cond do
      key = Enum.find(other, &Map.has_key?(settings, &1)) ->
        {:error, "#{key} is checked on a #{opposite(direction)}, not on a #{direction}"}

      key = Enum.find(own, &(Map.get(settings, &1, true) not in [true, false])) ->
        {:error, "#{key} must be true or false"}

      true ->
        {:ok, MapSet.new(for key <- own, Map.get(settings, key, true), do: key)}
    end
  end

  defp opposite(:request), do: :response
  defp opposite(:response), do: :request

  defp definition(name) when is_binary(name) and name != "", do: {:ok, {:name, name}}

  defp definition(%{} = compiled) do
    case Check.prepare(compiled) do
      {:ok, definition} -> {:ok, definition}
      {:error, messages} -> {:error, Enum.map(messages, &"API definition: #{&1}")}
    end
  end

  defp definition(_other), do: {:error, "a Validate API definition step needs an API definition"}

  defp on_invalid(nil), do: {:ok, :fail}
  defp on_invalid(value) when value in @on_invalid, do: {:ok, String.to_existing_atom(value)}

  defp on_invalid(other),
    do: {:error, "on_invalid #{inspect(other)} is not one of #{Enum.join(@on_invalid, ", ")}"}

  # Read by the runner before the step runs (the fields' `skips`): a step
  # filled with `skip` never runs, so a filled value is only checked here.
  defp run_or_skip(settings, key) do
    case Map.get(settings, key) do
      value when value in [nil | @run_or_skip] ->
        :ok

      other ->
        {:error, "#{key} #{inspect(other)} is not one of #{Enum.join(@run_or_skip, ", ")}"}
    end
  end

  defp rows(settings, direction) do
    case Targets.parse(settings, outputs(), direction) do
      {:ok, rows} -> {:ok, rows}
      {:error, message} -> {:error, "Validate API definition: " <> message}
    end
  end

  @impl true
  def outputs do
    [
      %{
        name: "valid",
        label: "Valid",
        description: "Whether the message matched the API definition: true or false",
        kind: :value,
        keyed?: false,
        default?: false
      },
      %{
        name: "errors",
        label: "Errors",
        description:
          "Where the message failed and what the definition asked for, as a list of {path, message}; empty when valid",
        kind: :value,
        keyed?: false,
        default?: false
      }
    ]
  end

  # The request line picks the operation on either side; a check reads
  # what it checks. The whole head's headers (not a part entry: a read of
  # all of them by `name: nil`) give the parameters and the Content-Type.
  @impl AlterneraProxy.Plugin
  def signature(settings, derived) do
    side = Location.phase_side(derived.direction || :request)
    settings = if is_map(settings), do: settings, else: %{}
    on? = &(Map.get(settings, &1, true) != false)

    reads =
      [%{in: :method}, %{in: :url, name: "path"}] ++
        side_reads(side, on?) ++
        if(on?.("headers") or on?.("body"),
          do: [%{in: headers_kind(side), name: nil}],
          else: []
        ) ++
        if(on?.("body"), do: [own_body(side)], else: [])

    %{derived | reads: derived.reads ++ Enum.map(reads, &%{location: &1, at: []})}
  end

  # The query on a request (when checked), the status on a response.
  defp side_reads(:request, on?),
    do: if(on?.("query"), do: [%{in: :url, name: "query"}], else: [])

  defp side_reads(:response, _on?), do: [%{in: :response_status}]

  defp headers_kind(:request), do: :request_headers
  defp headers_kind(:response), do: :response_headers

  defp own_body(side), do: %{in: Location.own_body(side), path: nil}

  @impl true
  def call(inputs, opts, context) do
    side = Location.phase_side(opts.direction)

    case outcome(inputs, opts, context, side) do
      {:valid, key, nil} ->
        {:ok, [], %{validated: true, operation: key},
         %{outputs: %{"valid" => true, "errors" => []}}}

      # Valid, with the body the definition does not describe left
      # unchecked: the execution says so.
      {:valid, key, unchecked} ->
        {:ok, [], %{validated: true, operation: key, body_unchecked: unchecked},
         %{outputs: %{"valid" => true, "errors" => []}}}

      # A response to a request the definition does not describe: the
      # request side is where that is refused, so it passes, and the
      # execution says it was not checked.
      {:unchecked, reason} ->
        {:ok, [], %{validated: false, unchecked: reason},
         %{outputs: %{"valid" => true, "errors" => []}}}

      {:invalid, status, message, errors, key} ->
        entries = error_entries(errors)
        values = %{"valid" => false, "errors" => entries}

        case opts.on_invalid do
          :continue ->
            {:ok, [], %{validated: false, errors: length(errors), operation: key},
             %{outputs: values}}

          :fail ->
            {:error, "validation", message, %{status: status, outputs: values}}
        end
    end
  end

  defp outcome(_inputs, %{definition: {:name, name}}, _context, side) do
    Logger.error("Validate API definition ran with API definition #{name} not read by the host")
    message = "API definition #{name} was not read; the #{side} could not be checked"
    # The proxy's fault, not the client's: fails closed, as on a response.
    {:invalid, 502, message, [%{"path" => "", "message" => message}], nil}
  end

  defp outcome(inputs, opts, context, side) do
    definition = opts.definition

    with {:ok, method} <- read(inputs, %{in: :method}, "method"),
         {:ok, path} <- read(inputs, %{in: :url, name: "path"}, "path"),
         {:found, {:ok, operation, path_params}} <-
           {:found, Check.find(definition, method, path, find_opts(side))} do
      {errors, unchecked, unread} =
        errors(inputs, opts, context, side, operation, method, path_params)

      case errors do
        [] ->
          {:valid, operation.key, unchecked}

        errors ->
          message =
            truncate(
              "the #{side} does not match API definition #{definition.name} " <>
                "(#{operation.key}): " <> summary(errors)
            )

          # A body the host could not hold or read is its fault, not the
          # client's: 502 when that is all that failed.
          status = if errors == unread, do: 502, else: failure_status(side)
          {:invalid, status, message, errors, operation.key}
      end
    else
      {:found, {:error, _status, reason}} when side == :response ->
        {:unchecked, "no operation of API definition #{definition.name}: #{reason}"}

      {:found, {:error, status, reason}} ->
        message =
          truncate("the #{side} does not match API definition #{definition.name}: #{reason}")

        {:invalid, status, message, [%{"path" => "operation", "message" => reason}], nil}

      {:error, reason} ->
        message = "the #{side} could not be checked: #{reason}"
        {:invalid, 502, message, [%{"path" => "", "message" => message}], nil}
    end
  end

  defp find_opts(:response), do: [outside_base: :as_is]
  defp find_opts(:request), do: []

  defp failure_status(:request), do: 400
  defp failure_status(:response), do: 502

  # A body that could not be checked is one error among the others: the
  # rest of the message is still checked, without the body.
  defp errors(inputs, opts, context, :request, operation, _method, path_params) do
    {checks, body, body_errors} = body_checks(inputs, opts, context, :request)

    errors =
      body_errors ++
        Check.request_errors(operation, checks, %{
          path_params: path_params,
          query: optional(inputs, %{in: :url, name: "query"}, MapSet.member?(checks, "query")),
          headers: headers(inputs, opts, :request_headers),
          body: body
        })

    {errors, nil, body_errors}
  end

  defp errors(inputs, opts, context, :response, operation, method, _path_params) do
    case read(inputs, %{in: :response_status}, "response status") do
      {:ok, status} ->
        {checks, body, body_errors} = body_checks(inputs, opts, context, :response)

        response = %{
          method: String.upcase(method),
          status: status,
          headers: headers(inputs, opts, :response_headers),
          body: body
        }

        {body_errors ++ Check.response_errors(operation, checks, response),
         Check.unchecked_body(operation, checks, response), body_errors}

      {:error, reason} ->
        {[%{"path" => "", "message" => reason}], nil, []}
    end
  end

  # The checks to run, the body for them, and the error when the body
  # could not be read: then the body check is left out of the checks.
  defp body_checks(inputs, opts, context, side) do
    case body(inputs, opts, context, side) do
      {:ok, body} -> {opts.checks, body, []}
      errors when is_list(errors) -> {MapSet.delete(opts.checks, "body"), nil, errors}
    end
  end

  # The body when the step checks it, nil otherwise or when the message has
  # none (`context.body_absent?`: the operation then says whether one was
  # required); a body the host could not hold (`context.unheld`) is an
  # error, not an empty body.
  defp body(inputs, opts, context, side) do
    cond do
      not MapSet.member?(opts.checks, "body") ->
        {:ok, nil}

      Map.get(context, :body_absent?) == true ->
        {:ok, nil}

      is_binary(Map.get(context, :unheld)) ->
        [
          %{
            "path" => "body",
            "message" => "the #{side} body could not be checked: #{context.unheld}"
          }
        ]

      true ->
        case Inputs.read(inputs, own_body(side)) do
          {:ok, body} when is_binary(body) ->
            {:ok, body}

          :missing ->
            {:ok, nil}

          {:error, reason} ->
            Logger.error("Validate API definition could not read the #{side} body: #{reason}")
            [%{"path" => "body", "message" => "the #{side} body could not be read: #{reason}"}]

          _other ->
            [%{"path" => "body", "message" => "the #{side} body could not be read"}]
        end
    end
  end

  defp headers(inputs, opts, kind) do
    if MapSet.disjoint?(opts.checks, MapSet.new(~w(headers body))) do
      %{}
    else
      case Inputs.read(inputs, %{in: kind, name: nil}) do
        {:ok, %Jason.OrderedObject{values: values}} -> by_name(values)
        {:ok, %{} = map} -> by_name(map)
        _missing -> %{}
      end
    end
  end

  # Lower-cased names to every value each was sent with, in order: a
  # header sent twice keeps both.
  defp by_name(pairs) do
    pairs
    |> Enum.flat_map(fn {name, value} ->
      for value <- List.wrap(value), do: {String.downcase(to_string(name)), to_string(value)}
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp optional(_inputs, _location, false), do: nil

  defp optional(inputs, location, true) do
    case Inputs.read(inputs, location) do
      {:ok, value} when is_binary(value) -> value
      _missing -> nil
    end
  end

  defp read(inputs, location, what) do
    case Inputs.read(inputs, location) do
      {:ok, value} ->
        {:ok, value}

      other ->
        Logger.error(
          "Validate API definition could not read the request #{what}: #{inspect(other)}"
        )

        {:error, "the request #{what} could not be read"}
    end
  end

  defp summary(errors) do
    shown =
      errors
      |> Enum.take(@shown_errors)
      |> Enum.map_join("; ", fn %{"path" => path, "message" => message} ->
        if path == "", do: message, else: "#{path}: #{message}"
      end)

    case length(errors) - @shown_errors do
      left when left > 0 -> shown <> "; … and #{left} more"
      _none -> shown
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
          "path" => to_string(error["path"]),
          "message" => truncate(to_string(error["message"]), @max_error_message_bytes)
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
  def editor, do: AlterneraProxy.Plugins.ValidateApi.Editor

  @impl true
  def settings_schema do
    [
      %{
        key: "direction",
        type: :enum,
        required: true,
        values: @directions,
        description: "The message the step checks, and so the one phase it runs in."
      },
      %{
        key: "api_definition",
        type: :string,
        required: true,
        configurable: false,
        api_definition: true,
        description:
          "The name of an API definition on the APIs tab. Which of its versions the step checks against is api_definition_version."
      },
      %{
        key: "api_definition_version",
        type: :string,
        required: false,
        configurable: false,
        description:
          "The release of the API definition the step checks against: a version range (^1.4, ~1.4.2, 1.x, or an exact 1.4.0) picks the highest release it matches; draft, or none, reads the definition as it is stored. A pipeline release pins the stored definition a draft link reads, or refuses it when the tenant requires released API definitions. Under release control, live traffic picks among the releases made before the active pipeline release went live."
      },
      check("path", "On a request: the operation's path parameters."),
      check("query", "On a request: the operation's query parameters."),
      check(
        "headers",
        "The operation's header parameters on a request, the response's declared headers on a response."
      ),
      check(
        "body",
        "The body against the operation's request body, or the response's content, by its Content-Type."
      ),
      check(
        "status",
        "On a response: that the definition gives a response for its status (exact, class such as 2XX, or default)."
      ),
      %{
        key: "on_invalid",
        type: :enum,
        required: false,
        configurable: false,
        values: @on_invalid,
        description:
          "What a mismatch is: `fail` (default) fails the step with type validation, the To rows' values on the error (error.outputs); `continue` writes valid false and the errors and goes on."
      },
      %{
        key: "request_check",
        label: "Request check",
        type: :enum,
        required: false,
        configurable: :only,
        configurable_on: :request,
        skips: ["skip"],
        values: @run_or_skip,
        description:
          "Turns request checks off or on for the requests this Configuration step matches. `skip`: the Validate API steps that check the request (in Before, or in an Implementation) do not run, so nothing is checked, a request the definition does not have goes on, and no request body is held for them. `run` (default): they run. Response checks are not affected (response_check)."
      },
      %{
        key: "response_check",
        label: "Response check",
        type: :enum,
        required: false,
        configurable: :only,
        configurable_on: :response,
        skips: ["skip"],
        values: @run_or_skip,
        description:
          "Turns response checks off or on for the requests this Configuration step matches. `skip`: the Validate API steps that check the response (in After) do not run, so nothing is checked and no response body is held for them. `run` (default): they run. Request checks are not affected (request_check)."
      },
      Targets.schema_field(
        outputs(),
        "`valid` is true or false; `errors` a list of {path, message} (at most #{@max_errors}), empty when valid."
      )
    ]
  end

  defp check(key, description),
    do: %{
      key: key,
      type: :boolean,
      required: false,
      configurable: false,
      description: description <> " Checked unless false."
    }

  @impl true
  def describe(%{"api_definition" => name, "direction" => "response"} = settings)
      when is_binary(name),
      do: "Checks the response against API definition #{name}#{version_text(settings)}"

  def describe(%{"api_definition" => name} = settings) when is_binary(name),
    do: "Checks the request against API definition #{name}#{version_text(settings)}"

  def describe(_settings), do: "Checks the message against an API definition"

  defp version_text(%{"api_definition_version" => version}) when is_binary(version) do
    case String.trim(version) do
      "" -> " (draft)"
      version -> " #{version}"
    end
  end

  defp version_text(_settings), do: " (draft)"

  # The statuses a request mismatch answers with (`failure_status/1`, and
  # the 404 and 405 an operation lookup gives), declared so the error
  # answer keeps them; on a response it is 502, any failure's default, so
  # nothing to declare (and an API's drift lists no answer for it).
  @request_statuses [400, 404, 405]

  @impl true
  def raises(%{"direction" => direction}) when direction in ["request", "answer"],
    do: Enum.map(@request_statuses, &{"validation", &1})

  def raises(_settings), do: ["validation"]
end
