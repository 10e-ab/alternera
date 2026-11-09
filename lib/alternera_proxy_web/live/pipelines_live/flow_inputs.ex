defmodule AlterneraProxyWeb.PipelinesLive.FlowInputs do
  @moduledoc """
  The flow view's preview inputs, as the pipeline editor's preview lets
  them be changed (`PreviewPanel.inputs/1` on the Request end, the
  sampling control on the Response end's change list):

    * a recorded variable typed over (`inputs`, group => name => text),
      kept while it differs from the recorded text and used when it
      reads back (`PreviewInputs.parse/2`);
    * the parameters a caller passes (`call`, name => text) and whether
      the pipeline runs as a call (`as_call`, nil until switched: on when
      the pipeline declares parameters or the exchange recorded a call of
      it, `PreviewSetup.call_values/2`);
    * the context the wrappers would have written (`context`, the rows,
      nil until changed): it starts from the names the wrappers declare,
      the names the steps read and the names an outer pipeline wrote on
      the exchange, less those the pipeline declares itself, each with its
      recorded value (`PreviewSetup.recorded_context/3`);
    * the request itself (`request`, `FlowRequest`): method, URL, headers
      and body typed over the recorded ones;
    * the sampling of a large response body (`sampling`, the editor's
      `%{enabled, max_items, max_kb}`), and one run on the whole body
      (`full?`, taken by the next dry run).

  The state is the preview's `edit` (`FlowState`); it is for the preview
  only and is dropped with the exchange, the sampling kept. Reading the
  same exchange again by another option keeps it (`for_exchange/2`), so
  Connect loses nothing. A change makes the dry run due again
  (`FlowState.dry_run_again/1`).
  """

  alias AlterneraProxy.Pipelines.CallInputs
  alias AlterneraProxy.Pipelines.ContextDeclarations
  alias AlterneraProxy.Pipelines.ContextRefs
  alias AlterneraProxy.Pipelines.Nesting
  alias AlterneraProxy.Pipelines.PreviewInputs
  alias AlterneraProxy.Pipelines.Private
  alias AlterneraProxyWeb.PipelinesLive.Editor.PreviewFields
  alias AlterneraProxyWeb.PipelinesLive.Editor.PreviewRuntime
  alias AlterneraProxyWeb.PipelinesLive.FlowRequest
  alias AlterneraProxyWeb.PipelinesLive.PreviewSetup

  @type t :: %{
          inputs: %{start: map(), inner: map()},
          call: %{String.t() => String.t()},
          as_call: boolean() | nil,
          context: [map()] | nil,
          request: FlowRequest.t(),
          sampling: %{enabled: boolean(), max_items: pos_integer(), max_kb: pos_integer()},
          full?: boolean()
        }

  @doc "Nothing changed, with `sampling` (the editor's default when none is kept)."
  @spec new(map() | nil) :: t()
  def new(sampling \\ nil),
    do: %{
      inputs: %{start: %{}, inner: %{}},
      call: %{},
      as_call: nil,
      context: nil,
      request: FlowRequest.new(),
      sampling: sampling || PreviewRuntime.default_sampling(),
      full?: false
    }

  @doc """
  What a preview read on exchange `id` starts from: the changes as they
  are when it is the exchange already previewed, which only came by another
  way (Connect, the bar's options); else nothing changed.
  """
  @spec for_exchange(map(), String.t()) :: t()
  def for_exchange(%{preview: %{exchange_id: id, edit: edit}}, id), do: edit
  def for_exchange(state, _id), do: new(sampling(state))

  @doc "The sampling the preview keeps across exchanges, nil without a preview."
  @spec sampling(map()) :: map() | nil
  def sampling(%{preview: %{edit: %{sampling: sampling}}}), do: sampling
  def sampling(_state), do: nil

  @doc """
  The input groups as `PreviewPanel.inputs/1` lists them, masked for
  `user`: the recorded variables, the Parameters and the Context. The
  flow draws the wrappers itself, so their way in is left out.
  """
  @spec panel_inputs(map(), map(), term()) :: map()
  def panel_inputs(%{preview: %{setup: setup, edit: edit}} = state, pipeline, user) do
    # Masked for every viewer, one who may see unmasked values too.
    scope = state.tenant_id

    setup.inputs
    |> PreviewFields.input_group_rows(edit.inputs, state.tenant_id, scope)
    |> Map.merge(%{
      way_in: [],
      parameters:
        setup.parameters
        |> PreviewFields.parameter_rows(
          edit.call,
          as_call?(state, pipeline),
          PreviewFields.masked_parameters(setup.parameters, setup.inputs, state.tenant_id, scope)
        )
        |> PreviewFields.lock_call(Private.private?(pipeline)),
      context: context_group(state, pipeline, user)
    })
  end

  @doc """
  The preview's parameters as its call passes them, by name: each row of
  the Parameters group (`PreviewFields.parameter_rows/4`), its `text` the
  value typed over it, else the one recorded on the exchange, else the
  default, masked as `panel_inputs/3` masks it; `source` and `edited?` say
  which. `%{}` without a preview or parameters.
  """
  @spec parameter_rows_by_name(map()) :: %{String.t() => map()}
  def parameter_rows_by_name(
        %{preview: %{setup: %{parameters: [_ | _] = fields} = setup, edit: edit}} = state
      ) do
    masked =
      PreviewFields.masked_parameters(fields, setup.inputs, state.tenant_id, state.tenant_id)

    %{rows: rows} = PreviewFields.parameter_rows(fields, edit.call, true, masked)
    Map.new(rows, &{&1.name, &1})
  end

  def parameter_rows_by_name(_state), do: %{}

  @doc """
  Whether the preview runs on anything but what was recorded: the request,
  or the values, parameters and context (`values_edited?/1`). The sampling
  says how much of the response is shown, not what runs, so it does not
  count.
  """
  @spec edited?(term()) :: boolean()
  def edited?(%{edit: _} = preview), do: values_edited?(preview) or FlowRequest.edited?(preview)
  def edited?(_preview), do: false

  @doc "Whether a recorded variable, a parameter, the call or the context was changed."
  @spec values_edited?(term()) :: boolean()
  def values_edited?(%{edit: edit}) do
    Enum.any?(edit.inputs, fn {_group, typed} -> typed != %{} end) or edit.call != %{} or
      not is_nil(edit.as_call) or not is_nil(edit.context)
  end

  def values_edited?(_preview), do: false

  @doc "Whether there is anything to show or change besides the request."
  @spec any?(map()) :: boolean()
  def any?(inputs), do: inputs.rows != [] or inputs.parameters != nil or inputs.context != nil

  @doc """
  What the dry run of `pipeline` takes: `{values, sample}` for
  `PreviewSetup.run_with/6`, the recorded inputs with those typed over
  them that read back, the call when it runs as one, the context, and the
  sample (nil while sampling is off or for a run on the whole body).
  """
  @spec run_values(map(), map(), term()) :: {map(), map() | nil}
  def run_values(%{preview: %{setup: setup, edit: edit}} = state, pipeline, user) do
    values = PreviewInputs.values(setup.inputs, parsed_edits(setup.inputs, edit.inputs))

    values =
      case context_values(state, pipeline, user) do
        context when map_size(context) == 0 -> values
        context -> Map.put(values, :context, context)
      end

    values =
      if (setup.parameters != [] and as_call?(state, pipeline)) or Private.private?(pipeline),
        do: Map.put(values, :call, PreviewFields.call_texts(setup.parameters, edit.call)),
        else: values

    {request_values(values, state.preview), sample(edit)}
  end

  @doc "The Inputs form posted (`inputs[…]`): the typed values, call and context."
  @spec change(map(), map()) :: map()
  def change(%{preview: %{setup: setup}} = state, params) do
    update(state, fn edit ->
      edit
      |> Map.put(:inputs, PreviewFields.posted_input_edits(setup.inputs, params))
      |> put_call(setup.parameters, params)
      |> put_context(params)
    end)
  end

  def change(state, _params), do: state

  @doc """
  The switch and the Context group forgotten when they say what they start
  from anyway. The Inputs form posts both whole on any change, so a change
  elsewhere in it does not read as one to them (`edited?/1`).
  """
  @spec settle(map(), map(), term()) :: map()
  def settle(%{preview: %{edit: edit} = preview} = state, pipeline, user) do
    untouched = %{state | preview: %{preview | edit: %{edit | as_call: nil, context: nil}}}

    as_call =
      if edit.as_call == as_call?(untouched, pipeline), do: nil, else: edit.as_call

    context =
      if edit.context == context_rows(untouched, pipeline, user), do: nil, else: edit.context

    update(state, &%{&1 | as_call: as_call, context: context})
  end

  def settle(state, _pipeline, _user), do: state

  @doc "The Request form posted (`request[…]`)."
  @spec change_request(map(), map()) :: map()
  def change_request(state, params),
    do: update(state, &%{&1 | request: FlowRequest.change(&1.request, params)})

  @doc "The Request form with a header row more."
  @spec add_request_header(map()) :: map()
  def add_request_header(%{preview: %{request_base: %{} = base}} = state),
    do: update(state, &%{&1 | request: FlowRequest.add_header(base, &1.request)})

  def add_request_header(state), do: state

  @doc "The Request form without the header row at `index`; :error for none."
  @spec remove_request_header(map(), term()) :: {:ok, map()} | :error
  def remove_request_header(%{preview: %{request_base: %{} = base, edit: edit}} = state, index) do
    with {:ok, request} <- FlowRequest.remove_header(base, edit.request, index),
         do: {:ok, update(state, &%{&1 | request: request})}
  end

  def remove_request_header(_state, _index), do: :error

  @doc """
  The Request form with masked header `ref` open (revealed or overridden)
  or masked again (`FlowRequest.set_open/4`); :error for a ref it does not
  mask.
  """
  @spec set_request_header_open(map(), term(), boolean()) :: {:ok, map()} | :error
  def set_request_header_open(
        %{preview: %{request_base: %{} = base, edit: edit}} = state,
        ref,
        open?
      ) do
    with {:ok, request} <- FlowRequest.set_open(base, edit.request, ref, open?),
         do: {:ok, update(state, &%{&1 | request: request})}
  end

  def set_request_header_open(_state, _ref, _open?), do: :error

  @doc "Back to the recorded values; the sampling stays."
  @spec reset(map()) :: map()
  def reset(state), do: update(state, &new(&1.sampling))

  @doc "The Context group with a row more, for `pipeline` as `user` sees it."
  @spec add_context(map(), map(), term()) :: map()
  def add_context(%{preview: %{edit: _}} = state, pipeline, user) do
    rows = context_rows(state, pipeline, user) ++ [%{"name" => "", "value" => ""}]
    update(state, &%{&1 | context: rows})
  end

  def add_context(state, _pipeline, _user), do: state

  @doc "The Context group without the row at `index` (as posted); :error for none."
  @spec remove_context(map(), String.t(), map(), term()) :: {:ok, map()} | :error
  def remove_context(%{preview: %{edit: _}} = state, index, pipeline, user) do
    rows = context_rows(state, pipeline, user)

    case Integer.parse(to_string(index)) do
      {at, ""} when at >= 0 and at < length(rows) ->
        {:ok, update(state, &%{&1 | context: List.delete_at(rows, at)})}

      _other ->
        :error
    end
  end

  def remove_context(_state, _index, _pipeline, _user), do: :error

  @doc "The sampling control as posted (`sampling[…]`)."
  @spec set_sampling(map(), map()) :: map()
  def set_sampling(state, params),
    do: update(state, &%{&1 | sampling: PreviewFields.posted_sampling(&1.sampling, params)})

  @doc "The next dry run on the whole response body."
  @spec full_body(map()) :: map()
  def full_body(state), do: update(state, &%{&1 | full?: true})

  @doc """
  The sample the next run takes, and the preview with its one run on the
  whole body taken (`full?` moves to `full_ran?`, which the change list
  shows).
  """
  @spec take_sample(map()) :: {map() | nil, map()}
  def take_sample(%{edit: edit} = preview),
    do:
      {sample(edit),
       %{preview | edit: %{edit | full?: false}}
       |> Map.put(:full_ran?, edit.full? and edit.sampling.enabled)}

  # The request as typed, when it differs from the recorded one.
  defp request_values(values, preview) do
    case FlowRequest.values(Map.get(preview, :request_base), preview.edit.request) do
      request when map_size(request) == 0 -> values
      request -> Map.put(values, :request, request)
    end
  end

  defp update(%{preview: %{edit: edit} = preview} = state, fun),
    do: %{state | preview: %{preview | edit: fun.(edit)}}

  defp update(state, _fun), do: state

  defp sample(%{full?: true}), do: nil
  defp sample(%{sampling: %{enabled: false}}), do: nil

  defp sample(%{sampling: sampling}),
    do: %{max_items: sampling.max_items, max_bytes: sampling.max_kb * 1024}

  # The typed values that read back (`PreviewInputs.parse/2`), as values.
  defp parsed_edits(inputs, edits) do
    Map.new(edits, fn {group, typed} ->
      recorded = Map.new(Map.fetch!(inputs, group), &{&1.name, &1.value})

      values =
        for {name, text} <- typed,
            Map.has_key?(recorded, name),
            {:ok, value} <- [PreviewInputs.parse(text, Map.fetch!(recorded, name))],
            into: %{},
            do: {name, value}

      {group, values}
    end)
  end

  defp put_call(edit, fields, params) do
    edit =
      case Map.get(params, "call") do
        %{} = typed -> %{edit | call: PreviewFields.posted_parameter_edits(fields, typed)}
        _none -> edit
      end

    case Map.get(params, "as_call") do
      nil -> edit
      value -> %{edit | as_call: value == "true"}
    end
  end

  defp put_context(edit, %{"context" => %{} = submitted}),
    do: %{edit | context: PreviewFields.posted_context(submitted)}

  defp put_context(edit, _params), do: edit

  # "Run as a call": always for a private pipeline (`Pipelines.Private`),
  # else as switched, else as the dry run has always taken it.
  defp as_call?(%{preview: %{edit: %{as_call: set}}}, pipeline) when is_boolean(set),
    do: set or Private.private?(pipeline)

  defp as_call?(%{preview: %{setup: setup}}, pipeline),
    do: PreviewSetup.call_values(setup.parameters, pipeline) != nil

  defp context_group(state, pipeline, user) do
    edited = state.preview.edit.context
    recorded = recorded_context(state, user)
    names = context_names(state, pipeline, recorded)
    rows = context_rows(state, pipeline, user)

    if rows == [] and (is_nil(edited) or names == []),
      do: nil,
      else: %{
        rows: Enum.map(rows, &%{name: &1["name"], value: &1["value"]}),
        edited?: not is_nil(edited)
      }
  end

  defp context_rows(%{preview: %{edit: %{context: rows}}}, _pipeline, _user) when is_list(rows),
    do: rows

  defp context_rows(state, pipeline, user) do
    recorded = recorded_context(state, user)

    for name <- context_names(state, pipeline, recorded),
        do: %{"name" => name, "value" => Map.get(recorded, name, "")}
  end

  defp context_names(state, pipeline, recorded) do
    own = ContextDeclarations.names(Map.get(pipeline, :context) || [])
    declared = Enum.flat_map(state.wrappers, &Nesting.context_names(&1.pipeline))

    (declared ++ ContextRefs.reads(pipeline) ++ Enum.sort(Map.keys(recorded)))
    |> Enum.uniq()
    |> Enum.reject(&(&1 in own))
  end

  defp recorded_context(%{preview: %{setup: setup}} = state, user),
    do: PreviewSetup.recorded_context(setup.inputs, user, state.tenant_id)

  # The rows with a valid name and a value, typed as the wrapper declaring
  # each gives it (`PreviewSetup.context_values/2`).
  defp context_values(state, pipeline, user) do
    declared = Enum.flat_map(state.wrappers, &(Map.get(&1.pipeline, :context) || []))

    for(
      %{"name" => name, "value" => value} <- context_rows(state, pipeline, user),
      name = String.trim(name),
      CallInputs.name?(name),
      value != "",
      into: %{},
      do: {name, value}
    )
    |> PreviewSetup.unmask_context(
      PreviewSetup.raw_context(state.preview.setup.inputs, state.tenant_id)
    )
    |> PreviewSetup.context_values(declared)
  end
end
