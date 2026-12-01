defmodule AlterneraProxy.Plugin.CallAdapter do
  @moduledoc """
  The plugin model: one callback, `call(inputs, opts, context)`, inputs in
  and writes out, and `leave/3` for a plugin whose step holds something for
  the rest of the exchange; and what a host asks of a plugin. The host
  runs a step through `run/6`, which calls `head/5` or `body/5`, gives
  back what a step held through `release/4`, and runs a streaming step
  through `stream_init/3`, `stream_chunk/2`, `stream_finish/1` and
  `stream_abort/2`; their results are the runner's own vocabulary
  (`{:cont, message, extras}` for a head, `{:ok, body, summary[, extras]}`
  for a body, a hold, `{:skip_to_after, …}`, `{:answer_below_close, …}`).

  The step's opts are the plugin's own. What the model needs besides is the
  host's, kept beside them on the step: `extras/2`, from the stored
  settings, gives `%{signature: …}`, with `on_refusal: …` for a plugin that
  declares `refuses:`, `targets: rows` for one whose schema has a To list
  (`Plugin.Targets`). The host passes those extras back to `run/6`,
  `requirements/3` and `flag/4`, and `init/2` or the plugin's `load/1`
  checks settings with the model's own keys taken off. `holds?/1` and
  `streams?/1` answer from the plugin's declaration.

  `call/3` answers:

    * `{:ok, writes}` or `{:ok, writes, summary}`: `writes` are `{location,
      value}` pairs the runner writes, held to the tenant's limits; the step
      never returns a changed message;
    * `{:ok, inputs}` or `{:ok, inputs, summary}`: the step wrote into its
      inputs (`Inputs.with_write/3`) and hands them back. Its writes are
      the scratch's, in order, checked as returned writes are, and the
      runner takes the scratch's view as the exchange after the step
      (`scratch` in the extras) after the checks a write gets besides the
      write itself (the phase, the direction, the URL flag), instead of
      writing them a second time. The scratch held variables to the
      tenant's cap (`Inputs`). A step given no view has its writes
      written by the runner;
    * `{:respond, answer, writes}` or `{:respond, answer, writes, summary}`:
      the step answers the exchange. A holding plugin's answer (a cache hit)
      lands below its Close, as a stack unwinds, and writes nothing;
    * `{:hold, state}` or `{:hold, state, summary}`, for a plugin that
      defines `leave/3`: the rest of the exchange runs inside the step, and
      `leave/3` gets `state` back exactly once with how the exchange ended
      (`t:Provisional.Hold.outcome/0`), at the step's Close in After;
    * `{:refuse, type, message, retry_in_ms}`, for a plugin that declares
      `refuses: %{type => status}`: the step refuses the exchange with that
      status;
    * `{:skip, reason}`, `{:return, value[, summary]}`, a failure.

  What the adapter does so that the plugin does not:

    * the phase follows from the signature (`Plugin.Signature`), and a
      holding plugin runs in the request head, on the request side;
    * a plugin with `refuses:` takes an `on_refusal` setting, popped before
      its `init/1` sees the settings (`init/2`): `"fail"` (the
      default) fails the step with the refusal, `"skip_to_after"` answers
      with it and skips to After below the step's Close; `raises/1` and
      `responses/1` follow;
    * with `previews: :skip` (a holding plugin's default), a dry run or a
      pipeline test does not call `call/3`: a holding step's traffic is not
      the partner's, so it holds nothing and `leave/3` is not called, and
      any other step (a rate limit, whose counts a preview must not spend)
      passes, writing nothing. With `previews: :enter` (the default for a
      plugin that does not hold, and a cache's, which reads in a preview
      but writes nothing), `call/3` runs and reads `context.dry_run?` and
      `context.test_run?` itself. Either way a preview of an exchange the
      step refused refuses it again from the recording, when the host put
      that refusal in the context (`Hold.recorded_refusal/1`; the proxy
      does for a holding step's);
    * a holding plugin's context carries `owner` (`Hold.owner/1`) and
      `time_left_ms`.

  `enter_all/2` and `leave_all/3` are the container form: the same holding
  plugins, entered around each outbound call.
  """

  alias AlterneraProxy.Plugin
  alias AlterneraProxy.Plugin.Body
  alias AlterneraProxy.Plugin.CallAdapter
  alias AlterneraProxy.Plugin.Inputs
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Provisional.Calls
  alias AlterneraProxy.Plugin.Provisional.Hold
  alias AlterneraProxy.Plugin.Signature
  alias AlterneraProxy.Plugin.Targets

  require Logger

  @on_refusal ~w(fail skip_to_after)

  # What a `call/3` failure's map may hold (`t:AlterneraProxy.Plugin.call_failure/0`).
  @failure_keys [
    :status,
    :outputs,
    :target,
    :on_purpose,
    :outbound_us,
    :header_vars,
    :request,
    :response,
    :calls,
    :retry_after_ms,
    :summary
  ]

  # What a step's `directives` may name (`directive_keys/0`).
  @directive_keys [
    :retry_policy,
    :timeout_ms,
    :protocol_preference,
    :spool_threshold_bytes,
    :large_body_recording,
    :record_exchange,
    :record_execution,
    :response_decompression,
    :send_server_timing,
    :pipeline_calls_send_traceparent,
    :redact_headers,
    :redact_query_params,
    :redact_request_body,
    :redact_response_body,
    :error_detail,
    :authorization_renewal,
    :plugin_settings
  ]

  @doc "What a step that refuses does with a refusal: fail, or skip to After."
  @spec on_refusal_values() :: [String.t()]
  def on_refusal_values, do: @on_refusal

  @doc false
  # The settings without `on_refusal`, with string keys, and the value.
  def pop_on_refusal(settings) when is_map(settings) do
    settings
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
    |> Map.pop("on_refusal", "fail")
  end

  # No settings are empty settings, here and not in the plugin: a plugin's
  # own `init(nil) -> init(%{})` would call the wrapped `init/1` again.
  def pop_on_refusal(nil), do: {"fail", %{}}
  def pop_on_refusal(settings), do: {"fail", settings}

  @doc false
  def on_refusal_errors(value) when value in @on_refusal, do: []

  def on_refusal_errors(_value),
    do: ["on_refusal is #{Enum.map_join(@on_refusal, " or ", &inspect/1)}"]

  ## What a host asks of a plugin

  @signature_flags [:exchange?, :neutral?, :follows?, :keeps_request_body?]
  @trait_flags [
    :any_phase?,
    :body_required?,
    :runs_bodiless?,
    :stoppable?,
    :run_in_task?,
    :body_handles?,
    :own_body_handle?,
    :writes_url?,
    :tenant_vars?,
    :checks_head?,
    :json_doc?
  ]

  @typedoc "The model's data beside a step's opts; nil where a host has none."
  @type extras ::
          nil
          | %{
              required(:signature) => Signature.t(),
              optional(:on_refusal) => String.t(),
              optional(:targets) => [Targets.row()],
              optional(:reveal_keys) => [String.t()]
            }

  @doc "Whether the plugin's steps hold something for the rest of the exchange (`leave/3`)."
  @spec holds?(module()) :: boolean()
  def holds?(module), do: module.__call__().holds?

  @doc "Whether the plugin is declared `streams: true` (some of its steps may stream)."
  @spec streams?(module()) :: boolean()
  def streams?(module), do: Map.get(module.__call__(), :streams?, false) == true

  defp refuses?(module), do: module.__call__().refuses != %{}

  @doc "The model's data for a step with these stored settings."
  @spec extras(module(), term()) :: extras()
  def extras(module, settings) do
    if refuses?(module) do
      {on_refusal, rest} = pop_on_refusal(settings)

      %{signature: module.__signature__(rest), on_refusal: on_refusal}
      |> with_targets(module, rest)
      |> with_reveal(module)
    else
      %{signature: module.__signature__(settings)}
      |> with_targets(module, settings)
      |> with_reveal(module)
    end
  end

  # The keys `Plugin.Secret.reveal/3` may reveal, for the context.
  defp with_reveal_keys(context, %{reveal_keys: keys}) when is_map(context),
    do: Map.put(context, :reveal_keys, keys)

  defp with_reveal_keys(context, _extras), do: context

  defp with_reveal(extras, module) do
    case for(%{reveal: true, key: key} <- module.settings_schema(), do: key) do
      [] -> extras
      keys -> Map.put(extras, :reveal_keys, keys)
    end
  end

  # A plugin whose schema has a To list (`role: :targets`,
  # `Targets.schema_field/2`) gets its rows parsed once, here, for the
  # adapter to route `call/3`'s outputs through (`targets`). Settings
  # whose rows do not parse are ones `init/1` refuses; they route nothing.
  defp with_targets(extras, module, settings) when is_map(settings) do
    if Enum.any?(module.settings_schema(), &(Map.get(&1, :role) == :targets)) do
      direction = extras.signature.direction || :request
      settings = Map.new(settings, fn {key, value} -> {to_string(key), value} end)

      case Targets.parse(settings, module.outputs(), direction) do
        {:ok, rows} -> Map.put(extras, :targets, rows)
        {:error, _refused_by_init} -> Map.put(extras, :targets, [])
      end
    else
      extras
    end
  end

  defp with_targets(extras, _module, _settings), do: extras

  @doc """
  The plugin's `init/1` over the settings without the model's own keys,
  those checked here: what a host that validates stored settings calls in
  place of `init/1`. A key the schema declares `configurable: :only` is
  refused: only a Configuration step sets it (`Plugin.configurable_fields/1`);
  so is a value a field lists in `skips` (`Plugin.skip_errors/2`).
  """
  @spec init(module(), term()) :: {:ok, term()} | {:error, [String.t()]}
  def init(module, settings) do
    case configuration_only_errors(module, settings) do
      [] -> init_filled(module, settings)
      errors -> {:error, errors}
    end
  end

  @doc """
  `init/2` over settings the runner filled from Configuration steps, which
  may hold the keys only a Configuration step sets.
  """
  @spec init_filled(module(), term()) :: {:ok, term()} | {:error, [String.t()]}
  def init_filled(module, settings) do
    if refuses?(module) do
      {on_refusal, rest} = pop_on_refusal(settings)

      case {module.init(rest), on_refusal_errors(on_refusal)} do
        {{:ok, opts}, []} -> {:ok, opts}
        {{:ok, _opts}, errors} -> {:error, errors}
        {{:error, errors}, more} -> {:error, List.wrap(errors) ++ more}
      end
    else
      module.init(settings)
    end
  end

  defp configuration_only_errors(module, settings) when is_map(settings) do
    only =
      for key <- Plugin.configuration_only_keys(module),
          not Plugin.empty_setting?(Map.get(settings, key)),
          do: "#{key} is set only in a Configuration step, not on the step"

    only ++ Plugin.skip_errors(module, settings)
  end

  defp configuration_only_errors(_module, _settings), do: []

  @doc "A refusing plugin's `load/1`: `init/2`, in `load/1`'s form."
  @spec load(module(), term()) :: {:ok, term(), [map()]} | {:error, [String.t()]}
  def load(module, settings), do: Plugin.load_via_init(init(module, settings))

  @doc """
  The phases the step needs, from its signature (that of empty settings
  when `extras` is nil, as `run/6` takes it): the request head for a step
  that holds; its side's head and body for a body step of a plugin that
  checks the head (`checks_head: true`), head first.
  """
  @spec requirements(module(), term(), extras()) :: [atom()]
  def requirements(module, _opts, extras) do
    if holds?(module) do
      [:request]
    else
      case Signature.requirements((extras || extras(module, %{})).signature) do
        [body] when body in [:request_body, :response_body] ->
          if trait?(module, :checks_head?), do: [head_of(body), body], else: [body]

        phases ->
          phases
      end
    end
  end

  defp head_of(:request_body), do: :request
  defp head_of(:response_body), do: :response

  @doc """
  A boolean answer of the step (`exchange?`, `neutral?`, `follows?`,
  `keeps_request_body?`, `any_phase?`, `stoppable?`, …). The signature
  answers `neutral?`, `follows?` and `keeps_request_body?`, which a plugin
  cannot override; its trait options answer `any_phase?`, `body_required?`,
  `runs_bodiless?`, `stoppable?`, `run_in_task?`, `body_handles?`,
  `own_body_handle?`, `writes_url?` and `tenant_vars?` (`use AlterneraProxy.Plugin, stoppable:
  true`); and `exchange?` is the signature's or the `exchange: true` option.
  Any other name is false.
  """
  @spec flag(module(), atom(), term(), extras()) :: boolean()
  def flag(module, name, _opts, extras) do
    cond do
      name == :exchange? ->
        trait?(module, :exchange?) or
          (match?(%{signature: _}, extras) and Signature.exchange?(extras.signature))

      name in @signature_flags ->
        match?(%{signature: _}, extras) and apply(Signature, name, [extras.signature]) == true

      name in @trait_flags ->
        trait?(module, name)

      true ->
        false
    end
  end

  defp trait?(module, name), do: Map.get(Map.get(module.__call__(), :traits, %{}), name) == true

  @doc "Runs the step in `phase`: a head or a body, its opts, its extras, its context."
  @spec run(module(), atom(), term(), term(), extras(), map()) :: term()
  def run(module, phase, arg, opts, extras, context) do
    extras = extras || extras(module, %{})
    context = with_reveal_keys(context, extras)

    if phase in [:request, :response],
      do: head(module, arg, opts, extras, context),
      else: body(module, arg, opts, extras, context)
  end

  ## A step

  @doc false
  def head(module, message, opts, extras, context) do
    cond do
      module.__call__().holds? -> hold(module, message, opts, extras, context)
      skips_preview?(module, context) -> previewed(module, extras, context, {:cont, message, %{}})
      true -> head_call(module, message, opts, extras, context)
    end
  end

  defp preview?(context), do: Map.get(context, :dry_run?) == true or Hold.test_run?(context)

  # A step that does not hold, with `previews: :skip`, in a dry run or a test.
  defp skips_preview?(module, context),
    do: module.__call__().previews == :skip and preview?(context)

  # It refuses again what the recording says it refused, else passes.
  defp previewed(module, extras, context, passed) do
    refuses = module.__call__().refuses

    case Hold.recorded_refusal(context) do
      %{"type" => type} = recorded when is_map_key(refuses, type) ->
        text = Map.get(recorded, "message") || "#{type} when the exchange was recorded"
        on_refusal = Map.get(extras, :on_refusal, "fail")
        refused(refuses, on_refusal, type, text, Map.get(recorded, "retry_after_ms"))

      _none ->
        passed
    end
  end

  defp head_call(module, message, opts, extras, context) do
    inputs = Inputs.new(Map.get(context, :view), extras.signature)

    case module.call(inputs, opts, context) do
      {:ok, %Inputs{} = scratch} ->
        scratched(module, inputs, scratch, &{:cont, message, &1})

      {:ok, %Inputs{} = scratch, %{} = summary} ->
        scratched(module, inputs, scratch, &{:cont, message, Map.put(&1, :summary, summary)})

      {:ok, writes} ->
        written(module, inputs, writes, fn -> {:cont, message, %{writes: writes}} end)

      {:ok, writes, %{} = summary} ->
        written(module, inputs, writes, fn ->
          {:cont, message, %{summary: summary, writes: writes}}
        end)

      {:ok, writes, %{} = summary, extra} ->
        with_extra(module, inputs, writes, extra, extras, context, fn writes, more ->
          {:cont, message, Map.merge(%{summary: summary, writes: writes}, more)}
        end)

      other ->
        common(module, inputs, other, extras)
    end
  end

  @doc false
  def body(module, body, opts, extras, context) do
    cond do
      Map.get(module.__call__(), :streams?, false) ->
        held_stream(module, body, opts, extras, context)

      skips_preview?(module, context) ->
        previewed(module, extras, context, {:ok, body, %{}, %{writes: []}})

      true ->
        body_call(module, body, opts, extras, context)
    end
  end

  defp body_call(module, body, opts, extras, context) do
    inputs = Inputs.new(Map.get(context, :view), extras.signature)
    body_result(module, inputs, body, module.call(inputs, opts, context), extras, context)
  end

  defp body_result(module, inputs, body, result, extras, context) do
    case result do
      {:ok, %Inputs{} = scratch} ->
        scratched(module, inputs, scratch, &{:ok, body, %{}, &1})

      {:ok, %Inputs{} = scratch, %{} = summary} ->
        scratched(module, inputs, scratch, &{:ok, body, summary, &1})

      {:ok, writes} ->
        written(module, inputs, writes, fn -> {:ok, body, %{}, %{writes: writes}} end)

      {:ok, writes, %{} = summary} ->
        written(module, inputs, writes, fn -> {:ok, body, summary, %{writes: writes}} end)

      {:ok, writes, %{} = summary, extra} ->
        with_extra(module, inputs, writes, extra, extras, context, fn writes, more ->
          {:ok, body, summary, Map.merge(%{writes: writes}, more)}
        end)

      other ->
        common(module, inputs, other, extras)
    end
    |> content_typed(context)
  end

  # The one header a body step writes is the message's `Content-Type`: the
  # head goes out with the body's content type, which the runner checks
  # and the codec writes (as a stream's start writes it), so the write
  # becomes the body's `content_type`, the last one winning.
  defp content_typed({:ok, body, summary, %{writes: [_ | _] = writes} = extras}, context) do
    headers = body_headers(Map.get(context, :phase))

    case Enum.split_with(writes, &content_type_write?(&1, headers)) do
      {[], _writes} ->
        {:ok, body, summary, extras}

      # A scratch that wrote the header is not the exchange the runner
      # makes of it, so its writes are written instead of adopted.
      {typed, writes} ->
        {_location, type} = List.last(typed)
        extras = Map.delete(extras, :scratch)
        {:ok, body, summary, Map.merge(extras, %{writes: writes, content_type: type})}
    end
  end

  defp content_typed(result, _context), do: result

  defp body_headers(:request_body), do: :request_headers
  defp body_headers(:response_body), do: :response_headers
  defp body_headers(_phase), do: nil

  defp content_type_write?({%{in: kind, name: name}, value}, kind)
       when is_binary(name) and is_binary(value),
       do: content_type_name?(name)

  defp content_type_write?(_write, _headers), do: false

  # `Content-Type` in any case, its two usual spellings without
  # lower-casing.
  defp content_type_name?("content-type"), do: true
  defp content_type_name?("Content-Type"), do: true

  defp content_type_name?(name) when byte_size(name) == 12,
    do: String.downcase(name) == "content-type"

  defp content_type_name?(_name), do: false

  # `{:ok, writes, summary, extra}`: `extra` holds `outputs`, `directives`,
  # `calls`, `record` and `carry`, each optional, and nothing else.
  #
  # `outputs` are the step's outputs (its `outputs/0`), which the runner
  # keeps as `steps.<id>.*` (`values`), and which the step's To rows
  # (`extras.targets`, `extras/2`) turn into writes after the step's
  # own.
  #
  # `directives` are what the step asks of the rest of the exchange
  # (`directive_keys/0`), only in the request head; the runner merges them
  # in step order, the last step to set a key winning.
  #
  # `calls` is the last `Provisional.Calls` handle of a step that called
  # pipelines while it ran: the runner goes on from the exchange the calls
  # left, the step's writes on top (`Calls.finish/2`).
  #
  # `record` is what a step that reaches outside (`side_effect?/0`) did, as
  # a played preview saves it (Request's call and its response): a map,
  # which the runner keeps only when the preview played the step.
  #
  # `carry` is what a `checks_head: true` step's head run hands its body
  # run (`context.carried`): any term, kept in the exchange between the
  # phases, and only in the head phase.
  #
  # A row whose place the step wrote itself is not written again from the
  # outputs: the step said what goes there (Request writes a whole body as
  # it came, and keeps the body output as JSON).
  defp with_extra(module, inputs, writes, extra, extras, context, result) do
    with :ok <- extra_keys(extra),
         {:ok, more, routed} <- extra_outputs(module, extra, extras),
         {:ok, more} <- extra_directives(extra, more, context),
         {:ok, more} <- extra_calls(extra, more),
         {:ok, more} <- extra_record(extra, more),
         {:ok, more} <- extra_carry(module, extra, more, context) do
      # Writes that are no list fail the check, routed or not.
      writes = if is_list(writes), do: writes ++ unwritten(routed, writes), else: writes
      written(module, inputs, writes, fn -> result.(writes, more) end)
    else
      {:error, message} -> invalid(module, message)
    end
  end

  defp extra_keys(extra) when is_map(extra) do
    case Map.keys(extra) -- [:outputs, :directives, :calls, :record, :carry] do
      [] ->
        :ok

      other ->
        {:error,
         "an {:ok, writes, summary, extra} holds only :outputs, :directives, :calls, " <>
           ":record and :carry in extra, not #{Enum.map_join(Enum.sort(other), ", ", &inspect/1)}"}
    end
  end

  defp extra_keys(extra),
    do: {:error, "an {:ok, writes, summary, extra} takes a map as extra, not #{shape(extra)}"}

  defp unwritten([], _writes), do: []

  defp unwritten(routed, writes) do
    own = for {location, _value} <- writes, uniq: true, do: location

    Enum.reject(routed, fn {location, _value} -> Enum.any?(own, &Location.same?(&1, location)) end)
  end

  defp extra_record(%{record: record}, more) when is_map(record) or is_nil(record),
    do: {:ok, if(record, do: Map.put(more, :record, record), else: more)}

  defp extra_record(%{record: other}, _more),
    do: {:error, "the record in extra is a map or nil, not #{shape(other)}"}

  defp extra_record(_extra, more), do: {:ok, more}

  defp extra_carry(module, %{carry: carry}, more, context) do
    cond do
      not trait?(module, :checks_head?) ->
        {:error, "a carry in extra is for a plugin declared checks_head: true"}

      Map.get(context, :phase) not in [:request, :response] ->
        {:error,
         "a carry in extra is returned in the head phase only, not in the " <>
           "#{Map.get(context, :phase) || "unknown"} phase"}

      true ->
        {:ok, Map.put(more, :carry, carry)}
    end
  end

  defp extra_carry(_module, _extra, more, _context), do: {:ok, more}

  defp extra_outputs(module, %{outputs: values}, extras) do
    case outputs(module, values, extras) do
      {:ok, values, routed} -> {:ok, %{values: values}, routed}
      {:error, message} -> {:error, message}
    end
  end

  defp extra_outputs(_module, _extra, _extras), do: {:ok, %{}, []}

  defp outputs(module, values, extras) when is_map(values) do
    registered = for output <- module.outputs(), do: output.name

    case Map.keys(values) -- registered do
      [] ->
        {:ok, values, Targets.writes(Map.get(extras, :targets, []), values)}

      unknown ->
        {:error,
         "it returned outputs #{Enum.map_join(Enum.sort(unknown), ", ", &inspect/1)}, " <>
           "which its outputs/0 does not register"}
    end
  end

  defp outputs(_module, values, _extras),
    do: {:error, "the outputs in extra are a map, not #{shape(values)}"}

  defp extra_directives(%{directives: directives}, more, context) do
    cond do
      not is_map(directives) ->
        {:error, "the directives in extra are a map, not #{shape(directives)}"}

      Map.keys(directives) -- @directive_keys != [] ->
        unknown = Map.keys(directives) -- @directive_keys

        {:error,
         "directives #{Enum.map_join(unknown, ", ", &inspect/1)} are none of " <>
           "#{Enum.map_join(@directive_keys, ", ", &inspect/1)}"}

      Map.get(context, :phase) != :request ->
        {:error,
         "directives are set in the request head only, not in the " <>
           "#{Map.get(context, :phase) || "unknown"} phase"}

      true ->
        {:ok, Map.put(more, :directives, directives)}
    end
  end

  defp extra_directives(_extra, more, _context), do: {:ok, more}

  defp extra_calls(%{calls: %{run: run, state: _state} = handle}, more) when is_function(run, 3),
    do: {:ok, Calls.finish(more, handle)}

  defp extra_calls(%{calls: other}, _more),
    do: {:error, "the calls in extra are a Provisional.Calls handle, not #{shape(other)}"}

  defp extra_calls(_extra, more), do: {:ok, more}

  @doc """
  The directives a step may set (`{:ok, writes, summary, %{directives: map}}`),
  each an atom key; the SDK checks the keys, the runner the values:

    * Configuration's overrides, last step wins: `retry_policy`,
      `timeout_ms`, `protocol_preference`, `spool_threshold_bytes`,
      `large_body_recording`, `record_exchange`, `record_execution`,
      `response_decompression`, `send_server_timing`,
      `pipeline_calls_send_traceparent` and `error_detail`;
    * the recording's redactions, a list of names unioned over every
      step: `redact_headers`, `redact_query_params`, `redact_request_body`
      and `redact_response_body`;
    * `authorization_renewal`, what the door renews an `Authorization` it
      sent by when the upstream answers `401` (the host's
      `Plugin.Provisional.Credentials` gives it).
  """
  @spec directive_keys() :: [atom()]
  def directive_keys, do: @directive_keys

  # What a step answers the same way in a head and a body phase: the
  # model's other results, each checked; anything else is `invalid_result`.
  defp common(module, inputs, result, extras) do
    case result do
      {:respond, %{} = answer, writes} ->
        written(module, inputs, writes, fn -> {:respond, answer, %{writes: writes}} end)

      {:respond, %{} = answer, writes, %{} = summary} ->
        written(module, inputs, writes, fn ->
          {:respond, answer, %{summary: summary, writes: writes}}
        end)

      {:refuse, type, message, retry_in_ms} ->
        refusal(module, extras, type, message, retry_in_ms)

      other ->
        other_result(module, other, extras)
    end
  end

  # The model's results that write nothing (`common/4`): a skip, a return
  # and an error, each checked; anything else is `invalid_result`.
  defp other_result(_module, {:skip, reason} = result, _extras)
       when is_binary(reason) or is_atom(reason),
       do: result

  defp other_result(_module, {:return, _value} = result, _extras), do: result

  defp other_result(_module, {:return, _value, %{}} = result, _extras), do: result

  defp other_result(_module, {:error, type, message} = result, _extras)
       when (is_binary(type) or is_atom(type)) and is_binary(message),
       do: result

  defp other_result(module, {:error, type, message, %{} = extra} = result, extras)
       when (is_binary(type) or is_atom(type)) and is_binary(message),
       do: failure(module, result, extra, extras)

  defp other_result(module, other, _extras),
    do: invalid(module, "call/3 answered #{shape(other)}, which is no result of the plugin model")

  @doc """
  The keys a `call/3` failure's map may hold (`t:AlterneraProxy.Plugin.call_failure/0`):
  `status`, the HTTP status of the error answer; `outputs`, the step's
  outputs as `{:ok, writes, summary, %{outputs: values}}` gives them,
  which the step's To rows pick from for the error's `outputs`
  (`Plugin.Targets.selected/2`); `target`, what in the request the error
  is about; `on_purpose: true`, an error the pipeline's author raised; and
  `outbound_us`, the time the step waited on a service outside the proxy
  before it failed (a token fetch), as a summary's `outbound_us` is. A step
  that calls out (Request) says what of the call failed: `request`, the
  call as the step sent it, a map; `response`, the response that failed it,
  a map; `calls`, every attempt's record, a list; `retry_after_ms`, the
  pause a refusal asked for; and `header_vars`, the variables its rows
  would have written from headers, marked as those headers for the
  recording (`summary.header_vars`). `summary`, a map, holds entries for
  the failed step's own summary, as a success's summary does (a plugin
  host's trace of the operation that failed); the error does not carry
  them.
  """
  @spec failure_keys() :: [atom()]
  def failure_keys, do: @failure_keys

  defp failure(module, result, extra, extras) do
    case Map.keys(extra) -- @failure_keys do
      [] ->
        checked_failure(module, result, extra, extras)

      extra_keys ->
        invalid(
          module,
          "a failure's map holds only #{Enum.map_join(@failure_keys, ", ", &inspect/1)}, " <>
            "not #{Enum.map_join(Enum.sort(extra_keys), ", ", &inspect/1)}"
        )
    end
  end

  # A failure's map of known keys, each checked (`failure/4`).
  defp checked_failure(module, result, extra, extras) do
    cond do
      problem = failure_problem(extra) ->
        invalid(module, problem)

      Map.has_key?(extra, :outputs) ->
        failed_with_outputs(module, result, extra, extras)

      true ->
        result
    end
  end

  # The first of a failure map's values that breaks its rule, in words, or
  # nil when none does. A `cond`, so the checks stop at the first that fails.
  defp failure_problem(extra) do
    target = Map.get(extra, :target)

    cond do
      not status?(Map.get(extra, :status), Map.has_key?(extra, :status)) ->
        "a failure's status is an HTTP status, 100..599"

      not (is_binary(target) or is_nil(target)) ->
        "a failure's target is text or nil"

      Map.get(extra, :on_purpose, true) != true ->
        "a failure's on_purpose is true or left out"

      not outbound_us?(Map.get(extra, :outbound_us)) ->
        "a failure's outbound_us is a whole number of µs, 0 or more"

      true ->
        failure_parts_problem(extra)
    end
  end

  # The rest of `failure_problem/1`: the maps, the calls and the retry.
  defp failure_parts_problem(extra) do
    calls = Map.get(extra, :calls)

    cond do
      not optional_map?(extra, [:header_vars, :request, :response, :summary]) ->
        "a failure's header_vars, request, response and summary are maps"

      not (is_list(calls) or is_nil(calls)) ->
        "a failure's calls are a list"

      not outbound_us?(Map.get(extra, :retry_after_ms)) ->
        "a failure's retry_after_ms is a whole number of ms, 0 or more"

      true ->
        nil
    end
  end

  # The error carries what the To rows pick from the outputs, as the
  # runner's error does (`outputs`), or no
  # `outputs` when they pick nothing.
  defp failed_with_outputs(module, _result, %{outputs: outputs}, _extras)
       when not is_map(outputs),
       do: invalid(module, "a failure's outputs are a map, not #{shape(outputs)}")

  defp failed_with_outputs(
         module,
         {:error, type, message, _extra},
         %{outputs: outputs} = extra,
         extras
       ) do
    case outputs(module, outputs, extras) do
      {:ok, values, _routed} ->
        selected = Targets.selected(Map.get(extras, :targets, []), values)
        extra = Map.delete(extra, :outputs)
        extra = if selected == %{}, do: extra, else: Map.put(extra, :outputs, selected)
        {:error, type, message, extra}

      {:error, reason} ->
        invalid(module, reason)
    end
  end

  defp outbound_us?(us), do: is_nil(us) or (is_integer(us) and us >= 0)

  defp optional_map?(extra, keys),
    do: Enum.all?(keys, &(is_map(Map.get(extra, &1)) or is_nil(Map.get(extra, &1))))

  defp status?(_status, false), do: true
  defp status?(status, true), do: is_integer(status) and status in 100..599

  # The writes a result carries, checked against the step's signature in
  # every mode (`Inputs.check_writes/2`) before the result goes to the runner.
  defp written(module, inputs, writes, result) do
    case Inputs.check_writes(inputs, writes) do
      :ok -> result.()
      {:error, message} -> invalid(module, message)
    end
  end

  # `{:ok, inputs[, summary]}`: the scratch's writes, checked as returned
  # writes are, and its view and log for the runner to adopt when the host
  # gave the step a view (`Inputs.scratch/1`). `result` gets the extras.
  defp scratched(module, inputs, scratch, result) do
    case Inputs.scratch(scratch) do
      {:adopt, view, log} ->
        writes = Enum.map(log, fn {location, value, _before} -> {location, value} end)

        written(module, inputs, writes, fn -> result.(%{writes: writes, scratch: {view, log}}) end)

      {:writes, writes} ->
        written(module, inputs, writes, fn -> result.(%{writes: writes}) end)
    end
  end

  # A result outside the model: the step fails `invalid_result`, logged.
  # The message names the result's shape, never a value (a value may hold
  # a secret).
  defp invalid(module, message) do
    Logger.error("Plugin #{inspect(module)} returned an invalid result: #{message}")
    {:error, "invalid_result", message}
  end

  @doc false
  # A term's shape in words, without its values.
  def shape(term) when is_tuple(term) and tuple_size(term) > 0 do
    case elem(term, 0) do
      tag when is_atom(tag) -> "a #{tuple_size(term)}-tuple tagged #{inspect(tag)}"
      _other -> "a #{tuple_size(term)}-tuple"
    end
  end

  def shape(term) when is_atom(term), do: inspect(term)
  def shape(term) when is_list(term), do: "a list"
  def shape(term) when is_map(term), do: "a map"
  def shape(term) when is_binary(term), do: "a string"
  def shape(_term), do: "a value of another kind"

  defp refusal(module, extras, type, message, retry_in_ms) do
    refuses = module.__call__().refuses

    if is_map_key(refuses, type),
      do: refused(refuses, Map.get(extras, :on_refusal, "fail"), type, message, retry_in_ms),
      else: undeclared_refusal(module, type)
  end

  defp undeclared_refusal(module, type),
    do: invalid(module, "it refused with #{inspect(type)}, which its refuses: does not declare")

  # A holding step, in the request head.
  defp hold(module, message, opts, extras, context) do
    meta = module.__call__()
    preview? = preview?(context)
    call? = not preview? or meta.previews == :enter
    on_refusal = Map.get(extras, :on_refusal, "fail")

    case {call?, preview? and Hold.recorded_refusal(context)} do
      {_call?, %{"type" => type} = recorded} when is_map_key(meta.refuses, type) ->
        text = Map.get(recorded, "message") || "#{type} when the exchange was recorded"
        refused(meta.refuses, on_refusal, type, text, Map.get(recorded, "retry_after_ms"))

      {false, _none} ->
        {:hold, :none, %{entered: false}}

      {true, _none} ->
        context =
          context
          |> Map.put(:owner, Hold.owner(context))
          |> Map.put_new(:time_left_ms, 10_000)

        inputs = Inputs.new(Map.get(context, :view), extras.signature)

        case module.call(inputs, opts, context) do
          {:refuse, type, text, retry_in_ms} when is_map_key(meta.refuses, type) ->
            refused(meta.refuses, on_refusal, type, text, retry_in_ms)

          result ->
            entered(module, inputs, message, result, extras)
        end
    end
  end

  # What a holding step's `call/3` answered in the request head (`hold/5`).
  # A hold with no summary of its own is recorded as held.
  defp entered(_module, _inputs, _message, {:hold, state}, _extras),
    do: {:hold, {:entered, state}, %{held: true}}

  defp entered(_module, _inputs, _message, {:hold, state, %{} = summary}, _extras),
    do: {:hold, {:entered, state}, summary}

  defp entered(module, inputs, message, {:ok, %Inputs{} = scratch}, _extras),
    do: scratched(module, inputs, scratch, &{:cont, message, &1})

  defp entered(
         module,
         inputs,
         message,
         {:ok, %Inputs{} = scratch, %{} = summary},
         _extras
       ),
       do: scratched(module, inputs, scratch, &{:cont, message, Map.put(&1, :summary, summary)})

  defp entered(module, inputs, message, {:ok, writes}, _extras),
    do: written(module, inputs, writes, fn -> {:cont, message, %{writes: writes}} end)

  defp entered(module, inputs, message, {:ok, writes, %{} = summary}, _extras) do
    written(module, inputs, writes, fn ->
      {:cont, message, %{summary: summary, writes: writes}}
    end)
  end

  defp entered(_module, _inputs, _message, {:respond, %{} = answer, []}, _extras),
    do: {:answer_below_close, answer, %{}}

  defp entered(
         _module,
         _inputs,
         _message,
         {:respond, %{} = answer, [], %{} = summary},
         _extras
       ),
       do: {:answer_below_close, answer, summary}

  defp entered(module, _inputs, _message, {:respond, _answer, _writes}, _extras),
    do: written_answer(module)

  defp entered(
         module,
         _inputs,
         _message,
         {:respond, _answer, _writes, _summary},
         _extras
       ),
       do: written_answer(module)

  defp entered(module, inputs, _message, other, extras),
    do: common(module, inputs, other, extras)

  defp written_answer(module),
    do: invalid(module, "a holding step's answer lands below its Close and writes nothing")

  defp refused(refuses, "skip_to_after", type, message, retry_in_ms),
    do: {:skip_to_after, type, message, refusal_answer(refuses, type, retry_in_ms)}

  defp refused(refuses, _fail, type, message, retry_in_ms),
    do: {:error, type, message, refusal_answer(refuses, type, retry_in_ms)}

  defp refusal_answer(refuses, type, retry_in_ms),
    do: %{status: Map.fetch!(refuses, type), retry_after_ms: retry_in_ms}

  @doc "Gives back what a step held (`Plugin.Provisional.Hold`), through its `leave/3`."
  @spec release(module(), term(), term(), map()) :: :ok | {:ok, map()} | tuple()
  # `leave/3` reads the exchange as it stands at the Close through
  # `context.inputs`, over the step's signature: the host puts the view in
  # `view` there, and the step's signature in `signature`; a hold given
  # back anywhere else (the exchange ended before its Close) has an empty
  # view. Neither raw key reaches the plugin.
  #
  # `leave/3` may return writes at its Close (`{:ok, writes, summary}`,
  # `{:observe_body, observer, writes, summary}`): the response's headers
  # only, of the kinds its signature writes, checked here in every mode. A
  # write outside that is logged and dropped with the others, and the
  # rest of the result stands: nothing the client gets depends on a
  # release.
  def release(module, {:entered, state}, outcome, context) do
    {view, context} = Map.pop(context, :view)
    {signature, context} = Map.pop(context, :signature)
    inputs = Inputs.new(view, signature || %Signature{})

    case module.leave(state, outcome, Map.put(context, :inputs, inputs)) do
      {:ok, writes, %{} = summary} ->
        {:ok, left_writes(module, inputs, writes), summary}

      {:observe_body, observer, writes, %{} = summary} ->
        {:observe_body, observer, left_writes(module, inputs, writes), summary}

      other ->
        other
    end
  end

  def release(_module, :none, _outcome, _context), do: :ok

  defp left_writes(module, inputs, writes) do
    with :ok <- response_headers_only(writes),
         :ok <- Inputs.check_writes(inputs, writes) do
      writes
    else
      {:error, message} ->
        Logger.error("Plugin #{inspect(module)} returned invalid writes from leave/3: #{message}")
        []
    end
  end

  defp response_headers_only(writes) when is_list(writes) do
    if Enum.all?(writes, &match?({%{in: :response_headers}, _value}, &1)),
      do: :ok,
      else: {:error, "leave/3 writes the response's headers only"}
  end

  defp response_headers_only(writes),
    do: {:error, "writes are a list of {location, value} pairs, not #{shape(writes)}"}

  ## A streaming step (`use AlterneraProxy.Plugin, streams: true`)

  # The size of the pieces a held body is fed in, the codec's own.
  @held_chunk_bytes 65_536

  @doc false
  # Whether a step streams: true unless the plugin's optional
  # `stream_hold/1` names a reason it must hold the body with these opts.
  def streams(module, opts) do
    case function_exported?(module, :stream_hold, 1) && module.stream_hold(opts) do
      reason when is_binary(reason) -> {:holds, reason}
      _none -> true
    end
  end

  @doc false
  # The stream's start, in the form the runner takes: the filter
  # `{module, state}` is the state the runner carries.
  def stream_init(module, opts, context) do
    # The step's signature rides in the context's `adapter` (the host's
    # `extras/2`), as a held body's extras carry it.
    {adapter, context} = Map.pop(context, :adapter)
    signature = (is_map(adapter) && Map.get(adapter, :signature)) || %Signature{}
    inputs = Inputs.new(Map.get(context, :view), signature)
    started(module, module.call(inputs, opts, context))
  end

  defp started(module, {:stream, first, {filter, state}, writes}) when is_atom(filter) do
    case start_writes(writes) do
      {:ok, nil} -> {:ok, first, {filter, state}}
      {:ok, type} -> {:ok, first, {filter, state}, %{content_type: type}}
      {:error, message} -> invalid(module, message)
    end
  end

  defp started(_module, {:skip, reason} = skip) when is_binary(reason) or is_atom(reason),
    do: skip

  defp started(_module, {:error, type, message} = error)
       when (is_binary(type) or is_atom(type)) and is_binary(message),
       do: error

  defp started(module, other),
    do:
      invalid(
        module,
        "a streaming step's call/3 answers {:stream, first, {module, state}, writes}, " <>
          "not #{shape(other)}"
      )

  # The writes a stream's start may make: the message's `Content-Type`.
  defp start_writes([]), do: {:ok, nil}

  defp start_writes([{%{in: kind, name: name}, value}])
       when kind in [:request_headers, :response_headers] and is_binary(name) do
    if content_type_name?(name),
      do: {:ok, value},
      else: start_writes(:other)
  end

  defp start_writes(_other),
    do: {:error, "a streaming step's start writes only the message's Content-Type"}

  @doc false
  def stream_chunk(bytes, {filter, state}) do
    case filter.chunk(bytes, state) do
      {:ok, out, state} -> {:ok, out, {filter, state}}
      other -> other
    end
  end

  @doc false
  # `{:skip, last, reason}` goes to the runner as it is: the step is
  # recorded as skipped (`Pipelines.Runner.stream_outcomes/2`).
  def stream_finish({filter, state}), do: filter.finish(state)

  @doc false
  # The stream ended before its finish: the filter's optional `abort/2`
  # frees what it holds (`Plugin.BodyFilter`). Nothing depends on it, so
  # one that raises is logged.
  def stream_abort(reason, {filter, state}) do
    if Code.ensure_loaded?(filter) and function_exported?(filter, :abort, 2),
      do: filter.abort(reason, state)

    :ok
  rescue
    error ->
      Logger.error(
        "Body filter #{inspect(filter)} raised in abort/2: " <>
          Exception.format(:error, error, __STACKTRACE__)
      )

      :ok
  end

  # Held: the same filter, fed the held body in the codec's pieces. Nothing
  # went out yet, so a body the filter cannot read skips the step and goes
  # on as it came, where a streamed one fails it.
  defp held_stream(module, body, opts, extras, context) do
    inputs = Inputs.new(Map.get(context, :view), extras.signature)

    # The plugin may treat a body held whole otherwise than a stream (no
    # cap per piece, the reasons of a whole body): `body_held?` says so.
    context = Map.put(context, :body_held?, true)

    # Its call/3 may answer as any body step does, for settings that do
    # not stream (`stream_hold/1`): only a stream is fed the body.
    case module.call(inputs, opts, context) do
      {:stream, _first, _filter, _writes} = stream ->
        case started(module, stream) do
          {:ok, first, filter} -> held_feed(body, first, filter, nil)
          {:ok, first, filter, %{content_type: type}} -> held_feed(body, first, filter, type)
          other -> other
        end

      other ->
        body_result(module, inputs, body, other, extras, context)
    end
  end

  defp held_feed(body, first, filter, content_type) do
    body
    |> Body.wrap()
    |> Body.stream(@held_chunk_bytes)
    |> Enum.reduce_while({:ok, [first], filter}, fn piece, {:ok, out, filter} ->
      case stream_chunk(piece, filter) do
        {:ok, more, filter} ->
          {:cont, {:ok, [out, more], filter}}

        error ->
          # It never gets to its finish: it frees what it holds.
          stream_abort("failed", filter)
          {:halt, error}
      end
    end)
    |> held_finish(content_type)
  end

  defp held_finish({:ok, out, filter}, content_type) do
    case stream_finish(filter) do
      {:ok, last, summary} ->
        result = IO.iodata_to_binary([out, last])

        if content_type,
          do: {:ok, result, summary, %{content_type: content_type}},
          else: {:ok, result, summary}

      {:skip, _last, reason} ->
        held_skip(reason, content_type)

      error ->
        # A finish that failed is aborted, as the runner aborts a streamed
        # one: it frees what it holds.
        stream_abort("failed", filter)
        held_failure(error, content_type)
    end
  end

  defp held_finish(error, content_type), do: held_failure(error, content_type)

  defp held_failure({:error, type, _message}, content_type)
       when type in [:malformed_body, "malformed_body"],
       do: held_skip(:malformed_body, content_type)

  defp held_failure(error, _content_type), do: error

  # The held body goes on as it came, never what the filter passed through
  # (a filter that skips passed its input on unchanged, a
  # `Plugin.BodyFilter` rule); the content type its start set stays, as it
  # does when the body streams.
  defp held_skip(reason, nil), do: {:skip, reason}
  defp held_skip(reason, type), do: {:skip, reason, %{content_type: type}}

  ## The container form

  @doc """
  The container form, per outbound call: calls every holding `{module,
  opts}` around a call, ordered by its `exchange_opener/0` rank (a breaker
  before a throttle, so an open circuit refuses before a turn is spent), in
  the time left, with `per_call?: true` in the context. `{:ok, entered}`,
  which `leave_all/3` must follow, or the first refusal with its answer
  (`%{status, retry_after_ms}`, the status the refusing plugin's `refuses:`
  gives its type), after the ones entered before it left with `:not_sent`,
  innermost first, as a stack unwinds. A plugin that answers `{:ok, _}`
  holds nothing for the call.
  """
  @spec enter_all([{module(), term()}], map()) ::
          {:ok, [{module(), term()}]}
          | {:error, String.t(), String.t(),
             %{status: 100..599, retry_after_ms: pos_integer() | nil}}
  def enter_all([], _context), do: {:ok, []}

  def enter_all(wrappers, context) do
    deadline = System.monotonic_time(:millisecond) + Map.get(context, :time_left_ms, 10_000)
    context = context |> Map.put(:owner, Hold.owner(context)) |> Map.put(:per_call?, true)
    inputs = Inputs.new(nil, %Signature{})

    wrappers
    |> Enum.sort_by(fn {module, _opts} -> rank(module) end)
    |> Enum.reduce_while({:ok, []}, fn {module, opts}, {:ok, entered} ->
      left = max(deadline - System.monotonic_time(:millisecond), 0)

      case module.call(inputs, opts, Map.put(context, :time_left_ms, left)) do
        {:hold, state} ->
          {:cont, {:ok, [{module, state} | entered]}}

        {:hold, state, _summary} ->
          {:cont, {:ok, [{module, state} | entered]}}

        {:ok, []} ->
          {:cont, {:ok, entered}}

        {:ok, [], %{}} ->
          {:cont, {:ok, entered}}

        {:refuse, type, message, retry_in_ms} ->
          leave_all(entered, :not_sent, context)
          {:halt, container_refusal(module, type, message, retry_in_ms)}

        other ->
          leave_all(entered, :not_sent, context)
          {:halt, container_failure(module, other)}
      end
    end)
  end

  defp container_refusal(module, type, message, retry_in_ms) do
    refuses = module.__call__().refuses

    if is_map_key(refuses, type),
      do: {:error, type, message, refusal_answer(refuses, type, retry_in_ms)},
      else: container_failure(module, undeclared_refusal(module, type))
  end

  # A failure around an outbound call, in `enter_all/2`'s form: the
  # plugin's own failure, or `invalid_result` for anything else (writes
  # included: the container form has no exchange to write to), as a 500.
  defp container_failure(_module, {:error, type, message} = _failure)
       when (is_binary(type) or is_atom(type)) and is_binary(message),
       do: {:error, to_string(type), message, %{status: 500, retry_after_ms: nil}}

  defp container_failure(module, {:error, type, message, %{} = extra} = failure)
       when (is_binary(type) or is_atom(type)) and is_binary(message) do
    case failure(module, failure, extra, %{}) do
      {:error, type, message, extra} ->
        {:error, to_string(type), message,
         %{status: Map.get(extra, :status, 500), retry_after_ms: nil}}

      invalid ->
        container_failure(module, invalid)
    end
  end

  defp container_failure(module, other),
    do:
      container_failure(
        module,
        invalid(module, "around an outbound call, call/3 answered #{shape(other)}")
      )

  @doc "Gives back what `enter_all/2` entered, innermost first, with the call's outcome."
  @spec leave_all([{module(), term()}], Hold.outcome(), map()) :: :ok
  def leave_all(entered, outcome, context) do
    Enum.each(entered, fn {module, state} -> module.leave(state, outcome, context) end)
  end

  defp rank(module) do
    if function_exported?(module, :exchange_opener, 0),
      do: Map.get(module.exchange_opener(), :rank, 100),
      else: 100
  end

  ## What `use AlterneraProxy.Plugin` brings a plugin

  @doc false
  def raises(_refuses, %{"on_refusal" => "skip_to_after"}), do: []
  def raises(refuses, _settings), do: refuses |> Enum.to_list() |> Enum.sort()

  @doc """
  The plugin's own `memory_factor/1` for `settings`, a positive integer,
  or `nil` when it defines none. Anything else it answers raises.
  """
  @spec memory_factor(module(), map()) :: pos_integer() | nil
  def memory_factor(module, settings) do
    if function_exported?(module, :memory_factor, 1) do
      case module.memory_factor(settings) do
        factor when is_integer(factor) and factor > 0 ->
          factor

        other ->
          raise ArgumentError,
                "memory_factor/1 must answer a positive integer, not #{inspect(other)}"
      end
    end
  end

  @doc """
  The statuses `module` declares for its error types under `settings`:
  its refusals' (`refuses:`, whatever `on_refusal` says, since a refusal
  skipped to After is answered with its error answer too) and the
  `{type, status}` entries of its `raises/1`, each type with its
  statuses, more than one when the type is listed with several. The
  error answer keeps a failure's status only when it is one declared for
  its type.
  """
  @spec declared_statuses(module(), map()) :: %{String.t() => [200..599]}
  def declared_statuses(module, settings) do
    refuses =
      if function_exported?(module, :__call__, 0), do: module.__call__().refuses, else: %{}

    raised =
      if function_exported?(module, :raises, 1),
        do: for({type, status} <- module.raises(settings), do: {type, status}),
        else: []

    (raised ++ Enum.to_list(refuses))
    |> Enum.group_by(fn {type, _status} -> type end, fn {_type, status} -> status end)
    |> Map.new(fn {type, statuses} -> {type, statuses |> Enum.uniq() |> Enum.sort()} end)
  end

  # A refusal answers only when the step skips to After on it; else it is
  # an error, which `raises/2` names.
  @doc false
  def responses(refuses, %{"on_refusal" => "skip_to_after"}),
    do: refuses |> Map.values() |> Enum.uniq() |> Enum.sort()

  def responses(_refuses, _settings), do: []

  # What the adapter defines; a plugin may not define it itself.
  @doc false
  def generated(%{holds?: holds?, refuses: refuses}) do
    [{:templates, 1}, {:exchange_templates, 1}, {:writes, 2}, {:secret_references?, 1}] ++
      if(refuses == %{}, do: [], else: [{:raises, 1}, {:responses, 1}, {:load, 1}]) ++
      if(holds?, do: [{:sides, 0}], else: [])
  end

  @doc false
  def definitions(%{refuses: refuses, holds?: holds?} = meta, directional?) do
    quote do
      @doc false
      def __call__, do: unquote(Macro.escape(meta))

      @impl AlterneraProxy.Plugin
      def templates(settings),
        do: Signature.templates(__signature__(settings))

      @impl AlterneraProxy.Plugin
      def exchange_templates(settings),
        do: Signature.exchange_templates(__signature__(settings))

      @doc false
      def writes(settings, _direction),
        do: Signature.parts(__signature__(settings))

      @doc false
      def secret_references?(settings), do: __signature__(settings).secret_references

      @doc false
      def __signature__(settings),
        do:
          CallAdapter.signature(
            __MODULE__,
            settings,
            unquote(directional?),
            unquote(refuses != %{})
          )

      unquote(refusal_definitions(refuses))

      unquote(hold_definitions(holds?))
    end
  end

  # What a step that refuses gets defined (`definitions/2`).
  defp refusal_definitions(refuses) do
    if refuses != %{} do
      quote do
        @impl AlterneraProxy.Plugin
        def raises(settings),
          do:
            CallAdapter.raises(
              unquote(Macro.escape(refuses)),
              settings
            )

        @impl AlterneraProxy.Plugin
        def responses(settings),
          do:
            CallAdapter.responses(
              unquote(Macro.escape(refuses)),
              settings
            )

        @impl AlterneraProxy.Plugin
        def load(settings), do: CallAdapter.load(__MODULE__, settings)
      end
    end
  end

  # What a holding step gets defined (`definitions/2`).
  defp hold_definitions(holds?) do
    if holds? do
      quote do
        @impl AlterneraProxy.Plugin
        def sides, do: [:request]
      end
    end
  end

  @doc false
  # The step's signature, the one derivation path (`__signature__/1`, which
  # `extras/2`, `templates/1`, `exchange_templates/1` and
  # `writes/2` all go through): derived from the schema over the settings
  # without `on_refusal`, then what the plugin's own `signature/2` adds,
  # checked (`Signature.extend/2`). A `signature/2` that breaks the rules
  # raises. A streaming plugin adds its own body there, read and written,
  # for the settings that stream (`use AlterneraProxy.Plugin, streams: true`).
  def signature(module, settings, directional?, refuses?) do
    settings = if refuses?, do: settings |> pop_on_refusal() |> elem(1), else: settings
    derived = Signature.derive(module.settings_schema(), settings, directional?)

    if function_exported?(module, :signature, 2) do
      case Signature.extend(derived, module.signature(settings, derived)) do
        {:ok, signature} ->
          signature

        {:error, message} ->
          raise ArgumentError, "#{inspect(module)}.signature/2: #{message}"
      end
    else
      derived
    end
  end
end
