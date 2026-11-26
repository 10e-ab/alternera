defmodule AlterneraProxy.Plugin.Test do
  @moduledoc """
  What a plugin's own tests build on, with no proxy around: a well-formed
  context, a way to run a step's `call/3` in a phase the way the runner
  does (through `Plugin.CallAdapter`), and the checks
  of the contract as plain predicates, so they work under any test
  framework. `AlterneraProxy.Plugin.Test.Contract` turns the predicates
  into ExUnit tests.

      step = Plugin.Test.step!(MyPlugin, %{"direction" => "response"})
      {:ok, body, summary} = Plugin.Test.run_step(step, :response_body, "{}")

  What a plugin asks of the proxy (`AlterneraProxy.Plugin.Host`) is answered by
  `AlterneraProxy.Plugin.Test.Host`, with no setup.
  """

  alias AlterneraProxy.Plugin
  alias AlterneraProxy.Plugin.CallAdapter
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Provisional.Source
  alias AlterneraProxy.Plugin.Signature
  alias AlterneraProxy.Plugin.Test.Host, as: TestHost
  alias AlterneraProxy.Plugin.UnresolvedVariableError

  @phases [:request, :response, :request_body, :response_body]

  @doc "The phases a step may run in, in the order they run."
  @spec phases() :: [Plugin.phase()]
  def phases, do: @phases

  @doc """
  `apply/3` on the plugin: a test that names the module directly would be
  told by the type checker that a check always or never holds for that one
  plugin, which is the point of a contract test.
  """
  @spec call(module(), atom(), list()) :: term()
  def call(plugin, function, args), do: apply(plugin, function, args)

  @doc """
  Sets the tenant variables `Plugin.Secret.values/4` reads in the calling
  process from here on: `NAME` to a plain variable's value, `secret.NAME`
  to a secret's, for every tenant.
  """
  @spec stub_tenant_vars(%{String.t() => String.t()}) :: :ok
  def stub_tenant_vars(vars) when is_map(vars) do
    TestHost.put_tenant_vars(vars)
    :ok
  end

  @doc """
  Answers the outbound calls (`Plugin.Provisional.Outbound.call/3`) the calling
  process makes from here on with `stub`, a function of the request, the
  context and the options (`:upstream` carries the plugin's id) that returns
  what `call/3` would: `{:ok, %{status:, headers:, body:, exchange_id:}}` or
  `{:error, type, message}`. Without one a call fails `unavailable`.
  """
  @spec stub_outbound((map(), map(), keyword() -> term())) :: :ok
  def stub_outbound(stub) when is_function(stub, 3) do
    TestHost.put_outbound_stub(stub)
    :ok
  end

  @doc """
  Sets what the test host answers for credentials
  (`Plugin.Provisional.Credentials.authorization/3`) in the calling process:
  `stub` gets the context, the target URL and the request URL and answers as
  the host would. Without one no credentials apply.
  """
  @spec stub_authorization((map(), String.t() | nil, String.t() | nil -> term())) :: :ok
  def stub_authorization(stub) when is_function(stub, 3) do
    TestHost.put_authorization_stub(stub)
    :ok
  end

  @doc """
  Signs `subject` in as the exchange's caller in the calling process, for
  `Plugin.Provisional.Identity`; `nil` signs it out (anonymous, the default).
  """
  @spec sign_in(String.t() | nil) :: :ok
  def sign_in(subject) when is_binary(subject) or is_nil(subject) do
    TestHost.put_caller(subject)
    :ok
  end

  @doc """
  Sets the resource records the calling process reads through
  `AlterneraProxy.Plugin.Host.resource_get/3`: a map of resource name
  (`"<package>.<resource>"`) to a map of lookup key to record, e.g.
  `%{"finance.vat_code" => %{"SE25" => %{"code" => "SE25", "rate" => "25"}}}`.
  A key not in a resource's map is `:not_found`, a name not in the map an
  unknown resource.
  """
  @spec stub_resources(%{String.t() => %{term() => map()}}) :: :ok
  def stub_resources(resources) when is_map(resources) do
    TestHost.put_resources(resources)
    :ok
  end

  @doc """
  Sets the resource actions the calling process runs through
  `AlterneraProxy.Plugin.Host.resource_run/5`: a map of resource name to a
  map of action name to a function of the input that answers what the host
  would, e.g. `%{"finance.exchange_rate" => %{"convert" => fn _ -> {:ok, %{"result" => "8.75"}} end}}`.
  """
  @spec stub_resource_actions(%{String.t() => %{String.t() => (map() -> term())}}) :: :ok
  def stub_resource_actions(actions) when is_map(actions) do
    TestHost.put_resource_actions(actions)
    :ok
  end

  @doc """
  Marks store `name` of `tenant` secret in the calling process, for
  `Plugin.Provisional.Store.secret?/2`.
  """
  @spec secret_store(String.t(), String.t()) :: :ok
  def secret_store(tenant, name) when is_binary(tenant) and is_binary(name) do
    TestHost.put_secret_store(tenant, name)
    :ok
  end

  @doc """
  A context like the one the runner hands a step (`t:AlterneraProxy.Plugin.context/0`):
  nil tenant and pipeline ids, a step path, the phase `:request`, an empty
  view under `:view`; `overrides` are merged on top.
  """
  @spec context(map() | keyword()) :: Plugin.context()
  def context(overrides \\ %{}) do
    Map.merge(
      %{
        tenant_id: nil,
        pipeline_id: nil,
        pipeline_name: "test",
        step: "flow/0",
        path: "flow/0",
        section: :flow,
        side: :request,
        phase: :request,
        time_left_ms: 10_000,
        call_depth: 0,
        body_max_bytes: nil,
        view: Location.empty_view()
      },
      Map.new(overrides)
    )
  end

  @doc """
  A context like the one the proxy opens a message source with
  (`t:AlterneraProxy.Plugin.Provisional.Source.context/0`): a nil tenant, a
  proxy user's id, the `reveal: true` keys of `source` (a source module, or
  nil for none) and 10 000 ms; `overrides` are merged on top. Put the
  secrets a source reveals under `:test_secrets`, as for a step.
  """
  @spec source_context(module() | nil, map() | keyword()) :: map()
  def source_context(source \\ nil, overrides \\ %{}) do
    reveal_keys =
      if source, do: Source.reveal_keys(source), else: []

    Map.merge(
      %{
        tenant_id: nil,
        proxy_user_id: "0192f0c4-0000-7000-8000-000000000001",
        reveal_keys: reveal_keys,
        time_left_ms: 10_000
      },
      Map.new(overrides)
    )
  end

  @doc """
  The prepared settings, as the runner loads them (`load/1`, lenient), or
  raises with the plugin's messages.
  """
  @spec prepare!(module(), Plugin.settings()) :: Plugin.opts()
  def prepare!(plugin, settings) do
    case plugin.load(settings) do
      {:ok, opts, _skipped} ->
        opts

      {:error, messages} ->
        raise ArgumentError, "#{inspect(plugin)} refused the settings: #{inspect(messages)}"
    end
  end

  @doc """
  A step as the host prepares one: the plugin, its opts from `load/1`, and
  the model's data beside them (`Plugin.CallAdapter.extras/2`: its signature),
  for `run_step/4`, `release/4` and `stream/5`. Raises when the plugin
  refuses the settings.
  """
  @spec step!(module(), map()) :: %{module: module(), opts: term(), adapter: term()}
  def step!(plugin, settings) do
    %{
      module: plugin,
      opts: prepare!(plugin, settings),
      adapter: CallAdapter.extras(plugin, settings)
    }
  end

  @doc """
  Runs a prepared step (`step!/2`) in one phase, as `run/5` does, with the
  step's own signature: what a test of a plugin's `call/3` normally uses.
  """
  @spec run_step(map(), Plugin.phase(), map() | binary(), map() | nil) :: term()
  def run_step(%{module: plugin, opts: opts, adapter: adapter}, phase, message, context \\ nil) do
    context = context || context(%{phase: phase, side: side_of(phase)})
    run(plugin, phase, message, opts, Map.put(context, :adapter, adapter))
  end

  @doc "Gives back what a step held, as the host does at its Close (`Plugin.CallAdapter.release/4`)."
  @spec release(module() | map(), term(), term()) :: term()
  def release(%{module: plugin}, held, outcome), do: release(plugin, held, outcome)

  def release(plugin, held, outcome),
    do: CallAdapter.release(plugin, held, outcome, context())

  @doc """
  Gives back what a prepared step (`step!/2`) held at its Close, with `view`
  the exchange as it stands there (the response head under `:response`),
  as the host does: `leave/3` reads it through `context.inputs`, over the
  step's signature.
  """
  @spec release(map(), term(), term(), map()) :: term()
  def release(%{module: plugin, adapter: adapter}, held, outcome, view) do
    signature = if is_map(adapter), do: Map.get(adapter, :signature)
    view = Map.merge(Location.empty_view(), view)

    CallAdapter.release(
      plugin,
      held,
      outcome,
      Map.merge(context(), %{view: view, signature: signature})
    )
  end

  @doc "Checks settings as the host does, the adapter's own keys included (`Plugin.CallAdapter.init/2`)."
  @spec init(module(), term()) :: {:ok, term()} | {:error, [String.t()]}
  def init(plugin, settings), do: CallAdapter.init(plugin, settings)

  @doc """
  Runs the plugin's `call/3` in `phase` on `message` (a head map or a body
  binary) with the prepared settings and a context (`context/1` with
  `phase` set, unless one is given), the way the runner does, through
  `Plugin.CallAdapter`: an `AlterneraProxy.Plugin.UnresolvedVariableError`
  the plugin raises is the step's `unresolved_variable` failure, not a
  crash. Returns the adapter's result, the runner's vocabulary
  (`head_result?/1`, `body_result?/1`).

  The step's signature comes from `context.adapter` (`Plugin.CallAdapter.extras/2`
  of the step's settings, as `run_step/4` puts it there), or that of empty
  settings when the context has none. The step reads the exchange from
  `context.view`, as the runner hands it one: `message` goes into the
  view's slot for the phase (`request`, `response`, `request_body` or
  `response_body`) when the slot is empty. As the runner does, the view
  keeps only the bodies the signature reads or writes, besides the phase's
  own (`Location.only_bodies/2`): a body the step does not name is nil.
  """
  @spec run(module(), Plugin.phase(), map() | binary(), Plugin.opts(), map() | nil) :: term()
  def run(plugin, phase, message, opts, context \\ nil) when phase in @phases do
    context = context || context(%{phase: phase, side: side_of(phase)})
    adapter = Map.get(context, :adapter) || CallAdapter.extras(plugin, %{})
    context = context |> with_message(phase, message) |> only_bodies(phase, adapter)
    CallAdapter.run(plugin, phase, message, opts, adapter, context)
  rescue
    error in UnresolvedVariableError ->
      {:error, UnresolvedVariableError.type(), Exception.message(error)}
  end

  defp with_message(%{view: %{} = view} = context, phase, message) do
    if Map.get(view, phase) == nil,
      do: %{context | view: Map.put(view, phase, message)},
      else: context
  end

  defp with_message(context, _phase, _message), do: context

  defp only_bodies(%{view: %{} = view} = context, phase, %{signature: signature}) do
    own = if phase in [:request_body, :response_body], do: [phase], else: []
    %{context | view: Location.only_bodies(view, Signature.bodies(signature) ++ own)}
  end

  defp only_bodies(context, _phase, _adapter), do: context

  @doc false
  def side_of(phase) when phase in [:request, :request_body], do: :request
  def side_of(_phase), do: :response

  # ── the contract, as predicates ────────────────────────────────────────

  @doc """
  Whether `result` is one the adapter may hand the runner for a step run
  in a head phase (`run/5`): `{:cont, message[, extras]}`, a skip, a hold,
  a refusal that skips to After, or a stop (`stop?/1`).
  """
  @spec head_result?(term()) :: boolean()
  def head_result?({:cont, %{}}), do: true

  def head_result?({:cont, %{}, %{} = extras}),
    do:
      Map.keys(extras) --
        [:directives, :summary, :writes, :scratch, :values, :calls_state, :carry] == []

  def head_result?({:skip, reason}) when is_binary(reason) or is_atom(reason), do: true

  # A holding step's.
  def head_result?({:hold, _held}), do: true
  def head_result?({:hold, _held, summary}) when is_map(summary), do: true

  def head_result?({:skip_to_after, type, message, %{} = extra}),
    do: stop?({:error, type, message, extra})

  def head_result?(other), do: stop?(other)

  @doc """
  Whether `result` is one the adapter may hand the runner for a step run
  in a body phase (`run/5`): `{:ok, body, summary[, extras]}`, a skip, or
  a stop (`stop?/1`).
  """
  @spec body_result?(term()) :: boolean()
  def body_result?({:ok, body, %{}}) when is_binary(body), do: true
  def body_result?({:ok, body, %{}, %{}}) when is_binary(body), do: true
  def body_result?({:skip, reason}) when is_binary(reason) or is_atom(reason), do: true

  # A streaming step's skip at its finish, keeping its start's content type.
  def body_result?({:skip, reason, %{content_type: type}})
      when (is_binary(reason) or is_atom(reason)) and is_binary(type),
      do: true

  def body_result?(other), do: stop?(other)

  @doc """
  Streams `body` through a streaming step (a `streams: true` plugin's
  `call/3`, then its filter's `chunk/2` on pieces of at most
  `piece_bytes`, then its `finish/1`, through `Plugin.CallAdapter`), as the
  proxy does when the body streams. `step` is a prepared step (`step!/2`),
  whose signature the start reads through, or a plugin, run with its opts
  and an empty signature. Returns `{:ok, out}` with every byte the step
  sent, `{:skip, out, reason}` when it skipped at its start or its finish,
  or the failure.
  """
  @spec stream(module() | map(), Plugin.opts(), binary(), Plugin.phase(), pos_integer()) ::
          {:ok, binary()} | {:skip, binary(), term()} | term()
  def stream(step, opts, body, phase \\ :response_body, piece_bytes \\ 7)

  def stream(%{module: plugin, adapter: adapter}, opts, body, phase, piece_bytes),
    do: stream_with(plugin, opts, adapter, body, phase, piece_bytes)

  def stream(plugin, opts, body, phase, piece_bytes) when is_atom(plugin),
    do: stream_with(plugin, opts, nil, body, phase, piece_bytes)

  defp stream_with(plugin, opts, adapter, body, phase, piece_bytes) do
    context = context(%{phase: phase, side: side_of(phase), adapter: adapter})

    case CallAdapter.stream_init(plugin, opts, context) do
      {:ok, first, filter} ->
        stream_pieces(pieces(body, piece_bytes), [first], filter)

      {:ok, first, filter, _extras} ->
        stream_pieces(pieces(body, piece_bytes), [first], filter)

      {:skip, reason} ->
        {:skip, body, reason}

      other ->
        other
    end
  end

  defp stream_pieces([], out, filter) do
    case CallAdapter.stream_finish(filter) do
      {:ok, last, _summary} -> {:ok, IO.iodata_to_binary([out, last])}
      {:skip, last, reason} -> {:skip, IO.iodata_to_binary([out, last]), reason}
      other -> other
    end
  end

  defp stream_pieces([piece | rest], out, filter) do
    case CallAdapter.stream_chunk(piece, filter) do
      {:ok, more, filter} -> stream_pieces(rest, [out, more], filter)
      other -> other
    end
  end

  defp pieces(<<>>, _size), do: []

  defp pieces(body, size) when byte_size(body) <= size, do: [body]

  defp pieces(body, size) do
    <<piece::binary-size(^size), rest::binary>> = body
    [piece | pieces(rest, size)]
  end

  @doc """
  Whether a streaming step that skips passes its input on unchanged (a
  `Plugin.BodyFilter` rule): when streaming `body` skips (`stream/5`),
  every byte it sent is `body`'s. True when it does not skip.
  """
  @spec skip_passes_through?(module() | map(), Plugin.opts(), binary(), Plugin.phase()) ::
          boolean()
  def skip_passes_through?(plugin, opts, body, phase \\ :response_body) do
    case stream(plugin, opts, body, phase) do
      {:skip, out, _reason} -> out == body
      _other -> true
    end
  end

  @doc """
  Whether `result` ends the walk the way the contract allows: an answer, a
  return, or a failure with the keys the contract names.
  """
  @spec stop?(term()) :: boolean()
  def stop?({:respond, %{status: status}, %{}}) when status in 100..599, do: true
  def stop?({:return, _value}), do: true
  def stop?({:return, _value, %{}}), do: true

  def stop?({:error, type, message})
      when (is_atom(type) or is_binary(type)) and is_binary(message),
      do: true

  def stop?({:error, type, message, status})
      when (is_atom(type) or is_binary(type)) and is_binary(message) and status in 100..599,
      do: true

  def stop?({:error, type, message, %{} = extra})
      when (is_atom(type) or is_binary(type)) and is_binary(message) do
    status = Map.get(extra, :status)

    Map.keys(extra) -- CallAdapter.failure_keys() == [] and (is_nil(status) or status in 100..599)
  end

  def stop?(_other), do: false

  @doc """
  Whether `term` is plain data the compiler can embed as a literal
  (`Provisional.Source.plain_data?/1`).
  """
  @spec plain_data?(term()) :: boolean()
  defdelegate plain_data?(term), to: Source

  # `role`, `secrecy`, `label_suffix`, `item_label` and `template_label` are the signature's
  # (`Plugin.Signature`); `configurable` and `reveal` are settings by match;
  # `feature` gates one field; `json_schema` and `api_definition` are
  # resolved by the host before `init/1`.
  @field_keys [:key, :type, :required, :description, :values, :aliases, :range, :item] ++
                [:role, :secrecy, :label_suffix, :item_label, :template_label] ++
                [:label, :configurable, :configurable_on, :skips, :skips_head, :skips_body] ++
                [:reveal, :feature] ++
                [:json_schema, :api_definition]

  @doc """
  Whether `settings` hold every required field a Configuration step may
  fill: the runner runs no step that lacks one (`not_configured`).
  """
  @spec configured?(module(), map()) :: boolean()
  def configured?(plugin, settings) do
    plugin
    |> AlterneraProxy.Plugin.configurable_fields()
    |> Enum.filter(& &1.required)
    |> Enum.all?(&(not AlterneraProxy.Plugin.empty_setting?(Map.get(settings, &1.key))))
  end

  @doc """
  Values a Configuration step might fill `field` with, for the contract's
  check that a fill changes nothing prepared: each value of an `:enum`, both
  booleans, the ends of an `:integer`'s range, a plain text. A list or a map
  gets none: it is replaced whole, and its items say nothing alone.
  """
  @spec sample_values(map()) :: [term()]
  def sample_values(%{type: :enum, values: values}), do: values
  def sample_values(%{type: :boolean}), do: [true, false]
  def sample_values(%{type: :integer, range: {min, max}}), do: [min, max]
  def sample_values(%{type: :integer}), do: [1]
  def sample_values(%{type: :string}), do: ["sample"]
  def sample_values(_field), do: []

  @doc """
  What preparing a step decides from its settings and opts, which a
  Configuration step's fill must leave as it is: the signature's
  direction, reads, writes and `reads_any`, the pipelines `calls/1` names
  and the errors `raises/1` lists.
  """
  @spec prepared_facts(module(), map(), term()) :: map()
  def prepared_facts(plugin, settings, opts) do
    signature = plugin.__signature__(settings)

    %{
      direction: signature.direction,
      reads: Enum.map(signature.reads, &Map.delete(&1, :at)),
      writes: Enum.map(signature.writes, &Map.delete(&1, :at)),
      reads_any: signature.reads_any,
      calls: if(function_exported?(plugin, :calls, 1), do: plugin.calls(opts), else: []),
      raises:
        if(function_exported?(plugin, :raises, 1),
          do: Enum.sort(plugin.raises(settings)),
          else: []
        )
    }
  end

  @doc """
  What is wrong with a `settings_schema/0` field (`t:AlterneraProxy.Plugin.schema_field/0`),
  as a list of messages; `[]` for a well-formed one.
  """
  @spec schema_field_problems(term()) :: [String.t()]
  def schema_field_problems(%{} = field) do
    List.flatten([
      if(Map.keys(field) -- @field_keys != [],
        do: ["unknown keys in #{inspect(field)}"],
        else: []
      ),
      if(is_binary(field[:key]) and field[:key] != "", do: [], else: ["a field needs a key"]),
      if(is_boolean(field[:required]),
        do: [],
        else: ["#{field[:key]}: required must be a boolean"]
      ),
      if(is_binary(field[:description]) and field[:description] != "",
        do: [],
        else: ["#{field[:key]}: a description is required"]
      ),
      by_match_problems(field),
      type_problems(field)
    ])
  end

  def schema_field_problems(other), do: ["a schema field is a map, not #{inspect(other)}"]

  # Settings by match (`configurable`, `reveal`) and a field's own licence feature.
  defp by_match_problems(field) do
    feature = Map.get(field, :feature)

    [
      if(Map.get(field, :configurable, true) in [true, false, :only],
        do: [],
        else: ["#{field[:key]}: configurable is false or :only"]
      ),
      if(Map.get(field, :configurable_on) in [nil, :request, :response],
        do: [],
        else: ["#{field[:key]}: configurable_on is :request or :response"]
      ),
      skips_problems(field),
      part_skips_problems(field),
      if(
        Map.get(field, :label) == nil or
          (is_binary(field.label) and String.trim(field.label) != ""),
        do: [],
        else: ["#{field[:key]}: label is a non-empty string"]
      ),
      if(is_boolean(Map.get(field, :reveal, false)),
        do: [],
        else: ["#{field[:key]}: reveal must be a boolean"]
      ),
      if(is_atom(feature) and feature not in [true, false],
        do: [],
        else: ["#{field[:key]}: feature must be a licence feature's name, an atom"]
      ),
      json_schema_problems(field)
    ]
  end

  # Skip values are some of a configurable enum's own values.
  defp skips_problems(%{skips: skips} = field) do
    cond do
      field[:type] != :enum or Map.get(field, :configurable) == false ->
        ["#{field[:key]}: skips is for a configurable :enum"]

      not (is_list(skips) and skips != [] and
               Enum.all?(skips, &(&1 in List.wrap(field[:values])))) ->
        ["#{field[:key]}: skips lists some of the enum's values"]

      true ->
        []
    end
  end

  defp skips_problems(_field), do: []

  @doc """
  Problems with a plugin's head or body skip values (`skips_head`,
  `skips_body`): only a plugin declared `checks_head: true` lists them.
  """
  @spec part_skip_problems(module()) :: [String.t()]
  def part_skip_problems(module) do
    if CallAdapter.flag(module, :checks_head?, nil, nil) do
      []
    else
      for field <- module.settings_schema(),
          key <- [:skips_head, :skips_body],
          Map.has_key?(field, key),
          do: "#{field[:key]}: #{key} is for a plugin declared checks_head: true"
    end
  end

  # Head or body skip values are some of a configurable enum's own values,
  # none of them a whole-step skip.
  defp part_skips_problems(field) do
    for key <- [:skips_head, :skips_body], Map.has_key?(field, key), reduce: [] do
      acc ->
        values = Map.fetch!(field, key)

        acc ++
          cond do
            field[:type] != :enum or Map.get(field, :configurable) == false ->
              ["#{field[:key]}: #{key} is for a configurable :enum"]

            not (is_list(values) and values != [] and
                     Enum.all?(values, &(&1 in List.wrap(field[:values])))) ->
              ["#{field[:key]}: #{key} lists some of the enum's values"]

            Enum.any?(values, &(&1 in List.wrap(Map.get(field, :skips)))) ->
              ["#{field[:key]}: #{key} lists no value skips lists"]

            true ->
              []
          end
    end
  end

  # A field that holds a JSON Schema is a map: one schema, or names to them.
  defp json_schema_problems(%{json_schema: kind} = field) do
    cond do
      kind not in [:one, :by_key] -> ["#{field[:key]}: json_schema is :one or :by_key"]
      field[:type] != :map -> ["#{field[:key]}: a json_schema field is a :map"]
      true -> []
    end
  end

  defp json_schema_problems(_field), do: []

  defp type_problems(%{type: :enum} = field) do
    values = Map.get(field, :values)

    cond do
      not (is_list(values) and values != [] and Enum.all?(values, &is_binary/1)) ->
        ["#{field[:key]}: an enum lists its values"]

      not Enum.all?(Map.get(field, :aliases, %{}), fn {_alias, v} -> v in values end) ->
        ["#{field[:key]}: an alias must map to one of the values"]

      true ->
        []
    end
  end

  defp type_problems(%{type: :integer, range: {min, max}})
       when is_integer(min) and is_integer(max) and min <= max,
       do: []

  defp type_problems(%{type: :integer} = field),
    do: ["#{field[:key]}: an integer has a {min, max} range"]

  defp type_problems(%{type: :list, item: :string}), do: []

  defp type_problems(%{type: :list, item: %{fields: [_ | _] = fields}} = field) do
    keys = Enum.map(fields, & &1[:key])

    if keys == Enum.uniq(keys),
      do: Enum.flat_map(fields, &schema_field_problems/1),
      else: ["#{field[:key]}: the item's fields repeat a key"]
  end

  defp type_problems(%{type: :list, item: %{tag: tag, variants: [_ | _] = variants}} = field) do
    values = Enum.map(variants, & &1[:value])

    List.flatten([
      if(is_binary(tag), do: [], else: ["#{field[:key]}: the tag is a string"]),
      if(values == Enum.uniq(values),
        do: [],
        else: ["#{field[:key]}: the variants repeat a value"]
      ),
      for variant <- variants do
        [
          if(is_binary(variant[:description]) and variant[:description] != "",
            do: [],
            else: ["#{field[:key]}: variant #{inspect(variant[:value])} needs a description"]
          ),
          Enum.flat_map(variant[:fields] || [], &schema_field_problems/1)
        ]
      end
    ])
  end

  defp type_problems(%{type: :list} = field), do: ["#{field[:key]}: a list says what its item is"]
  defp type_problems(%{type: type}) when type in [:string, :boolean, :map], do: []
  defp type_problems(field), do: ["#{field[:key]}: unknown type #{inspect(field[:type])}"]
end
