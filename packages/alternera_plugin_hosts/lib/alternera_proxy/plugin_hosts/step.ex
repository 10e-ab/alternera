defmodule AlterneraProxy.PluginHosts.Step do
  @moduledoc """
  The step a plugin host's plugin runs (`PluginHosts.Kind`): `Plugins.Camel`
  and `Plugins.Command` each `use AlterneraProxy.Plugin` and hand every
  callback here with their `t:t/0`, which names the kind, the step's name
  and the setting that names what the host is asked to run (`"route"` for
  Camel, `"operation"` for a command). Settings, as a Camel step stores
  them:

      %{"host" => "erp",
        "route" => "customer.lookup",
        "inputs" => [%{"name" => "id", "value" => "${path.id}"}],
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "customer"}}]}

  `inputs` are built as a Call step's are (`Plugin.Provisional.Inputs`): each
  named, a `value` template or a `from` location resolved in this exchange.
  They go to the operation as one object, name to value, in the host's
  protocol (`PluginHosts`, moduledoc). A step with destinations
  (`input_destinations?`, Camel) lets each row say where it goes, `as`:
  `field`, a field of that object; `header`, a header of the exchange;
  `property`, an exchange property. A row without `as` is a field, or a
  header when the step has a source; the header and property rows go
  beside the object (the frame's `headers` and `properties`, over HTTP
  `Alternera-Headers` and `Alternera-Properties`). A `source`
  (a location, as a Request step's) is a body sent as it is, with
  `content_type` or, for a whole body, its side's own Content-Type; the
  inputs then travel beside it (`PluginHosts.HttpCall`). Only a host
  over HTTP or HTTPS takes a body: on any other the step fails
  `invalid_input`. A source that is its side's body runs the step in that
  body phase. Input templates take plain variables only (they are
  `:plain` templates, so a save refuses `{{secret.…}}`): a secret an input
  carried would be the route's data. Routes written in the step
  (`definition`) read the tenant's variables and secrets as `{{NAME}}`
  and `{{secret.NAME}}`: the step sends their values beside the text
  (`PluginHosts.Definition`), the host builds the routes with them as
  Camel properties, and both the host and the step take the secrets out of
  the trace, the headers and the errors that come back
  (`Plugin.Secret.scrub/2`). A reference that does not resolve fails the
  step `unresolved_variable` before anything is sent. A call of a route
  of the host's own files has the secrets the host's entry lists
  (`PluginHosts.variables/1`) taken out the same way.

  A step with `answer_headers?` (Camel) also has a keyed `headers` output,
  the answer's headers (`outputs/1`): over the port the reply's
  `values.headers`, over HTTP `Alternera-Answer-Headers`
  (`HttpCall.answer_headers/3`), names lower-cased, as a Request step's
  response headers are.

  The operation's answer is the step's `body` output (`outputs/0`), JSON as
  the host sent it, kept for later steps and written where the To rows
  (`targets`) say; with none it is only kept. Among an Implementation's own
  steps a row to the whole response body makes the answer the response, and
  a JSON answer (a map or a list) makes it `application/json` unless its
  Content-Type already names JSON, as a Call step's result does.

  ## Failures

  The host and the operation are checked when the step runs, not at save:
  hosts are the installation's, start after the pipelines load, and a
  host's catalogue may change with its routes. A failed call keeps its
  kind:

    * `unavailable`: no such host, the tenant may not call it, or none of
      its members is ready; nothing was sent;
    * `timeout`: no answer within the step's time left (the host is told
      to cancel);
    * `connection`: the member died with the call in flight; the operation
      may have run (it is never repeated);
    * `invalid_input`: an input is not JSON (a body that is not UTF-8
      text), the whole is too large for a frame, or the host refuses an
      input's name (a Camel host, a control header's);
    * `operation_failed`: the operation answered with an error; the
      message is the host's type and message (an unknown operation is
      one, `unknown_op`).

  The error carries `outbound_us`, the time spent waiting on the host.

  ## Running

  The step waits on another process, so it runs in a task of its own
  (`run_in_task: true`) that the runner kills at the step's time left; the
  host then cancels the call. It reaches outside the proxy
  (the plugin's `side_effect?/0` is true): in the editor's preview it sends nothing and says
  what it would call, with a `fingerprint` of the host, the operation and
  the resolved input, until it is played. In a provisional request pass it
  sends nothing and asks for the deciding pass, as Request does.

  Camel is shipped; Command is installed only with `:experimental_plugins`
  (`Pipelines.PluginRegistry`).
  """

  @enforce_keys [:plugin, :id, :name, :op_key, :op_noun, :op_description]
  defstruct @enforce_keys ++
              [
                reserved_inputs: [],
                input_destinations?: false,
                answer_headers?: false,
                definitions?: false
              ]

  @typedoc """
  A plugin's step: `plugin`, its module, which is also the hosts' kind;
  `id`, its plugin id (the first part of a call's fingerprint); `name`, the
  step's name in its errors and log lines; `op_key`, the setting that names
  what the host runs, `op_noun` the word for it in messages, and
  `op_description` that setting's description in the schema;
  `reserved_inputs`, the prefixes (lower case) of input names the host
  refuses because they would steer it rather than feed the operation
  (`reserved_input?/2`), none by default; `input_destinations?`, whether
  each input row says where it goes (`as`: a field of the input object, a
  header or a property), which only Camel's exchange has; `answer_headers?`,
  whether the step offers the answer's headers as its keyed `headers`
  output (`outputs/1`), which a Camel host sends with every answer;
  `definitions?`, whether a step may hold the document its operation is in
  (`definition`, `PluginHosts.Definition`): Camel's routes "written here".
  """
  @type t :: %__MODULE__{
          plugin: module(),
          id: String.t(),
          name: String.t(),
          op_key: String.t(),
          op_noun: String.t(),
          op_description: String.t(),
          reserved_inputs: [String.t()],
          input_destinations?: boolean(),
          answer_headers?: boolean(),
          definitions?: boolean()
        }

  require Logger

  alias AlterneraProxy.Plugin.Body
  alias AlterneraProxy.Plugin.Error
  alias AlterneraProxy.Plugin.Inputs
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Provisional.Analysis
  alias AlterneraProxy.Plugin.Provisional.Inputs, as: InputRows
  alias AlterneraProxy.Plugin.Provisional.Outbound
  alias AlterneraProxy.Plugin.Provisional.Reductions
  alias AlterneraProxy.Plugin.Provisional.SavedOutput
  alias AlterneraProxy.Plugin.Secret
  alias AlterneraProxy.Plugin.Targets
  alias AlterneraProxy.PluginHosts
  alias AlterneraProxy.PluginHosts.Definition
  alias AlterneraProxy.PluginHosts.HttpCall
  alias AlterneraProxy.PluginHosts.Pool

  @keys ~w(host inputs source content_type targets target direction)
  # A Try waits this long for the host (`try_call/5`).
  @try_deadline_ms 15_000
  @content_type ~r/\A[A-Za-z0-9!#$&^_.+-]+\/[A-Za-z0-9!#$&^_.+-]+(\s*;[\x20-\x7e]*)?\z/
  @operation ~r/\A[A-Za-z0-9_][A-Za-z0-9_.:\/-]{0,127}\z/
  # The name of a written document's entry: its route's direct name.
  @entry ~r/\A[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}\z/
  # The most a written document holds, here; a host may hold it to less.
  @max_definition_bytes 64 * 1024

  @doc """
  The outputs every plugin host step has: `body`, the operation's answer,
  its default. A step's own are `outputs/1`.
  """
  def outputs do
    [
      %{
        name: "body",
        label: "Answer",
        description: "The operation's answer, JSON as the host sent it",
        kind: :body,
        keyed?: false,
        default?: true
      }
    ]
  end

  @doc """
  The step's outputs (`c:AlterneraProxy.Plugin.outputs/0`): `body`, and for
  a step with `answer_headers?` the keyed `headers`.
  """
  def outputs(%__MODULE__{answer_headers?: true}) do
    outputs() ++
      [
        %{
          name: "headers",
          label: "Headers",
          description:
            "The answer's headers: one by name (any case), or all of them to a variable as an " <>
              "object of lower-case names. The headers the call set come back too unless the " <>
              "route removed them; Camel's and the host's own (Camel…, Alternera…) and values that are not text are left out",
          kind: :headers,
          keyed?: true,
          default?: false
        }
      ]
  end

  def outputs(%__MODULE__{}), do: outputs()

  @doc "Parses a step's settings (`c:AlterneraProxy.Plugin.init/1`)."
  def init(%__MODULE__{} = step, settings) when is_map(settings) do
    access = access(Map.get(settings, "direction"))

    with [] <- Map.keys(settings) -- ([step.op_key | @keys] ++ definition_keys(step)),
         {:ok, host} <- host(settings),
         {:ok, definition} <- definition(step, settings),
         {:ok, operation} <- operation(step, settings, definition),
         {:ok, source} <- source(settings, access),
         {:ok, inputs} <- input_rows(step, Map.get(settings, "inputs"), access, source),
         :ok <- reserved_inputs(step, inputs),
         {:ok, content_type} <- content_type(settings, source),
         {:ok, targets} <- targets(step, settings, access) do
      {:ok,
       %{
         direction: direction(access),
         host: host,
         operation: operation,
         definition: definition,
         inputs: inputs,
         source: source,
         content_type: content_type,
         targets: targets
       }}
    else
      [_ | _] = unknown ->
        {:error, ["#{step.name}: unknown setting(s): #{Enum.join(Enum.sort(unknown), ", ")}"]}

      {:error, message} ->
        {:error, ["#{step.name}: " <> message]}
    end
  end

  def init(%__MODULE__{} = step, _settings),
    do: {:error, ["#{step.name}: settings are an object"]}

  @doc """
  Whether `name` starts with one of the step's `reserved_inputs`, in any
  case: Camel refuses `Camel…`, the names of Camel's control headers, which
  a component reads before the route's own settings (`CamelSqlQuery`
  replaces a camel-sql route's query).
  """
  @spec reserved_input?(t(), String.t()) :: boolean()
  def reserved_input?(%__MODULE__{reserved_inputs: prefixes}, name) when is_binary(name) do
    lower = String.downcase(name)
    Enum.any?(prefixes, &String.starts_with?(lower, &1))
  end

  defp reserved_inputs(step, inputs) do
    inputs
    |> Enum.with_index()
    |> Enum.find_value(:ok, fn {%{name: name}, index} ->
      if reserved_input?(step, name),
        do: {:error, "input #{index}: #{name} is a name the #{step.name} host reserves"}
    end)
  end

  # The rows as `Plugin.Provisional.Inputs` parses them, each with its
  # place in the settings and whether its value is a template (`at`): a
  # stored boolean or number is taken as its text and holds no template.
  # Each says where it goes (`as`, `input_as/3`), which the SDK's parser
  # does not know, so it is taken off the row first.
  defp input_rows(step, stored, access, source) do
    with {:ok, as} <- input_as(step, stored, source),
         {:ok, rows} <- InputRows.parse(without_as(step, stored), access) do
      stored = List.wrap(stored)

      {:ok,
       rows
       |> Enum.with_index()
       |> Enum.map(fn {row, index} ->
         template? = is_binary(get_in(Enum.at(stored, index), ["value"]))

         row
         |> Map.put(:at, if(template?, do: ["inputs", index, "value"]))
         |> Map.put(:as, Enum.at(as, index))
       end)}
    end
  end

  # Where each row goes. A step without destinations has every input a
  # field of the input object (an `as` is an unknown key to the SDK's
  # parser); with them, a row says `field`, `header` or `property`, and
  # without `as` it is a field, or a header when the call has a source: the
  # source is then the body, so a field is refused.
  defp input_as(%{input_destinations?: false}, stored, _source),
    do: {:ok, List.duplicate(:field, length(List.wrap(stored)))}

  defp input_as(_step, stored, source) when is_list(stored) do
    stored
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {row, index}, {:ok, acc} ->
      case row_as(row, source) do
        {:ok, as} -> {:cont, {:ok, [as | acc]}}
        {:error, message} -> {:halt, {:error, "input #{index}: #{message}"}}
      end
    end)
    |> case do
      {:ok, as} -> {:ok, Enum.reverse(as)}
      error -> error
    end
  end

  defp input_as(_step, _stored, _source), do: {:ok, []}

  defp row_as(%{"as" => "field"}, nil), do: {:ok, :field}

  defp row_as(%{"as" => "field"}, _source),
    do: {:error, "as field needs a call without a source: the source is the body"}

  defp row_as(%{"as" => "header"}, _source), do: {:ok, :header}
  defp row_as(%{"as" => "property"}, _source), do: {:ok, :property}

  defp row_as(%{"as" => other}, _source),
    do: {:error, "as is field, header or property, not #{inspect(other)}"}

  defp row_as(_row, nil), do: {:ok, :field}
  defp row_as(_row, _source), do: {:ok, :header}

  defp without_as(%{input_destinations?: true}, stored) when is_list(stored),
    do: Enum.map(stored, fn row -> if is_map(row), do: Map.delete(row, "as"), else: row end)

  defp without_as(_step, stored), do: stored

  defp access("response"), do: :response
  defp access("answer"), do: :answer
  defp access(_request), do: :request

  defp direction(:response), do: :response
  defp direction(_request_or_answer), do: :request

  defp host(settings) do
    case Map.get(settings, "host") do
      host when is_binary(host) ->
        if PluginHosts.name?(host),
          do: {:ok, host},
          else:
            {:error,
             "host #{inspect(host)} is not a host name (lower-case letters, digits, . _ -)"}

      nil ->
        {:error, "host is required"}

      other ->
        {:error, "host must be text, not #{inspect(other)}"}
    end
  end

  defp definition_keys(%{definitions?: true}), do: ["definition"]
  defp definition_keys(_step), do: []

  # The document the operation is in, when the step holds it: text, at most
  # @max_definition_bytes.
  defp definition(%{definitions?: true}, settings) do
    case Map.get(settings, "definition") do
      nil ->
        {:ok, nil}

      text when is_binary(text) ->
        cond do
          String.trim(text) == "" ->
            {:error, "definition is empty: write the routes, or call one on the host"}

          byte_size(text) > @max_definition_bytes ->
            {:error,
             "definition is #{byte_size(text)} bytes, past the #{@max_definition_bytes} a step holds"}

          true ->
            {:ok, text}
        end

      other ->
        {:error, "definition must be text, not #{inspect(other)}"}
    end
  end

  defp definition(_step, _settings), do: {:ok, nil}

  # With a written document the operation is its entry: a route's name.
  defp operation(%{op_key: key, op_noun: noun}, settings, definition) do
    pattern = if definition, do: @entry, else: @operation

    case Map.get(settings, key) do
      op when is_binary(op) ->
        if Regex.match?(pattern, op),
          do: {:ok, op},
          else: {:error, "#{key} #{inspect(op)} is not a #{noun} name"}

      nil ->
        {:error, "#{key} is required"}

      other ->
        {:error, "#{key} must be text, not #{inspect(other)}"}
    end
  end

  defp source(settings, access) do
    case Map.get(settings, "source") do
      nil ->
        {:ok, nil}

      %{} = loc ->
        with {:ok, location} <- Location.parse(loc),
             :ok <- Location.allowed(location, access, :read) do
          {:ok, location}
        else
          {:error, message} -> {:error, "source: #{message}"}
        end

      other ->
        {:error, "source must be a location, not #{inspect(other)}"}
    end
  end

  defp content_type(settings, source) do
    case Map.get(settings, "content_type") do
      nil ->
        {:ok, nil}

      "" ->
        {:ok, nil}

      type when is_binary(type) and is_nil(source) ->
        {:error, "content_type #{inspect(type)} names the type of a source, and there is none"}

      type when is_binary(type) ->
        if Regex.match?(@content_type, type),
          do: {:ok, type},
          else: {:error, "content_type #{inspect(type)} is not a media type (type/subtype)"}

      other ->
        {:error, "content_type must be text, not #{inspect(other)}"}
    end
  end

  defp targets(step, settings, access) do
    case Targets.parse(Map.take(settings, ["targets", "target"]), outputs(step), access) do
      {:ok, rows} -> {:ok, rows}
      {:error, message} -> {:error, "targets: #{message}"}
    end
  end

  ## The step

  # What the schema cannot say: the Content-Type a whole-body source is
  # sent with when the step names none, read from its side's head, the
  # response's Content-Type, which a row to the whole response body reads
  # and sets (`type_write/3`), and the tenant variables and secrets the
  # routes written here read, as templates (secrets allowed: their values
  # go to the host), so a save checks them, an export lists them and a
  # release asks for them. They carry no label: the document's `${…}` are
  # Camel's simple language, not the pipeline's templates.
  @doc "The step's signature (`c:AlterneraProxy.Plugin.signature/2`)."
  def signature(settings, derived) when is_map(settings) do
    source = parsed_location(Map.get(settings, "source"))

    reads =
      if source && whole_body?(source) && blank?(Map.get(settings, "content_type")),
        do: [%{location: content_type_header(source), at: []}],
        else: []

    response_type =
      if Enum.any?(derived.writes, &whole_response_body?(&1.location)),
        do: [%{location: content_type_header(:response_body), at: []}],
        else: []

    %{
      derived
      | reads: derived.reads ++ reads ++ response_type,
        writes: derived.writes ++ response_type,
        templates: derived.templates ++ definition_templates(Map.get(settings, "definition"))
    }
  end

  def signature(_settings, derived), do: derived

  defp definition_templates(text) when is_binary(text) do
    text
    |> Secret.references()
    |> Enum.map(&%{text: &1, at: ["definition"], secrecy: :secret, label: nil})
  end

  defp definition_templates(_none), do: []

  defp parsed_location(%{} = stored) do
    case Location.parse(stored) do
      {:ok, location} -> location
      {:error, _message} -> nil
    end
  end

  defp parsed_location(_other), do: nil

  defp blank?(nil), do: true
  defp blank?(text) when is_binary(text), do: String.trim(text) == ""
  defp blank?(_other), do: false

  defp whole_response_body?(location),
    do: Location.body(location) == :response_body and Map.get(location, :path) == nil

  # In a provisional request pass the step waits for the deciding pass; in
  # a preview it says what it would call; else it calls. A step whose
  # source is its side's body runs in that body phase (its signature reads
  # it), and the body passes through unchanged.
  @doc "Runs the step (`c:AlterneraProxy.Plugin.call/3`)."
  def call(%__MODULE__{} = step, inputs, opts, context) do
    cond do
      Map.get(context, :provisional?) == true ->
        {:ok, [], %{deferred: true, needs_body: true}}

      Map.get(context, :dry_run?) == true ->
        {:ok, [], would_call(step, inputs, opts, context)}

      true ->
        run(step, inputs, opts, context)
    end
  end

  defp run(step, inputs, opts, context) do
    kind = step.plugin

    with {:ok, input} <- input(inputs, opts),
         :ok <- allowed(kind, opts, context),
         {:ok, definition} <- written(kind, opts, Map.get(context, :tenant_id)) do
      started = System.monotonic_time(:microsecond)
      deadline = Map.get(context, :time_left_ms) || 5_000
      # A wait for a member left over from an earlier call is not this one's.
      _ = Pool.take_waited_us()

      cond do
        PluginHosts.http?(kind, opts.host, Map.get(context, :tenant_id)) ->
          with {:ok, body} <- body(inputs, opts) do
            {result, calls, exchanged} =
              HttpCall.call(kind, opts.host, opts.operation, input, body, context, deadline,
                definition: definition
              )

            spent = outside(kind, started)
            result = scrubbed(result, secrets(kind, opts.host, context, definition))

            answered_http(
              step,
              result,
              {calls, exchanged},
              {inputs, opts},
              context,
              {input, body},
              spent
            )
          end

        opts.source != nil ->
          {:error, "invalid_input",
           "plugin host #{opts.host} takes no body: a source needs a host whose protocol is HTTP or HTTPS"}

        true ->
          {fields, extras} = input

          result =
            kind
            |> PluginHosts.call(opts.host, opts.operation, fields,
              deadline_ms: deadline,
              extras: extras,
              definition: definition,
              tenant_id: Map.get(context, :tenant_id)
            )
            |> scrubbed(secrets(kind, opts.host, context, definition))

          answered(step, result, {inputs, opts}, context, input, outside(kind, started))
      end
    end
  end

  @doc """
  Calls the step's operation once with sample values, for the editor's
  Try: `samples` maps an input row's name to the text it sends, `body`
  the sample body when the step sends one. The step's settings must parse
  (`init/2`); its templates are not resolved, its To rows not written, and
  the call goes over the host's port whatever its protocol, so nothing is
  recorded and a body travels as the input (JSON when it parses as JSON).

  Returns `{:ok, %{body, headers, trace, trace_omitted, ms}}` or
  `{:error, %{type, message, …}}`, the host's error object (with `at`,
  `exception`, `status`, `on_purpose` and `trace` when it sent them) or the
  proxy's reason as `type`.
  """
  @spec try_call(t(), map(), %{String.t() => String.t()}, String.t() | nil, String.t() | nil) ::
          {:ok, map()} | {:error, map()}
  def try_call(%__MODULE__{} = step, settings, samples, body, tenant_id) do
    with {:ok, opts} <- try_init(step, settings),
         :ok <- try_allowed(step, opts, tenant_id),
         {:ok, definition} <- try_written(step, opts, tenant_id) do
      {fields, extras} =
        opts.inputs
        |> Enum.reduce(%{}, fn row, acc ->
          put_input(acc, row, Map.get(samples, row.name, ""))
        end)
        |> split(opts.inputs)

      input = if opts.source, do: try_body(body), else: fields
      started = System.monotonic_time(:microsecond)

      result =
        step.plugin
        |> PluginHosts.call(opts.host, opts.operation, input,
          deadline_ms: @try_deadline_ms,
          extras: extras,
          definition: definition,
          tenant_id: tenant_id
        )
        |> scrubbed(secrets(step.plugin, opts.host, %{tenant_id: tenant_id}, definition))

      ms = div(elapsed(started), 1000)

      case result do
        {:ok, values} ->
          {:ok,
           %{
             body: Map.get(values, "body"),
             headers: Map.get(values, "headers") || %{},
             trace: Map.get(values, "trace") || [],
             trace_omitted: Map.get(values, "trace_omitted") || 0,
             ms: ms
           }}

        {:error, {:op_failed, type, message, details}} ->
          Logger.info("#{step.name} try of #{opts.operation} failed: #{type}: #{message}")

          {:error,
           details |> Map.merge(%{"type" => type, "message" => message}) |> Map.put("ms", ms)}

        {:error, reason} ->
          {type, message, _extra} = failure(reason, opts)
          Logger.warning("#{step.name} try of #{opts.operation} failed: #{inspect(reason)}")
          {:error, %{"type" => type, "message" => message, "ms" => ms}}
      end
    end
  end

  @doc """
  Has the host check the document the step holds, without defining it:
  `{:ok, %{diagnostics: [diagnostic], inputs: [%{name, as}]}}`, `:none`
  when there is nothing to check (no document, or a host that takes none
  or is not the tenant's), or `{:error, message}` when the host could not
  check it. A diagnostic is `%{severity: :error | :warning, kind, message,
  line, column}` (line and column nil when unknown). Kind `:routes` is
  the host's: what it refuses, an entry route the document lacks, a route
  the entry never reaches. Kind `:inputs` compares the entry route's
  inputs with the rows (`input_warnings/3`). `inputs` is what the entry
  route reads.
  """
  @spec check(t(), map(), term()) ::
          {:ok, %{diagnostics: [map()], inputs: [map()], routes: [String.t()]}}
          | :none
          | {:error, String.t()}
  def check(%__MODULE__{definitions?: true} = step, settings, tenant_id) when is_map(settings) do
    host = Map.get(settings, "host")
    text = Map.get(settings, "definition")
    entry = Map.get(settings, step.op_key)
    entry = if is_binary(entry) and entry != "", do: entry

    if is_binary(host) and is_binary(text) and String.trim(text) != "" and
         PluginHosts.written_routes?(step.plugin, host, tenant_id) and
         PluginHosts.allowed?(step.plugin, host, tenant_id) do
      checked(step, settings, {host, entry, text}, tenant_id)
    else
      :none
    end
  end

  def check(%__MODULE__{}, _settings, _tenant_id), do: :none

  defp checked(step, settings, {host, entry, text}, tenant_id) do
    # The values the routes read, as a call sends them: a reference that
    # does not resolve is left out, and the host refuses it on its line.
    # Why it did not resolve is the proxy's to say: the host knows only
    # that it is missing.
    {values, unresolved} = Secret.values(step.plugin, "definition", tenant_id, text)

    if unresolved != [] do
      Logger.warning(
        "#{step.name} check on host #{host}: the routes written here do not resolve: " <>
          Enum.join(unresolved, "; ")
      )
    end

    case PluginHosts.check(step.plugin, host, tenant_id, text, entry, values: values) do
      {:ok, checked} ->
        checked = Secret.scrub(checked, values)
        listed = Enum.map(Map.get(checked["inputs"], entry) || [], &listed_input/1)

        diagnostics =
          Enum.map(unresolved, &unresolved_diagnostic/1) ++
            Enum.map(checked["diagnostics"], &diagnostic/1) ++
            if(entry && Map.has_key?(checked["inputs"], entry),
              do: input_warnings(step, settings, listed),
              else: []
            )

        {:ok, %{diagnostics: diagnostics, inputs: listed, routes: checked["routes"] || []}}

      {:error, reason} ->
        reason = Secret.scrub(reason, values)
        Logger.warning("#{step.name} check on host #{host} failed: #{inspect(reason)}")
        {:error, error_text(reason)}
    end
  end

  @doc """
  The step's save warnings (`c:AlterneraProxy.Plugin.save_warnings/2`):
  each diagnostic of `check/3` as text, with `, line N` when it has a line,
  and a host that could not check as one warning.
  """
  @spec save_warnings(t(), map(), term()) :: [String.t()]
  def save_warnings(%__MODULE__{} = step, settings, tenant_id) do
    case check(step, settings, tenant_id) do
      {:ok, %{diagnostics: diagnostics}} ->
        Enum.map(diagnostics, fn d ->
          where = if d.line, do: ", line #{d.line}", else: ""
          "the routes written here#{where}: #{d.message}"
        end)

      :none ->
        []

      {:error, message} ->
        ["the routes written here could not be checked: #{message}"]
    end
  end

  @doc """
  What a route reads against what the step's rows send: a warning for
  each input in `listed` (`%{name, as}`) that no row sends there, and for
  each row whose name the route never reads. With a body, a field the
  route reads is the body's. Without input destinations only names count.
  """
  @spec input_warnings(t(), map(), [map()]) :: [map()]
  def input_warnings(%__MODULE__{} = step, settings, listed) do
    source? = Map.has_key?(settings, "source")

    sent =
      for row <- List.wrap(Map.get(settings, "inputs")),
          is_map(row),
          name = row |> Map.get("name") |> to_string() |> String.trim(),
          name != "",
          do: {name, sent_as(Map.get(row, "as"), source?)}

    names = Enum.map(sent, &elem(&1, 0))
    read = Enum.map(listed, & &1.name)

    missing =
      for %{name: name, as: as} <- listed,
          not sent_there?(step, sent, name, as, source?),
          do: missing_warning(step, sent, name, as)

    unread =
      for name <- Enum.uniq(names),
          name not in read,
          do: warning("the route does not read input #{name}")

    missing ++ unread
  end

  defp sent_there?(%{input_destinations?: false}, sent, name, _as, _source?),
    do: Enum.any?(sent, &(elem(&1, 0) == name))

  defp sent_there?(_step, sent, name, as, source?),
    do: {name, as} in sent or (source? and as == "field")

  defp missing_warning(%{input_destinations?: true}, sent, name, as) do
    case Enum.find(sent, &(elem(&1, 0) == name)) do
      {_name, other} ->
        warning("input #{name} goes as a #{other}, but the route reads it as a #{as}")

      nil ->
        warning("the route reads the #{as} #{name}, which no input sends")
    end
  end

  defp missing_warning(_step, _sent, name, _as),
    do: warning("the route reads #{name}, which no input sends")

  defp warning(message),
    do: %{severity: :warning, kind: :inputs, message: message, line: nil, column: nil}

  @doc """
  Where a row sends its input: its `as`, or without one a header when the
  step sends a body (`source?`) and a field when it does not.
  """
  @spec sent_as(term(), boolean()) :: String.t()
  def sent_as(as, _source?) when as in ["field", "header", "property"], do: as
  def sent_as(_as, true), do: "header"
  def sent_as(_as, false), do: "field"

  defp listed_input(%{"name" => name} = input),
    do: %{name: name, as: Map.get(input, "as", "field")}

  # A reference the proxy could not resolve for the tenant, with its reason
  # (missing, out of scope, not decrypted); the host marks its line.
  defp unresolved_diagnostic(message),
    do: %{severity: :error, kind: :routes, message: message, line: nil, column: nil}

  defp diagnostic(d) do
    %{
      severity: if(d["severity"] == "warning", do: :warning, else: :error),
      kind: :routes,
      message: d["message"],
      line: d["line"],
      column: d["column"]
    }
  end

  @doc """
  What a person reads for a host request's failure (a check, a vocabulary,
  a describe): `{:error, reason}` as `PluginHosts` gives it.
  """
  @spec error_text(term()) :: String.t()
  def error_text(reason) when reason in [:not_ready, :host_starting, :host_restarting],
    do: "the host is not ready"

  def error_text(:not_found), do: "the host is not running"
  def error_text(:not_accepted), do: "the host takes no written routes"

  def error_text(:not_allowed),
    do: "the host is not available to this tenant on any node that runs it"

  def error_text(:remote_failed), do: "the node that runs the host failed the request"
  def error_text(:timeout), do: "the host did not answer in time"
  def error_text(:host_busy), do: "the host is busy"
  def error_text(:too_large), do: "the routes are too large to send to the host"

  def error_text(reason) when reason in [:host_down, :host_gone],
    do: "the host stopped"

  def error_text(:host_unavailable), do: "the host could not start"

  def error_text({:op_failed, type, message, _details}), do: "#{type}: #{message}"
  def error_text(_reason), do: "the host's answer could not be read"

  defp try_init(step, settings) do
    case init(step, settings) do
      {:ok, opts} ->
        {:ok, opts}

      {:error, messages} ->
        {:error, %{"type" => "invalid_settings", "message" => Enum.join(messages, "; ")}}
    end
  end

  defp try_allowed(step, opts, tenant_id) do
    if PluginHosts.allowed?(step.plugin, opts.host, tenant_id) do
      :ok
    else
      Logger.warning(
        "#{step.name} try refused: host #{opts.host} is not open to tenant #{inspect(tenant_id)}"
      )

      {:error,
       %{
         "type" => "unavailable",
         "message" => "plugin host #{opts.host} is not available to this tenant"
       }}
    end
  end

  defp try_written(step, opts, tenant_id) do
    case written(step.plugin, opts, tenant_id) do
      {:ok, _definition} = ok -> ok
      {:error, type, message} -> {:error, %{"type" => type, "message" => message}}
    end
  end

  # The step's written document, for the tenant, with the values of the
  # tenant variables and secrets it reads (`Plugin.Secret.values/4`): nil
  # when it calls a route of the host's own, refused on a host that takes
  # none, and `unresolved_variable` when a reference does not resolve.
  defp written(_kind, %{definition: nil}, _tenant_id), do: {:ok, nil}

  defp written(kind, %{definition: text} = opts, tenant_id) do
    if PluginHosts.written_routes?(kind, opts.host, tenant_id) do
      case Secret.values(kind, "definition", tenant_id, text) do
        {values, []} ->
          {:ok, Definition.new(tenant_id, text, values)}

        {_values, [message | _more]} ->
          Logger.warning(
            "#{kind.host_label()} plugin host #{opts.host}: the routes written here do not resolve: #{message}"
          )

          {:error, "unresolved_variable", "the routes written here: #{message}"}
      end
    else
      Logger.warning(
        "#{kind.host_label()} plugin host #{opts.host} takes no written routes; a step holds some"
      )

      {:error, "unavailable",
       "plugin host #{opts.host} takes no written routes: its entry has no written_routes"}
    end
  end

  # What the host answered for a written document, its secret values
  # taken out of everything but the answer's body (the route's output,
  # which a route that puts a secret there means to): the trace, the
  # headers, an error's message and details. The host scrubs them before
  # they leave it; this is the proxy's own guard. Nil passes.
  # A route of the host's files: the secrets its entry lists (none when
  # they do not resolve: the members then hold none newer).
  defp scrubbed(result, secrets) when secrets == %{}, do: result

  defp scrubbed({:ok, %{} = values}, secrets) do
    {:ok,
     Map.new(values, fn
       {"body", body} -> {"body", body}
       {key, value} -> {key, Secret.scrub(value, secrets)}
     end)}
  end

  defp scrubbed({:ok, _body, _content_type} = answered, _secrets), do: answered
  defp scrubbed(failed, secrets), do: Secret.scrub(failed, secrets)

  # What to take out of what the host answered: a written document's values,
  # or for a route of the host's own files the secrets its entry lists.
  defp secrets(_kind, _host, _context, %Definition{values: values}), do: values

  defp secrets(kind, host, context, nil),
    do: PluginHosts.host_secrets(kind, host, Map.get(context, :tenant_id))

  defp try_body(nil), do: ""

  defp try_body(text) do
    case Jason.decode(text) do
      {:ok, json} -> json
      {:error, _not_json} -> text
    end
  end

  # The body sent, as `HttpCall` takes it: nil without a source, else
  # `{body, content_type}`. A whole body goes as the exchange holds it (a
  # handle for a spooled one), with its side's Content-Type unless the step
  # names one; a part of a body, a variable or a step output goes as text
  # when it is text and as JSON otherwise, as a Request step's source does.
  defp body(_inputs, %{source: nil}), do: {:ok, nil}

  defp body(inputs, opts) do
    case Inputs.read(inputs, opts.source) do
      {:ok, value} ->
        {content, type} = sent_body(value, opts, inputs)
        {:ok, {content, opts.content_type || type}}

      :missing ->
        {:ok, {<<>>, opts.content_type || "application/octet-stream"}}

      {:error, reason} ->
        {:error, "invalid_input",
         "the #{Location.describe(opts.source)} cannot be read: #{reason}"}
    end
  end

  # What a source's value is sent as, and its type when the step names none.
  defp sent_body({:file, _path, _size} = held, opts, inputs),
    do: {held, side_type(opts, inputs)}

  defp sent_body({:inline, text}, opts, inputs) when is_binary(text),
    do: sent_body(text, opts, inputs)

  defp sent_body(text, opts, inputs) when is_binary(text) do
    if whole_body?(opts.source),
      do: {text, side_type(opts, inputs)},
      else: {text, "text/plain; charset=utf-8"}
  end

  defp sent_body(value, _opts, _inputs), do: {Jason.encode!(value), "application/json"}

  defp whole_body?(location),
    do: Location.body(location) != nil and Map.get(location, :path) == nil

  # The Content-Type the source's side carries, for a whole body. Read only
  # when the step names none, as its signature declares (`signature/2`).
  defp side_type(%{content_type: type}, _inputs) when is_binary(type), do: type

  defp side_type(%{source: source}, inputs) do
    case whole_body?(source) && Inputs.read(inputs, content_type_header(source)) do
      {:ok, type} when is_binary(type) and type != "" -> type
      _none -> "application/octet-stream"
    end
  end

  # The Content-Type header of a body's side.
  defp content_type_header(%{} = location), do: content_type_header(Location.body(location))

  defp content_type_header(body) do
    headers = if body == :response_body, do: "response_headers", else: "request_headers"
    {:ok, header} = Location.parse(%{"in" => headers, "name" => "Content-Type"})
    header
  end

  defp elapsed(started), do: System.monotonic_time(:microsecond) - started

  # The host's work ran in a process of the operating system, not on the
  # BEAM's schedulers, so the step's reductions leave it out: the call's
  # time, less any wait for a member to start (`Pool.take_waited_us/0`), is
  # noted beside them (`Plugin.Provisional.Reductions.add_outside/2`) under
  # the kind's name ("Camel host"). The whole call is the step's
  # `outbound_us`, which this answers.
  defp outside(kind, started) do
    spent = elapsed(started)
    Reductions.add_outside("#{kind.host_label()} host", max(spent - Pool.take_waited_us(), 0))
    spent
  end

  # Each row's value resolved by its place in the settings, or read from
  # its location; a missing `from` left out, and an empty value left out
  # of a row marked `omit_empty` (`Plugin.Provisional.Inputs`). Bodies a
  # `from` read come whole.
  defp input(inputs, opts) do
    resolved =
      Enum.reduce_while(opts.inputs, {:ok, %{}}, fn row, {:ok, acc} ->
        case input_value(inputs, row) do
          {:ok, value} -> {:cont, {:ok, put_input(acc, row, value)}}
          :missing -> {:cont, {:ok, acc}}
          {:error, reason} -> {:halt, {:error, "input #{row.name}: #{reason}"}}
        end
      end)

    with {:ok, values} <- resolved,
         {:ok, values} <- InputRows.read_bodies(values) do
      {:ok, split(values, opts.inputs)}
    else
      {:error, message} -> {:error, "input_error", message}
    end
  end

  # The resolved values as the call sends them: the input object of the
  # field rows, and the extras of the header and property rows
  # (`"headers"`, `"properties"`, each only when it holds one), which go
  # beside it (`Host.call/4`'s `:extras`, `HttpCall`'s headers).
  defp split(values, rows) do
    as = Map.new(rows, &{&1.name, &1.as})

    Enum.reduce(values, {%{}, %{}}, fn {name, value}, {fields, extras} ->
      case Map.fetch!(as, name) do
        :field -> {Map.put(fields, name, value), extras}
        :header -> {fields, put_in_extra(extras, "headers", name, value)}
        :property -> {fields, put_in_extra(extras, "properties", name, value)}
      end
    end)
  end

  defp put_in_extra(extras, key, name, value),
    do: Map.update(extras, key, %{name => value}, &Map.put(&1, name, value))

  # The call as a preview and a fingerprint see it: the input object alone
  # when nothing goes beside it, so a call of fields only reads as it did.
  defp shown({fields, extras}) when extras == %{}, do: fields
  defp shown({fields, extras}), do: Map.put(extras, "input", fields)

  defp input_value(inputs, %{value: _text, at: [_ | _] = at}),
    do: {:ok, Inputs.resolve(inputs, at)}

  defp input_value(_inputs, %{value: text}), do: {:ok, text}
  defp input_value(inputs, %{from: location}), do: Inputs.read(inputs, location)

  defp put_input(acc, %{omit_empty: true}, value) when value in ["", {:inline, ""}], do: acc
  defp put_input(acc, row, value), do: Map.put(acc, row.name, value)

  defp allowed(kind, opts, context) do
    if PluginHosts.allowed?(kind, opts.host, Map.get(context, :tenant_id)),
      do: :ok,
      else: {:error, "unavailable", "plugin host #{opts.host} is not available to this tenant"}
  end

  defp answered(step, {:ok, values}, {inputs, opts}, context, input, outbound_us) do
    body = Map.get(values, "body")
    content_type = if is_map(body) or is_list(body), do: "application/json"

    summary =
      %{
        call: call_summary(opts),
        fingerprint: fingerprint(step, opts, context, shown(input), nil),
        outbound_us: outbound_us
      }
      |> Map.merge(trace_summary(values))

    headers = if step.answer_headers?, do: frame_headers(step, Map.get(values, "headers"))

    written(step, {body, headers}, content_type, summary, {inputs, opts}, context, fn ->
      frame_record(opts, shown(input), body, headers)
    end)
  end

  defp answered(step, {:error, reason}, {_inputs, opts}, _context, _input, outbound_us) do
    {type, message, extra} = failure(reason, opts)
    Logger.warning("#{step.name} step #{opts.host} #{opts.operation} failed: #{inspect(reason)}")
    {:error, type, message, Map.put(extra, :outbound_us, outbound_us)}
  end

  # Over HTTP the call is an exchange of its own (`HttpCall`): the summary
  # lists it as a Request step's does, so the execution links to it.
  defp answered_http(
         step,
         {:ok, body, content_type},
         {calls, exchanged},
         {inputs, opts},
         context,
         {input, sent},
         outbound_us
       ) do
    summary =
      %{
        call: call_summary(opts),
        calls: calls,
        fingerprint: fingerprint(step, opts, context, shown(input), sent),
        outbound_us: outbound_us
      }
      |> Map.merge(
        exchanged.response.headers
        |> HttpCall.trace(opts.host, opts.operation)
        |> trace_summary()
      )

    headers =
      if step.answer_headers?,
        do: HttpCall.answer_headers(exchanged.response.headers, opts.host, opts.operation)

    written(step, {body, headers}, content_type, summary, {inputs, opts}, context, fn ->
      http_record(exchanged)
    end)
  end

  defp answered_http(
         step,
         {:error, {:op_failed, _type, _message, _details} = reason},
         _exchanged,
         {_inputs, opts},
         _context,
         _input,
         outbound_us
       ) do
    {type, message, extra} = failure(reason, opts)
    Logger.warning("#{step.name} step #{opts.host} #{opts.operation} failed: #{type}: #{message}")
    {:error, type, message, Map.put(extra, :outbound_us, outbound_us)}
  end

  defp answered_http(
         step,
         {:error, type, message},
         _exchanged,
         {_inputs, opts},
         _context,
         _input,
         outbound_us
       ) do
    Logger.warning("#{step.name} step #{opts.host} #{opts.operation} failed: #{type}: #{message}")
    {:error, type, message, %{outbound_us: outbound_us}}
  end

  # The answer is the step's `body` output, which the adapter writes where
  # the To rows say (`Plugin.CallAdapter`); the step writes only the
  # Content-Type that comes with it. `record` is built only when the
  # preview plays the step: on live traffic nothing reads it
  # (`Pipelines.Runner`), and it copies both bodies.
  defp written(step, {body, headers}, content_type, summary, {inputs, opts}, context, record) do
    record = if Map.get(context, :play?) == true, do: record.()
    current = fn -> current_type(inputs) end
    writes = type_write(opts.targets, content_type, current)
    {:ok, writes, summary, %{outputs: output_values(step, body, headers), record: record}}
  end

  defp output_values(%{answer_headers?: true}, body, headers),
    do: %{"body" => body, "headers" => headers || %{}}

  defp output_values(_step, body, _headers), do: %{"body" => body}

  # The answer's headers in a frame reply's values: names lower-cased, a
  # name sent in two cases joined as one (`HttpCall.answer_headers/3`).
  defp frame_headers(_step, nil), do: %{}

  defp frame_headers(step, headers) when is_map(headers) do
    HttpCall.header_object(headers, "#{step.name} answer")
  end

  defp frame_headers(step, other) do
    Logger.warning("#{step.name} answer: headers are not an object: #{inspect(other)}")
    %{}
  end

  defp current_type(inputs) do
    case Inputs.read(inputs, content_type_header(:response_body)) do
      {:ok, type} when is_binary(type) -> type
      _none -> nil
    end
  end

  # An answer written as the whole response body brings its content type
  # to the response; a JSON one leaves a Content-Type that already names
  # JSON of some kind, as a Call step's result does (`Pipelines.Runner`).
  defp type_write(targets, content_type, current) when is_binary(content_type) do
    if Enum.any?(targets, &whole_response_body?(&1.to)) do
      current = current.()

      if json?(content_type) and is_binary(current) and json?(current),
        do: [],
        else: [{content_type_header(:response_body), content_type}]
    else
      []
    end
  end

  defp type_write(_targets, _content_type, _current), do: []

  defp json?(type), do: String.contains?(String.downcase(type), "json")

  # The step's error, `{type, message, extra}`, of a call that failed. The
  # host refused the call before it reached a route (a Camel host, a name
  # of Camel's or the host's own): `invalid_input`.
  defp failure({:op_failed, "invalid_input", message, _details}, _opts),
    do: {"invalid_input", message, %{}}

  # The operation failed on purpose (a Camel route's `AlterneraErrorType`):
  # its own type, message and status, as a Fail step's; the error answer
  # passes the message and status on to the client.
  defp failure({:op_failed, type, message, %{"on_purpose" => true} = details}, opts) do
    if Error.valid_type?(type) do
      extra =
        case Map.get(details, "status") do
          status when is_integer(status) and status in 100..599 -> %{status: status}
          _none -> %{}
        end

      {type, message, extra |> Map.put(:on_purpose, true) |> put_failure_summary(details)}
    else
      Logger.warning(
        "#{call_label(opts)} failed on purpose with #{inspect(type)}, which is not an error type"
      )

      {"operation_failed",
       "#{call_label(opts)} failed with #{inspect(type)}, not an error type (lowercase letters, digits, - and _): #{message}",
       put_failure_summary(%{}, details)}
    end
  end

  # Any other failure of the operation (an exception a route ended with):
  # `operation_failed`, naming the host's type and where it failed.
  defp failure({:op_failed, type, message, details}, _opts) do
    text =
      case Map.get(details, "at") do
        at when is_binary(at) and at != "" -> "#{type} at #{at}: #{message}"
        _none -> "#{type}: #{message}"
      end

    {"operation_failed", text, put_failure_summary(%{}, details)}
  end

  defp failure(:timeout, opts),
    do: {"timeout", "#{call_label(opts)} did not answer in time", %{}}

  defp failure(:host_down, opts),
    do: {"connection", "the plugin host ended with #{call_label(opts)} in flight", %{}}

  defp failure(reason, opts) when reason in [:too_large, :invalid_input],
    do: {"invalid_input", "the input of #{call_label(opts)} cannot be sent (#{reason})", %{}}

  defp failure(:not_allowed, opts),
    do:
      {"unavailable",
       "plugin host #{opts.host} is not available to this tenant on any node that runs it", %{}}

  defp failure(:remote_failed, opts),
    do:
      {"unavailable",
       "the node that runs plugin host #{opts.host} failed #{call_label(opts)}; its log says why",
       %{}}

  defp failure(:invalid_reply, opts),
    do: {"operation_failed", "#{call_label(opts)} answered outside the protocol", %{}}

  defp failure(reason, opts),
    do: {"unavailable", "plugin host #{opts.host} cannot take the call (#{reason})", %{}}

  # What a failure leaves on the step's summary: the operation's trace up
  # to where it failed, and the exception's class.
  defp put_failure_summary(extra, details) do
    summary =
      details
      |> trace_summary()
      |> then(fn summary ->
        case Map.get(details, "exception") do
          exception when is_binary(exception) -> Map.put(summary, :exception, exception)
          _none -> summary
        end
      end)

    if summary == %{}, do: extra, else: Map.put(extra, :summary, summary)
  end

  # A host's trace (`trace` and `trace_omitted` in a reply's values, an
  # error object or the `Alternera-Trace` header) as summary entries: each
  # step a map, kept only when it is one.
  defp trace_summary(%{"trace" => steps} = from) when is_list(steps) do
    summary = %{trace: Enum.filter(steps, &is_map/1)}

    case Map.get(from, "trace_omitted") do
      omitted when is_integer(omitted) and omitted > 0 ->
        Map.put(summary, :trace_omitted, omitted)

      _none ->
        summary
    end
  end

  defp trace_summary(_from), do: %{}

  # The record a preview saves of a played step, in a Request step's shape
  # so the preview shows "the call as saved" the same way: the request as
  # sent and the response as it came (`SavedOutput.copy_body/1`).
  defp http_record(%{request: request, response: response}) do
    %{
      "request" => %{
        "method" => request.method,
        "url" => request.url,
        "headers" => pairs(request.headers),
        "body" => SavedOutput.copy_body(request.body)
      },
      "response" => %{
        "status" => response.status,
        "headers" => pairs(response.headers),
        "body" => SavedOutput.copy_body(response.body),
        "exchange_id" => response.exchange_id
      }
    }
  end

  # A call in frames has no HTTP request: the record names the operation
  # and carries the input and the answer as JSON.
  defp frame_record(opts, input, answer, headers) do
    %{
      "request" => %{
        "method" => "CALL",
        "url" => call_label(opts),
        "headers" => [],
        "body" => SavedOutput.copy_body(record_json(input))
      },
      "response" => %{
        "status" => 200,
        "headers" => pairs(headers || %{}),
        "body" => SavedOutput.copy_body(record_json(answer))
      }
    }
  end

  # A MessagePack answer can hold bytes, which JSON cannot.
  defp record_json(value) do
    case Jason.encode(value) do
      {:ok, json} -> json
      {:error, _not_json} -> inspect(value)
    end
  end

  defp pairs(headers),
    do: Enum.map(headers, fn {name, value} -> [to_string(name), to_string(value)] end)

  # The output the call recorded on live traffic (over a host's HTTP
  # channel, the call is an exchange of its own): the answer as the call
  # got it (`HttpCall.answer/5`), written where the To rows say. The
  # preview uses it for a step that has no saved output, and "Use the
  # recorded call" saves it.
  @doc "The recorded call's output (`c:AlterneraProxy.Plugin.replay_recorded/2`)."
  def replay_recorded(%__MODULE__{} = step, opts, exchange) do
    status = Map.get(exchange, :status_code)
    content_type = recorded_header(exchange, :response_headers, "content-type")

    with {:ok, body} <- recorded_body(exchange, :response),
         {:ok, answer, type} <- replay_answer(status, content_type, body, opts) do
      headers =
        if step.answer_headers?,
          do:
            exchange
            |> Map.get(:response_headers)
            |> header_list()
            |> HttpCall.answer_headers(opts.host, opts.operation)

      values = output_values(step, answer, headers)

      writes =
        Targets.writes(opts.targets, values) ++ type_write(opts.targets, type, fn -> nil end)

      exchange_id = exchange |> Map.get(:id) |> to_string()

      summary =
        %{
          call: call_summary(opts),
          calls: [
            %{
              exchange_id: exchange_id,
              method: "POST",
              url: Map.get(exchange, :url),
              status: status,
              attempt: 1
            }
          ]
        }
        |> Map.merge(
          exchange
          |> Map.get(:response_headers)
          |> header_list()
          |> HttpCall.trace(opts.host, opts.operation)
          |> trace_summary()
        )

      request_body =
        case recorded_body(exchange, :request) do
          {:ok, sent} ->
            sent

          {:error, reason} ->
            Logger.warning("Replaying #{call_label(opts)}: #{reason}; shown as an empty request")
            <<>>
        end

      record =
        http_record(%{
          request: %{
            method: "POST",
            url: Map.get(exchange, :url),
            headers: header_list(Map.get(exchange, :request_headers)),
            body: request_body
          },
          response: %{
            status: status,
            headers: header_list(Map.get(exchange, :response_headers)),
            body: body,
            exchange_id: exchange_id
          }
        })

      {:ok, writes, summary, record}
    end
  end

  defp replay_answer(status, content_type, body, opts) do
    case HttpCall.answer(status, content_type, body, opts.host, opts.operation) do
      {:ok, answer, type} ->
        {:ok, answer, type}

      {:error, type, message} ->
        Logger.warning("Replaying #{call_label(opts)}: the call failed: #{type}: #{message}")
        {:error, "the recorded call failed: #{message}"}

      {:error, {:op_failed, _type, _message, _details} = reason} ->
        {_type, message, _extra} = failure(reason, opts)
        Logger.warning("Replaying #{call_label(opts)}: the call failed: #{message}")
        {:error, "the recorded call failed: #{message}"}
    end
  end

  defp recorded_body(exchange, side) do
    case Outbound.recorded_body(exchange, side) do
      {:ok, body} -> {:ok, body}
      {:error, message} -> {:error, "the recorded #{side} body " <> message}
    end
  end

  defp header_list(headers) when is_map(headers) or is_list(headers),
    do:
      Enum.flat_map(headers, fn {name, value} ->
        Enum.map(List.wrap(value), &{to_string(name), to_string(&1)})
      end)

  defp header_list(_headers), do: []

  defp recorded_header(exchange, key, name) do
    case Map.get(exchange, key) do
      headers when is_map(headers) or is_list(headers) -> Enum.to_list(headers)
      _none -> []
    end
    |> Enum.find_value(fn {key, value} ->
      if String.downcase(to_string(key)) == name,
        do: value |> List.wrap() |> List.first() |> to_string()
    end)
  end

  defp call_label(opts), do: "#{opts.host} #{opts.operation}"

  defp call_summary(opts), do: %{host: opts.host, operation: opts.operation}

  defp would_call(step, inputs, opts, context) do
    with {:ok, input} <- input(inputs, opts),
         {:ok, body} <- body(inputs, opts) do
      %{
        would_call: call_label(opts),
        call: call_summary(opts),
        input: shown(input),
        fingerprint: fingerprint(step, opts, context, shown(input), body)
      }
    else
      {:error, _type, message} ->
        %{
          would_call: "#{call_label(opts)} (#{message})",
          call: call_summary(opts),
          fingerprint: nil
        }
    end
  end

  # The resolved call, for the preview's saved outputs: the same in the dry
  # run and the real one. The input is canonical JSON (keys sorted), so a
  # map's order does not change it; a body counts by its content type and
  # a digest of its bytes.
  defp fingerprint(step, opts, context, input, body) do
    SavedOutput.fingerprint(
      [step.id, opts.host, opts.operation, canonical(input)] ++
        body_digest(body) ++ definition_digest(step, opts, context)
    )
  end

  # A written document counts by its text and the values it reads: a
  # changed route, variable or secret is another call. The hash is keyed,
  # so the values do not show through it.
  defp definition_digest(step, %{definition: text}, context) when is_binary(text) do
    tenant_id = Map.get(context, :tenant_id)
    {values, _unresolved} = Secret.values(step.plugin, "definition", tenant_id, text)
    [Definition.new(tenant_id, text, values).hash]
  end

  defp definition_digest(_step, _opts, _context), do: []

  defp body_digest(nil), do: []

  defp body_digest({content, content_type}) do
    digest =
      content
      |> Body.wrap()
      |> Body.stream()
      |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
      |> :crypto.hash_final()
      |> Base.encode16(case: :lower)

    [content_type, digest]
  end

  defp canonical(value) when is_map(value) do
    inner =
      value
      |> Enum.sort_by(fn {key, _} -> to_string(key) end)
      |> Enum.map_join(",", fn {key, v} -> JSON.encode!(to_string(key)) <> ":" <> canonical(v) end)

    "{" <> inner <> "}"
  end

  defp canonical(value) when is_list(value),
    do: "[" <> Enum.map_join(value, ",", &canonical/1) <> "]"

  defp canonical(value) do
    JSON.encode!(value)
  rescue
    _error -> inspect(value)
  end

  ## Analysis

  @doc "Whether its To rows may write the response (`Provisional.Analysis`)."
  def produces_response?(settings), do: Analysis.rows_write_response?(settings)

  @doc "The step's one-line description (`c:AlterneraProxy.Plugin.describe/1`)."
  def describe(%__MODULE__{} = step, settings) do
    case {Map.get(settings, "host"), Map.get(settings, step.op_key)} do
      {host, op} when is_binary(host) and is_binary(op) ->
        written = if is_binary(Map.get(settings, "definition")), do: " (written here)", else: ""
        "#{step.name}: #{host} #{op}#{written}"

      _other ->
        step.name
    end
  end

  defp as_field(%{input_destinations?: true}) do
    [
      %{
        key: "as",
        type: :enum,
        values: ["field", "header", "property"],
        required: false,
        description:
          "Where the input goes: `field`, a field of the input object (the body); `header`, a header of the exchange; `property`, an exchange property. Without it a field, or a header when the call has a source, which is then the body."
      }
    ]
  end

  defp as_field(_step), do: []

  @doc "The step's settings (`c:AlterneraProxy.Plugin.settings_schema/0`)."
  def settings_schema(%__MODULE__{} = step) do
    [
      %{
        key: "host",
        type: :string,
        required: true,
        configurable: false,
        description:
          "The plugin host to call, by the name the installation's configuration gives it (`config #{inspect(step.plugin.hosts_app())}, hosts: […]`)."
      },
      %{
        key: step.op_key,
        type: :string,
        required: true,
        configurable: false,
        description: step.op_description
      }
    ] ++
      definition_field(step) ++
      [
        %{
          key: "inputs",
          type: :list,
          required: false,
          configurable: false,
          description:
            "The operation's input, one JSON object of these names: each an object with a `name` and either a `value` (a template of plain variables, resolved here) or `from` (a location of this exchange).",
          item_label: "input",
          item: %{
            fields:
              [
                %{
                  key: "name",
                  type: :string,
                  required: true,
                  description:
                    "The input's name: a letter or _ first, then letters, digits and _."
                },
                # The input templates go to the host: plain variables only.
                %{
                  key: "value",
                  type: :string,
                  required: false,
                  role: :template,
                  secrecy: :plain,
                  description: "A template resolved in this pipeline, instead of `from`."
                },
                "from"
                |> Location.schema_field(
                  "A place of this exchange read, instead of `value`.",
                  false
                )
                |> Map.put(:role, :location),
                %{
                  key: "omit_empty",
                  type: :boolean,
                  required: false,
                  description:
                    "Leave out when empty: true sends nothing when the value is empty text."
                }
              ] ++ as_field(step)
          }
        },
        "source"
        |> Location.schema_field(
          "A body sent with the call, as it is: the request or response body, a part of one, a variable or a step output (text as text, anything else as JSON). The inputs then go beside it, in the call's Alternera-Inputs header (a Camel step's as headers and properties). Needs a host that serves HTTP. Without one the inputs are the call's JSON body.",
          false
        )
        |> Map.put(:role, :location),
        %{
          key: "content_type",
          type: :string,
          required: false,
          description:
            "The source's media type, such as text/csv. Without one a whole body keeps its own Content-Type, text is text/plain and anything else application/json."
        },
        Targets.schema_field(outputs(step), "Without rows the answer is only kept.")
      ]
  end

  defp definition_field(%{definitions?: true} = step) do
    [
      %{
        key: "definition",
        type: :string,
        required: false,
        configurable: false,
        # The text goes to the host whole, with the values of the tenant
        # variables and secrets it reads (`Plugin.Secret.values/4`).
        reveal: true,
        description:
          "The #{step.op_noun}s written here, as a YAML document of route: entries, when the step does not call one of the host's own. The #{step.op_key} setting then names the entry: a route of the document whose from is direct:<#{step.op_key}>. Needs a host whose entry has written_routes, whose rules say which components, languages, beans and host routes the document may use. One beans: entry may define connections the routes name as #name (each a name, a type the host lists and its properties), shared with every step that defines the same one. The routes read the tenant's variables and secrets as {{NAME}} and {{secret.NAME}}: their values go to the host beside the text, which Camel resolves them in, and no other {{…}} is allowed."
      }
    ]
  end

  defp definition_field(_step), do: []
end
