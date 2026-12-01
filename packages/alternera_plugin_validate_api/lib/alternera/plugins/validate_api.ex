defmodule Alternera.Plugins.ValidateApi do
  @moduledoc """
  Checks its section's message against one of the tenant's API
  definitions (an OpenAPI document on the APIs tab) and fails with type
  `validation` when it does not hold, as Validate JSON does for one
  schema.

      %{"api_definition" => "Orders API", "headers" => false}

  In Before (or an Implementation of own steps) it checks the request: the
  operation its method and path reach under the definition's base path,
  then that operation's path, query, header and cookie parameters and its
  request body, each check on unless its setting is `false` (`path`,
  `query`, `headers`, `cookies`, `body`). In After it checks the response of the request's
  operation: that the definition gives its status (`status`), its declared
  headers (`headers`) and its body (`body`). `Alternera.Plugins.ValidateApi.Check`
  says how.

  ## Two runs: the head, then the body

  A step that checks the body runs twice (`checks_head: true`): in its
  side's head phase, at its place among the head steps, it finds the
  operation and checks what the head holds (the path, query, header and
  cookie parameters on a request; the status and the declared headers on
  a response), and in the body phase it checks the body. So a request whose
  head does not match fails before the head steps after it run, as its
  place says, although the body arrives later. The head run hands the
  body run the operation it found and the errors it kept (`carry`, read
  back as `context.carried`): the body run checks the body against that
  operation, whatever a later head step did to the path, and writes the
  outputs of both runs. A head mismatch under `on_invalid` `fail` ends
  the walk there; under `continue` the head run writes nothing and the
  body run reports the head's errors with the body's. A step that does
  not check the body runs once, on the head. In a catch, On error or a
  For each, where a step runs in one phase alone (`context.one_phase?`),
  it checks the head alone on the head and everything in the body phase.
  A body run without a carry (after a head run that failed under the
  step's error policy `continue`) checks everything, as a single run
  would.

  The definition is read when the pipeline is prepared, not while it
  runs: `api_definition` is marked `api_definition: true`
  (`Alternera.Plugin.schema_field`), so the host hands `init/1` the
  definition compiled. With no `api_definition_version` (the usual case)
  the step follows the definition's versions: traffic in an environment that follows saves and
  pipeline tests read the Draft (the definition as stored), live traffic
  the Live version (the Active version the active pipeline release
  recorded under release control, the Active version at once without; for
  a definition with no Active version, the revision the traffic reads:
  the stored one, or the active pipeline release's pin under release
  control). `api_definition_version` is a rare override: a version range
  (`^1.4`) reads the release it picks, `draft` the revision the traffic
  reads, which a pipeline release refuses. Where no tenant is at hand (a
  save's checks, the editor) `init/1` sees the name and checks the rest.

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
  no body for it. `skip_head` leaves the head run out (`skips_head`): the
  body run checks the body alone, and a message the definition has no
  operation for passes unchecked. `skip_body` leaves the body run out
  (`skips_body`): the head run checks the head, the media type with it,
  and writes the outputs, and the proxy holds no body for the step. Either
  run says in its summary what it checked, what it skipped and which
  setting skipped it (`checked`, `left_out`, `left_out_by`); `valid` then
  covers the part checked. Each reaches only its own
  side's steps.
  """

  use Alternera.Plugin,
    id: "validate_api",
    docs: "../../../docs/validate_api.md",
    guide: "../../../docs/guide.md",
    name: "Validate API definition",
    description:
      "Checks the request (in Before) or the response (in After) against an API definition from the APIs tab: the operation, its parameters, headers and body. A mismatch fails the step with type validation, or, with On mismatch: Continue, is written as valid false and the list of errors.",
    directional: true,
    body_required: true,
    runs_bodiless: true,
    checks_head: true,
    json_doc: true

  require Logger

  alias Alternera.Plugin.Host
  alias Alternera.Plugin.Inputs
  alias Alternera.Plugin.JsonDoc
  alias Alternera.Plugin.Location
  alias Alternera.Plugin.Targets
  alias Alternera.Plugins.ValidateApi.Check

  @request_checks ~w(path query headers cookies body)
  @response_checks ~w(status headers body)
  @keys ~w(direction api_definition api_definition_version on_invalid targets) ++
          ~w(request_check response_check) ++
          Enum.uniq(@request_checks ++ @response_checks)
  @on_invalid ~w(fail continue)
  @run_or_skip ~w(run skip skip_head skip_body)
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
         left_out = left_out(settings, direction),
         {:ok, definition} <- definition(Map.get(settings, "api_definition")),
         {:ok, on_invalid} <- on_invalid(Map.get(settings, "on_invalid")),
         :ok <- run_or_skip(settings, "request_check"),
         :ok <- run_or_skip(settings, "response_check"),
         {:ok, rows} <- rows(settings, access) do
      {:ok,
       %{
         direction: direction,
         definition: definition,
         checks: without(checks, left_out),
         left_out: left_out,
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
        {:ok, settings |> on(own) |> with_media_type()}
    end
  end

  defp on(settings, own), do: MapSet.new(for key <- own, Map.get(settings, key, true), do: key)

  # The media type is the head's part of the body check (`media_type`, no
  # setting of its own): it goes with `body`, and the head run checks it.
  defp with_media_type(checks) do
    if MapSet.member?(checks, "body"), do: MapSet.put(checks, "media_type"), else: checks
  end

  # The run a Configuration step left out (`skip_head`, `skip_body`), by
  # the field of the step's side; the runner does not run it, and the
  # other run checks the rest.
  defp left_out(settings, direction) do
    key = if direction == :request, do: "request_check", else: "response_check"

    case Map.get(settings, key) do
      "skip_head" -> :head
      "skip_body" -> :body
      _run_or_none -> nil
    end
  end

  defp without(checks, nil), do: checks
  defp without(checks, :body), do: MapSet.delete(checks, "body")

  defp without(checks, :head),
    do: MapSet.intersection(checks, MapSet.new(["body", "media_type"]))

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
        description:
          "Whether the message matched the API definition: true or false; under skip_head or skip_body, the part checked",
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
  @impl Alternera.Plugin
  def signature(settings, derived) do
    side = Location.phase_side(derived.direction || :request)
    settings = if is_map(settings), do: settings, else: %{}
    on? = &(Map.get(settings, &1, true) != false)

    reads =
      [%{in: :method}, %{in: :url, name: "path"}] ++
        side_reads(side, on?) ++
        if(on?.("headers") or on?.("body") or (side == :request and on?.("cookies")),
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

    case run(opts, context) do
      :head -> head_run(inputs, opts, context, side)
      :head_alone -> answer(head_alone(outcome(inputs, head_only(opts), context, side)), opts)
      {:body, carried} -> answer(body_outcome(inputs, opts, context, side, carried), opts)
      :whole -> inputs |> outcome(opts, context, side) |> answer(opts) |> mark_left_out(opts)
    end
  catch
    # The body read whole for a schema that does not split (`whole_text/3`)
    # found no room for it: the application's load, answered as it answers
    # its own; or the read and check passed the heap limit for the body.
    {__MODULE__, :refused, kind, message} ->
      {type, extras} = Map.pop!(Host.claim_refusal(kind, Map.get(context, :phase)), :type)
      {:error, type, "the body could not be checked: #{message}", extras}

    {__MODULE__, :memory_limit, message} ->
      {:error, "memory_limit", message, %{}}
  end

  # A run a Configuration step left the other one out of says so in its
  # summary, as a head run does (`checked`), with the part it did not
  # check and the setting that left it out: a head-only check in
  # production reads apart from a full one.
  defp mark_left_out({:ok, changes, summary, extra}, %{left_out: part} = opts)
       when part in [:head, :body] do
    checked = if part == :body, do: "head", else: "body"

    marked =
      Map.merge(summary, %{
        checked: checked,
        left_out: Atom.to_string(part),
        left_out_by: "#{check_field(opts)}: skip_#{part}"
      })

    {:ok, changes, marked, extra}
  end

  defp mark_left_out(result, _opts), do: result

  defp check_field(%{direction: :response}), do: "response_check"
  defp check_field(_request), do: "request_check"

  # Which run this is (`checks_head: true`): the head run of a step that
  # checks the body, the body run that follows it with what it carried, or
  # a whole run, which checks everything at once (a step that checks no
  # body, one whose head run was left out). In a catch, On error or a
  # For each a step runs in one phase alone (`one_phase?`): on
  # the head it checks the head and writes the outputs itself, as no body
  # run follows, and in the body phase it checks everything.
  defp run(opts, context) do
    head? = Map.get(context, :phase) in [:request, :response]

    cond do
      head? and MapSet.member?(opts.checks, "body") and Map.get(context, :one_phase?) == true ->
        :head_alone

      head? and MapSet.member?(opts.checks, "body") ->
        :head

      Map.has_key?(context, :carried) and Map.get(context, :one_phase?) != true ->
        {:body, context.carried}

      true ->
        :whole
    end
  end

  # On the head alone (a catch, On error or a For each there): valid says
  # so, since the body it would check is not there.
  defp head_alone({:valid, key, _unchecked}),
    do: {:valid, key, "the step ran on the head alone here, so the body was not checked"}

  defp head_alone(outcome), do: outcome

  # The head run checks what the head holds and carries what it found to
  # the body run, which writes the outputs. A mismatch fails here under
  # `fail`; under `continue` its errors go on to the body run, at most as
  # many as the outputs keep, with the count of the rest.
  defp head_run(inputs, opts, context, side) do
    case outcome(inputs, head_only(opts), context, side) do
      {:valid, key, _unchecked} ->
        {:ok, [], %{checked: "head", operation: key},
         %{carry: %{operation: key, errors: [], more: 0}}}

      {:unchecked, reason} ->
        {:ok, [], %{checked: "head", unchecked: reason}, %{carry: %{unchecked: reason}}}

      {:invalid, _status, _message, errors, key} = invalid ->
        case opts.on_invalid do
          :continue ->
            {:ok, [], %{checked: "head", errors: length(errors), operation: key},
             %{
               carry: %{
                 operation: key,
                 errors: Enum.take(errors, @max_errors),
                 more: max(length(errors) - @max_errors, 0)
               }
             }}

          :fail ->
            answer(invalid, opts)
        end
    end
  end

  defp head_only(opts), do: %{opts | checks: MapSet.delete(opts.checks, "body")}

  # The execution names the version of the API it checked against
  # (`api_version`: the release's, or "draft" for the stored definition).
  defp answer(outcome, opts), do: outcome |> answer_outcome(opts) |> with_version(opts)

  defp with_version({:ok, sets, %{} = details, extra}, opts),
    do: {:ok, sets, Map.put(details, :api_version, api_version(opts)), extra}

  # A failure's map takes only the SDK's keys: the version goes in the
  # failed step's own summary.
  defp with_version({:error, type, message, %{} = extra}, opts),
    do:
      {:error, type, message,
       Map.update(
         extra,
         :summary,
         %{api_version: api_version(opts)},
         &Map.put(&1, :api_version, api_version(opts))
       )}

  defp api_version(%{definition: %{version: version}}) when is_binary(version), do: version
  defp api_version(_opts), do: "draft"

  defp answer_outcome(outcome, opts) do
    case outcome do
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
        answer_invalid(status, message, errors, key, 0, opts)

      {:invalid, status, message, errors, key, more} ->
        answer_invalid(status, message, errors, key, more, opts)
    end
  end

  # `more`: errors the head run counted but did not carry.
  defp answer_invalid(status, message, errors, key, more, opts) do
    entries = error_entries(errors, more)
    values = %{"valid" => false, "errors" => entries}

    case opts.on_invalid do
      :continue ->
        {:ok, [], %{validated: false, errors: length(errors) + more, operation: key},
         %{outputs: values}}

      :fail ->
        {:error, "validation", message, %{status: status, outputs: values}}
    end
  end

  # The body run after a head run: the body against the operation the head
  # run found, its errors after the head's.
  defp body_outcome(_inputs, _opts, _context, _side, %{unchecked: reason}),
    do: {:unchecked, reason}

  # A head run that found no operation, under `continue`: its errors are
  # the step's, and there is no operation to check the body against.
  defp body_outcome(_inputs, opts, _context, side, %{operation: nil} = carried) do
    message = "the #{side} does not match API definition #{definition_name(opts)}"
    {:invalid, failure_status(side), message, carried.errors, nil, carried.more}
  end

  defp body_outcome(inputs, %{definition: %{} = definition} = opts, context, side, carried) do
    case Check.operation(definition, carried.operation) do
      nil ->
        Logger.error(
          "Validate API definition: the operation #{carried.operation} its head run found " <>
            "is not in API definition #{definition.name}; checking the whole #{side}"
        )

        outcome(inputs, opts, context, side)

      operation ->
        body_opts = %{opts | checks: MapSet.intersection(opts.checks, MapSet.new(["body"]))}

        case body_errors(inputs, body_opts, context, side, operation) do
          {:error, reason} ->
            {:invalid, 502, "the #{side} could not be checked: #{reason}",
             [%{"path" => "", "message" => reason}], operation.key}

          {body_errors, unchecked, unread} ->
            # Head errors are carried only under `continue`, where nothing
            # fails, so the status is the body's own. A media type the head
            # run refused, the body check finds again: once is enough.
            case Enum.uniq(carried.errors ++ body_errors) do
              [] ->
                {:valid, operation.key, unchecked}

              errors ->
                status = if errors == unread, do: 502, else: failure_status(side)

                {:invalid, status, mismatch(side, definition, operation, errors), errors,
                 operation.key, carried.more}
            end
        end
    end
  end

  defp body_outcome(inputs, opts, context, side, _carried),
    do: outcome(inputs, opts, context, side)

  defp definition_name(%{definition: %{name: name}}), do: name
  defp definition_name(%{definition: {:name, name}}), do: name

  defp body_errors(inputs, opts, context, side, operation) do
    with {:ok, method} <- read(inputs, %{in: :method}, "method") do
      errors(inputs, opts, context, side, operation, method, %{})
    end
  end

  defp mismatch(side, definition, operation, errors) do
    truncate(
      "the #{side} does not match API definition #{definition.name} " <>
        "(#{operation.key}): " <> summary(errors)
    )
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
          message = mismatch(side, definition, operation, errors)

          # A body the host could not hold or read is its fault, not the
          # client's: 502 when that is all that failed.
          status = if errors == unread, do: 502, else: failure_status(side)
          {:invalid, status, message, errors, operation.key}
      end
    else
      {:found, {:error, _status, reason}} when side == :response ->
        {:unchecked, "no operation of API definition #{definition.name}: #{reason}"}

      # A Configuration step left the head run out: finding the operation
      # is the head's check, so a message without one passes.
      {:found, {:error, _status, reason}} when opts.left_out == :head ->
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
          body: body,
          body_declared?: Map.get(context, :body_declared?)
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
        held_body(inputs, context, side)
    end
  end

  @doc """
  Whether the step reads its body through the body's JSON document
  (`use Alternera.Plugin`'s `json_doc:`): one that checks the body.
  A body held in a file, or as a document a step before kept, is then
  checked against its schema piece by piece
  (`JsonSchema.validate_doc/2`), and read whole only for a schema that
  cannot be split at its root.
  """
  @spec json_doc?(map()) :: boolean()
  def json_doc?(%{checks: checks}), do: MapSet.member?(checks, "body")
  def json_doc?(_opts), do: false

  # For a body the runner handed unread (one held in a file, or a document
  # a step edited over one): `{:doc, doc, whole}` when it opens as JSON,
  # `whole` the check of its text for a schema that does not split
  # (`Check`, `whole_text/3`), or `:not_json`, which `Check` judges by its
  # media type without reading it. A body in memory is read as it is.
  defp held_body(inputs, context, side) do
    own = own_body(side)

    with %{view: %{} = view} <- context,
         true <- through_doc?(Map.get(view, own.in)) do
      case Inputs.json_doc(inputs, own) do
        {:ok, doc} ->
          {:ok, {:doc, doc, &whole_text(inputs, side, &1)}}

        {:error, "the body is not JSON"} ->
          {:ok, :not_json}

        {:error, reason} ->
          Logger.error("Validate API definition could not read the #{side} body: #{reason}")
          [%{"path" => "body", "message" => "the #{side} body could not be read: #{reason}"}]
      end
    else
      _in_memory -> read_body(inputs, side)
    end
  end

  defp through_doc?(%JsonDoc{}), do: true
  defp through_doc?({:file, _path, size}), do: size > 0
  defp through_doc?(_body), do: false

  # `check` (the body's text to its errors) run with the text read whole,
  # claimed and in a process under the heap limit for it
  # (`Inputs.with_text/3`): the runner accounted for none of it. A refused
  # claim or the heap limit ends the step (`call/3`).
  defp whole_text(inputs, side, check) do
    case Inputs.with_text(inputs, own_body(side), check) do
      {:ok, errors} ->
        errors

      :missing ->
        [%{"path" => "body", "message" => "the #{side} body could not be read"}]

      {:error, {:claim_refused, kind, message}} ->
        Logger.warning("Validate API definition could not claim the #{side} body: #{message}")
        throw({__MODULE__, :refused, kind, message})

      {:error, {:memory_limit, message}} ->
        throw({__MODULE__, :memory_limit, message})

      {:error, reason} ->
        Logger.error("Validate API definition could not read the #{side} body: #{reason}")
        [%{"path" => "body", "message" => "the #{side} body could not be read: #{reason}"}]
    end
  end

  defp read_body(inputs, side) do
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

  defp headers(inputs, opts, kind) do
    if MapSet.disjoint?(opts.checks, MapSet.new(~w(headers cookies body media_type))) do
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
  # more saying how many were left out (`more` of them counted elsewhere,
  # by a head run that did not carry them).
  defp error_entries(errors, more) do
    entries =
      errors
      |> Enum.take(@max_errors)
      |> Enum.map(fn error ->
        %{
          "path" => to_string(error["path"]),
          "message" => truncate(to_string(error["message"]), @max_error_message_bytes)
        }
      end)

    case length(errors) - @max_errors + more do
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
  def editor, do: Alternera.Plugins.ValidateApi.Editor

  @impl true
  def settings_schema do
    [
      %{
        key: "direction",
        type: :enum,
        required: true,
        values: @directions,
        description:
          "The message the step checks: its head where the step stands among the head steps, its body in the body phase."
      },
      %{
        key: "api_definition",
        type: :string,
        required: true,
        configurable: false,
        api_definition: true,
        description:
          "The name of an API definition on the APIs tab. Traffic in an environment that follows saves and pipeline tests check against its draft (the definition as stored); live traffic against its Active version: under release control the one the active pipeline release recorded, without release control the Active version as soon as it is made active. api_definition_version overrides this."
      },
      %{
        key: "api_definition_version",
        type: :string,
        required: false,
        configurable: false,
        description:
          "Rarely given: the step's own version of the API definition, in place of following its Active version. A version range (^1.4, ~1.4.2, 1.x, or an exact 1.4.0) picks the highest release it matches (under release control, live traffic picks among the releases made before the active pipeline release went live); draft reads the definition as it is stored, which a pipeline release refuses. Empty, the step follows the definition: its draft for traffic in an environment that follows saves and pipeline tests, its Active version for live traffic."
      },
      check("path", "On a request: the operation's path parameters."),
      check("query", "On a request: the operation's query parameters."),
      check(
        "headers",
        "The operation's header parameters on a request, the response's declared headers on a response."
      ),
      check(
        "cookies",
        "On a request: the operation's cookie parameters, read from the Cookie header."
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
        skips_head: ["skip_head"],
        skips_body: ["skip_body"],
        values: @run_or_skip,
        description:
          "Turns request checks off or on for the requests this Configuration step matches. `skip`: the Validate API steps that check the request (in Before, or in an Implementation) do not run, so nothing is checked, a request the definition does not have goes on, and no request body is held for them. `skip_head`: they check the request body only, and a request the definition does not have goes on. `skip_body`: they check the request head only (the operation, path, query, headers and Content-Type), and no request body is held for them. `run` (default): they run. Response checks are not affected (response_check)."
      },
      %{
        key: "response_check",
        label: "Response check",
        type: :enum,
        required: false,
        configurable: :only,
        configurable_on: :response,
        skips: ["skip"],
        skips_head: ["skip_head"],
        skips_body: ["skip_body"],
        values: @run_or_skip,
        description:
          "Turns response checks off or on for the requests this Configuration step matches. `skip`: the Validate API steps that check the response (in After) do not run, so nothing is checked and no response body is held for them. `skip_head`: they check the response body only. `skip_body`: they check the response head only (the status, headers and Content-Type), and no response body is held for them. `run` (default): they run. Request checks are not affected (request_check)."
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
      "" -> " (Active version)"
      version -> " #{version}"
    end
  end

  defp version_text(_settings), do: " (Active version)"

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
