defmodule Alternera.Pipelines.ApiActions do
  @moduledoc """
  The bodies of the pipeline capabilities a program reaches over the
  JSON:API (generic actions on `Pipelines.Pipeline`) and over MCP (actions
  on `Mcp.PipelinesTools`): each surface declares the action's arguments
  and policy, and both run the function here with the action's arguments
  and context, so the two answer the same input with the same result.

  Every function takes the arguments (atom keys, as Ash hands them) and
  the action context (`:actor`, `:tenant`), and returns `{:ok, map}` or
  `{:error, error}`, an Ash error the JSON:API renders with its status
  (a missing pipeline or exchange is 404, a bad argument 400) and MCP as
  its message. A failure is logged before it is returned.
  """

  require Logger
  require Ash.Query

  alias Alternera.Accounts.ApiKey
  alias Alternera.AssistantTraffic
  alias Alternera.DataRedactor
  alias Alternera.MaskingAccess
  alias Alternera.Pipelines.ExchangeExecutions
  alias Alternera.Pipelines.ExchangeSnapshot
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.FlowCheck
  alias Alternera.Pipelines.MatchTest
  alias Alternera.Pipelines.Node
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PipelineExecution
  alias Alternera.Pipelines.Preview
  alias Alternera.Pipelines.PreviewInputs
  alias Alternera.Pipelines.PreviewUpstream
  alias Alternera.Pipelines.RecordedCalls
  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.SavedStepOutputs
  alias Alternera.Pipelines.Step
  alias Alternera.Pipelines.StepKinds
  alias Alternera.Pipelines.StepVars
  alias Alternera.Pipelines.Validation
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Proxy.Preparations.HideAssistantTraffic
  alias Alternera.Proxy.TrafficQuery
  alias Alternera.Settings
  alias Ash.Error.Action.InvalidArgument
  alias Ash.Error.Forbidden
  alias Ash.Error.Query.NotFound

  @doc """
  `Pipelines.Validation.validate/2` on the arguments: a create check, or
  with `pipeline_id` an update check against that stored pipeline.
  """
  @spec validate(map(), map()) :: {:ok, Validation.result()} | {:error, term()}
  def validate(arguments, context) do
    with {:ok, tenant_id} <- tenant(context),
         {:ok, pipeline} <- stored(Map.get(arguments, :pipeline_id), tenant_id, context) do
      # An argument left out arrives as nil; it is not a change.
      attrs = arguments |> Map.delete(:pipeline_id) |> Map.reject(fn {_k, v} -> is_nil(v) end)

      {:ok,
       Validation.validate(attrs,
         tenant_id: tenant_id,
         pipeline: pipeline,
         actor: Map.get(context, :actor)
       )}
    end
  end

  @preview_fields [
    :name,
    :host_pattern,
    :private,
    :conditions,
    :before,
    :implementation,
    :after,
    :on_error,
    :parameters,
    :context,
    :deadline_ms,
    :body_max_bytes,
    :over_limit
  ]

  @doc """
  `Pipelines.Preview` of a pipeline against a recorded exchange, as the
  editor's preview shows it: masked for the actor, made JSON-ready
  (`Preview.external/1`). Nothing is sent, recorded or written.

  The pipeline is the stored one (`pipeline_id`) with any of
  #{Enum.map_join(@preview_fields, ", ", &"`#{&1}`")} given replacing its
  own, or, without `pipeline_id`, those given alone (an unsaved
  pipeline); either asks the right to write the pipeline (to update the
  stored one, to create one otherwise), since the steps given run on the
  exchange as recorded, and a preview of the stored pipeline alone asks
  only membership. The exchange is `exchange_id`, else the stored pipeline's
  linked exchange, else the pipeline's copy of it once it is no longer
  stored. The result carries `exchange`: its id, and `copy_at` when the
  copy was used.

  Options:

    * `:draft` — the fields of a shared draft (`Editing.Document.to_stored/1`),
      which replace the stored pipeline's wholesale, a field the draft
      cleared included; the fields among the arguments are then ignored.
    * `:outcomes_only` — answer only what the pipeline's configuration
      decided, no recorded value (`outcomes_only/2`): whether it matched,
      each step's outcome, how each phase stopped, which header names
      changed and whether a body did.
  """
  @spec preview(map(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def preview(arguments, context, opts \\ []) do
    actor = Map.get(context, :actor)
    draft = Keyword.get(opts, :draft)

    with :ok <- check_body_limit(draft || arguments),
         {:ok, tenant_id} <- tenant(context),
         {:ok, stored} <-
           stored_with_copies(Map.get(arguments, :pipeline_id), tenant_id, context),
         :ok <- may_preview(stored, draft, arguments, actor, tenant_id),
         {:ok, exchange, source} <-
           preview_exchange(Map.get(arguments, :exchange_id), stored, actor, tenant_id) do
      pipeline =
        case draft do
          nil -> preview_pipeline(stored, arguments, tenant_id)
          draft -> stored |> preview_pipeline(%{}, tenant_id) |> Map.merge(draft_fields(draft))
        end

      recorded = recorded_inputs(stored, draft, source, actor, tenant_id)
      outputs = recorded_step_outputs(pipeline, source, actor, tenant_id)

      if Keyword.get(opts, :outcomes_only, false),
        do: run_outcomes(pipeline, exchange, source, recorded, outputs),
        else:
          run_preview(pipeline, exchange, source, actor, tenant_id,
            inputs: preview_inputs(arguments, recorded, actor, tenant_id),
            outer: recorded.outer,
            outer_vars: recorded.outer_vars,
            marks: recorded.marks,
            recorded_outputs: outputs
          )
    end
  end

  # A preview of the stored pipeline as it is asks no more than a read of
  # it. One of a draft or of given fields runs steps the caller wrote on
  # the exchange as recorded and on the tenant's stores (a Script's
  # `store.get` reads for real in a dry run), and the result is masked by
  # position only (`Preview.mask/3`): a step that copies a masked header to
  # another name, or a store marked Secret into an error text, would show
  # it. So it asks the right to write that pipeline: to update the stored
  # one, or to create one when none is stored.
  defp may_preview(stored, draft, arguments, actor, tenant_id) do
    cond do
      is_nil(draft) and given_fields(arguments) == %{} -> :ok
      is_nil(stored) -> may_create(actor, tenant_id)
      true -> may_save(stored, nil, actor, tenant_id)
    end
  end

  # The outputs of the calls the steps made on the previewed exchange
  # (`recorded_outputs/4`). The copy of a deleted exchange holds them.
  defp recorded_step_outputs(pipeline, %{copy: copy}, _actor, _tenant_id),
    do: ExchangeSnapshot.recorded_outputs(copy, pipeline)

  defp recorded_step_outputs(pipeline, %{id: exchange_id}, actor, tenant_id),
    do: recorded_outputs(pipeline, exchange_id, actor, tenant_id)

  # What the pipelines around the stored one did on the previewed exchange
  # (`PreviewInputs`), as the editor reads it: the variables and context
  # they wrote, which the preview starts from; the pipelines placed before
  # it (`outer`), whose request-side On error takes what this one leaves
  # unanswered and whose response side runs on the way out
  # (`Preview.run/3`'s `:outer`); and the header marks of their steps. A
  # draft's priority places it, as the editor's form does. None for an
  # unsaved pipeline (no execution names it). The copy of a deleted
  # exchange holds its executions.
  defp recorded_inputs(nil, _draft, _source, _actor, _tenant_id), do: PreviewInputs.none()

  defp recorded_inputs(stored, draft, %{copy: copy}, actor, tenant_id) do
    priority = Map.get(draft || %{}, :priority) || stored.priority

    copy
    |> ExchangeExecutions.from_copy(actor, tenant_id)
    |> PreviewInputs.of_executions(stored.id, priority)
    |> PreviewInputs.with_states(tenant_id)
  end

  defp recorded_inputs(stored, draft, source, actor, tenant_id) do
    priority = Map.get(draft || %{}, :priority) || stored.priority
    PreviewInputs.load(source.id, stored.id, priority, actor, tenant_id)
  end

  defp draft_fields(draft) do
    draft
    |> Map.take(@preview_fields)
    |> Map.new(fn
      {key, nil} when key in [:conditions, :before, :implementation, :after, :on_error] ->
        {key, []}

      {key, nil} when key == :host_pattern ->
        {key, ""}

      entry ->
        entry
    end)
  end

  # The preview holds a body by the limit it is given as live traffic would
  # (`BodyRewrite.hold_cap/3`, which reads anything but "bypass" as a
  # refusal), so a given limit is checked as the pipeline's attributes are.
  defp check_body_limit(arguments) do
    limit = Map.get(arguments, :body_max_bytes)
    over_limit = Map.get(arguments, :over_limit)

    cond do
      over_limit not in [nil, "refuse", "bypass", "warn"] ->
        {:error, invalid(:over_limit, "must be refuse, bypass or warn")}

      not (is_nil(limit) or (is_integer(limit) and limit >= 0)) ->
        {:error,
         invalid(:body_max_bytes, "must be 0 (up to the instance's ceiling) or a number of bytes")}

      true ->
        :ok
    end
  end

  # The pipeline a preview runs: the stored one's fields, those given
  # replacing them, and the stored outputs of its played steps (never
  # given: they are made by playing).
  @doc """
  The pipeline fields of `arguments` a preview takes as a draft (the
  given, non-nil ones): what `POST /pipelines/preview` replaces a stored
  pipeline's fields with. Pipeline tests run a draft from the same fields
  (spec 067, `PipelineTestApi.run_draft/2`).
  """
  @spec given_fields(map()) :: map()
  def given_fields(arguments),
    do: arguments |> Map.take(@preview_fields) |> Map.reject(fn {_k, v} -> is_nil(v) end)

  defp preview_pipeline(stored, arguments, tenant_id) do
    base =
      case stored do
        nil ->
          %{
            host_pattern: "",
            conditions: [],
            before: [],
            implementation: [],
            after: [],
            on_error: []
          }

        pipeline ->
          pipeline
          |> Map.take([:id | @preview_fields])
          |> Map.put(:step_outputs, loaded_map(Map.get(pipeline, :step_outputs)))
      end

    base |> Map.merge(given_fields(arguments)) |> Map.put(:tenant_id, tenant_id)
  end

  defp loaded_map(%{} = map) when not is_struct(map), do: map
  defp loaded_map(_not_loaded), do: %{}

  # ── played steps ────────────────────────────────────────────────────────

  @doc """
  Plays step `step_id` of stored pipeline `pipeline_id`: runs the preview
  (`Pipelines.Preview.run/3` with `play:`) against `exchange_id`, else the
  linked exchange or its copy, with that one step run for real. Its call is
  sent as the step's client and recorded with the preview's exchange as
  its parent. On success the output is saved
  (`Pipelines.SavedStepOutputs.entry/2`, action `:save_step_output`) and the
  answer is the preview run again on it, masked, with `played`: the step id
  and whether its writes were kept. A play whose step failed saves nothing
  and answers the playing run, with `played` nil.

  `step_id` `"__upstream__"` (`PreviewUpstream.key/0`) plays the upstream
  call instead: the request as the request side leaves it, sent straight
  to the upstream of a forward-door exchange and not recorded; its response
  is what later previews run the response side on.

  `pipeline` may be given (the editor's unsaved flow and On error, atom keys as
  `Preview.run/3` takes them) to play the step as the editor holds it;
  the output still goes on the stored pipeline. Refused before anything is
  sent unless the actor may update the pipeline.
  """
  @spec run_step(map(), map()) :: {:ok, map()} | {:error, term()}
  def run_step(arguments, context) do
    actor = Map.get(context, :actor)
    step_id = Map.get(arguments, :step_id)

    with {:ok, tenant_id} <- tenant(context),
         {:ok, stored} <- required_pipeline(arguments, tenant_id, context),
         :ok <- may_save(stored, step_id, actor, tenant_id),
         pipeline = Map.get(arguments, :pipeline) || preview_pipeline(stored, %{}, tenant_id),
         pipeline = Map.put(pipeline, :step_outputs, loaded_map(stored.step_outputs)),
         :ok <- playable_step(pipeline, step_id),
         {:ok, exchange, source} <-
           preview_exchange(Map.get(arguments, :exchange_id), stored, actor, tenant_id),
         {:ok, result} <- run_play(pipeline, exchange, source, step_id, tenant_id) do
      case result.played do
        %{played: played} ->
          entry =
            played
            |> SavedStepOutputs.entry(%{
              tenant_id: tenant_id,
              source: "run",
              ran_by_user_id: actor_id(actor),
              preview_exchange_id: source.id
            })
            |> kept_upstream_body(step_id, tenant_id, stored.id)

          with {:ok, saved} <- save_output(stored, step_id, entry, actor, tenant_id) do
            pipeline = Map.put(pipeline, :step_outputs, saved.step_outputs)

            with {:ok, shown} <- run_preview(pipeline, exchange, source, actor, tenant_id) do
              {:ok,
               Map.put(shown, :run, %{
                 step_id: step_id,
                 writes_kept: entry["writes_kept"],
                 exchange_id: entry["exchange_id"]
               })}
            end
          end

        nil ->
          Logger.info("Pipeline #{stored.id}: playing step #{step_id} saved nothing")
          {:ok, result |> shown(source, actor, tenant_id) |> Map.put(:run, nil)}
      end
    end
  end

  @doc """
  Calls the upstream (`PreviewUpstream.key/0`) for a pipeline that is not
  stored yet: `pipeline` is the editor's (atom keys, as `Preview.run/3`
  takes it), `exchange_id` the exchange the preview runs on. Nothing is
  saved; the answer is `%{entry: entry | nil, play_error: message | nil}`,
  `entry` the kept copy as `SavedStepOutputs.entry/2` makes it (redacted), for
  the editor to hold and preview on until the pipeline is created
  (`keep_upstream_output/3`); the editor runs its own preview on it, so
  none is run here. Refused before anything is sent unless the actor may
  create pipelines in the tenant. A call that failed has a nil `entry`
  and the sender's error in `play_error`.
  """
  @spec call_upstream(map(), map()) :: {:ok, map()} | {:error, term()}
  def call_upstream(arguments, context) do
    actor = Map.get(context, :actor)
    key = PreviewUpstream.key()

    with {:ok, tenant_id} <- tenant(context),
         :ok <- may_create(actor, tenant_id),
         {:ok, pipeline} <- unsaved_pipeline(arguments),
         {:ok, exchange, source} <-
           preview_exchange(Map.get(arguments, :exchange_id), %{}, actor, tenant_id),
         {:ok, result} <- run_play(pipeline, exchange, source, key, tenant_id) do
      case result.played do
        %{played: played} ->
          entry =
            SavedStepOutputs.entry(played, %{
              tenant_id: tenant_id,
              source: "run",
              ran_by_user_id: actor_id(actor),
              preview_exchange_id: source.id
            })

          {:ok, %{entry: entry, play_error: nil}}

        nil ->
          Logger.info("Calling the upstream for an unsaved pipeline kept nothing")
          {:ok, %{entry: nil, play_error: get_in(result, [:upstream, :play_error])}}
      end
    end
  end

  @doc """
  Saves `entry`, an upstream call made before pipeline `pipeline_id` was
  stored (`call_upstream/2`), as its output, its body moved to the
  pipeline's file when it is over 64 KB (`PreviewUpstream.keep_body/3`).
  """
  @spec keep_upstream_output(String.t(), map(), map()) :: {:ok, Pipeline.t()} | {:error, term()}
  def keep_upstream_output(pipeline_id, entry, context) do
    actor = Map.get(context, :actor)
    key = PreviewUpstream.key()

    with {:ok, tenant_id} <- tenant(context),
         {:ok, stored} <- stored_with_copies(pipeline_id, tenant_id, context),
         :ok <- may_save(stored, key, actor, tenant_id) do
      entry = PreviewUpstream.keep_body(entry, tenant_id, stored.id)
      save_output(stored, key, entry, actor, tenant_id)
    end
  end

  defp unsaved_pipeline(arguments) do
    case Map.get(arguments, :pipeline) do
      %{} = pipeline ->
        {:ok, pipeline}

      _none ->
        Logger.info("An upstream call was asked for without the pipeline")
        {:error, invalid(:pipeline, "the pipeline as the editor holds it is needed")}
    end
  end

  # Whether the actor may create pipelines in the tenant: an unsaved
  # pipeline's call is asked before it is sent.
  defp may_create(actor, tenant_id) do
    case Ash.can({Pipeline, :create, %{tenant_id: tenant_id}}, actor,
           tenant: tenant_id,
           return_forbidden_error?: true,
           maybe_is: false
         ) do
      {:ok, true} ->
        :ok

      {:ok, false, error} ->
        Logger.warning(
          "#{inspect(actor_id(actor))} may not preview or call the upstream for a new " <>
            "pipeline in tenant #{tenant_id} (the right to create pipelines is needed)"
        )

        {:error, error}

      {:ok, false} ->
        Logger.warning(
          "#{inspect(actor_id(actor))} may not preview or call the upstream for a new " <>
            "pipeline in tenant #{tenant_id} (the right to create pipelines is needed)"
        )

        {:error, Forbidden.exception([])}

      {:error, error} ->
        Logger.error(
          "Could not check whether #{inspect(actor_id(actor))} may create pipelines " <>
            "in tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  @doc """
  Drops the saved output of step `step_id` of stored pipeline
  `pipeline_id`. Answers `%{step_id, forgotten: boolean}`.
  """
  @spec forget_step_output(map(), map()) :: {:ok, map()} | {:error, term()}
  def forget_step_output(arguments, context) do
    actor = Map.get(context, :actor)
    step_id = Map.get(arguments, :step_id)

    with {:ok, tenant_id} <- tenant(context),
         {:ok, stored} <- required_pipeline(arguments, tenant_id, context),
         :ok <- may_save(stored, step_id, actor, tenant_id) do
      had? = Map.has_key?(loaded_map(stored.step_outputs), step_id)

      case stored
           |> Ash.Changeset.for_update(:drop_step_output, %{step_id: step_id},
             actor: actor,
             tenant: tenant_id
           )
           |> Ash.update() do
        {:ok, _pipeline} ->
          if step_id == PreviewUpstream.key(),
            do: PreviewUpstream.forget_body(tenant_id, stored.id)

          {:ok, %{step_id: step_id, forgotten: had?}}

        {:error, error} ->
          Logger.error(
            "Pipeline #{stored.id}: failed to forget the output of step #{step_id}: " <>
              inspect(error)
          )

          {:error, error}
      end
    end
  end

  @doc """
  Saves, as the output of step `step_id` of stored pipeline `pipeline_id`,
  the call that step made when an exchange went through the pipeline on
  live traffic: `exchange_id`, else the pipeline's linked exchange. Reads
  the pipeline's execution for that exchange, the exchange the step's last
  call recorded, and has the plugin build the output from it
  (`replay_recorded/2`). Sends nothing. The output is saved under the
  fingerprint the preview resolves now, so it reads as current until the
  step changes. Answers the preview run on it, as `run_step/2` does,
  `source` "recorded".
  """
  @spec use_recorded_call(map(), map()) :: {:ok, map()} | {:error, term()}
  def use_recorded_call(arguments, context) do
    actor = Map.get(context, :actor)
    step_id = Map.get(arguments, :step_id)

    with {:ok, tenant_id} <- tenant(context),
         {:ok, stored} <- required_pipeline(arguments, tenant_id, context),
         :ok <- may_save(stored, step_id, actor, tenant_id),
         pipeline = Map.get(arguments, :pipeline) || preview_pipeline(stored, %{}, tenant_id),
         pipeline = Map.put(pipeline, :step_outputs, loaded_map(stored.step_outputs)),
         {:ok, module} <- outside_step(pipeline, step_id),
         {:ok, exchange_id} <- recorded_exchange_id(arguments, stored),
         {:ok, call_id} <- recorded_call_id(stored.id, exchange_id, step_id, actor, tenant_id),
         {:ok, call} <- read_call(call_id, actor, tenant_id),
         {:ok, opts} <- step_opts(module, prepared_steps(pipeline), step_id),
         {:ok, writes, summary, record} <- replay(module, opts, call, step_id),
         {:ok, exchange, source} <-
           preview_exchange(Map.get(arguments, :exchange_id), stored, actor, tenant_id) do
      fingerprint = dry_fingerprint(pipeline, exchange, step_id)

      entry =
        SavedStepOutputs.entry(
          %{
            plugin: StepKinds.meta(module).id,
            fingerprint: fingerprint,
            writes: writes,
            summary: summary,
            record: record
          },
          %{
            tenant_id: tenant_id,
            source: "recorded",
            ran_by_user_id: actor_id(actor),
            preview_exchange_id: source.id
          }
        )

      with {:ok, saved} <- save_output(stored, step_id, entry, actor, tenant_id),
           pipeline = Map.put(pipeline, :step_outputs, saved.step_outputs),
           {:ok, shown} <- run_preview(pipeline, exchange, source, actor, tenant_id) do
        {:ok,
         Map.put(shown, :run, %{
           step_id: step_id,
           writes_kept: entry["writes_kept"],
           exchange_id: call_id
         })}
      end
    end
  end

  @doc """
  The calls each step of `pipeline_id` made when `exchange_id` went through
  it on live traffic, `%{step_id => call exchange id}`, from the pipeline's
  newest execution for that exchange, or, when the exchange reached it only
  through another pipeline's Call step, from that call's record
  (`recorded_entries/4`); `%{}` without either (a failed read is logged).
  The editor offers "Use the recorded call" for these steps.
  """
  @spec recorded_calls(String.t(), String.t() | nil, term(), String.t()) :: map()
  def recorded_calls(_pipeline_id, nil, _actor, _tenant_id), do: %{}

  def recorded_calls(pipeline_id, exchange_id, actor, tenant_id) do
    pipeline_id
    |> recorded_entries(exchange_id, actor, tenant_id)
    |> recorded_calls_of()
  end

  @doc """
  `recorded_calls/4` of the step entries `recorded_steps/4` already read.
  """
  @spec recorded_calls_of([map()]) :: map()
  def recorded_calls_of(steps) do
    Enum.reduce(steps, %{}, fn step, acc ->
      case {detail(step, :id), last_call_id(step)} do
        {id, call} when is_binary(id) and is_binary(call) -> Map.put(acc, id, call)
        _other -> acc
      end
    end)
  end

  @doc """
  The outputs a preview of `pipeline` against `exchange_id` takes for its
  steps that reach outside and have no saved output, `%{pipeline_id =>
  %{step_id => entry}}`, or a list of entries in call order for a step
  that called more than once (the `:recorded_outputs` of `Preview.run/3`): each
  built, as "Use the recorded call" builds one, from the call the step made
  when the exchange went through the pipeline on live traffic. That covers
  the pipeline's own steps and those of the pipelines its Call steps ran,
  each under that pipeline's id. A pipeline the exchange reached only
  through another's Call step (a callee opened from its caller's editor)
  reads the call's record in the caller's execution (`recorded_entries/4`).
  Read from the recording: nothing is sent. `%{}` without either; a call
  that can no longer be read or used is left out (logged).
  """
  @spec recorded_outputs(map(), String.t() | nil, term(), String.t()) :: map()
  def recorded_outputs(%{id: id} = pipeline, exchange_id, actor, tenant_id)
      when is_binary(id) and is_binary(exchange_id) do
    recorded_outputs(pipeline, exchange_id, actor, tenant_id, nil)
  end

  def recorded_outputs(_pipeline, _exchange_id, _actor, _tenant_id), do: %{}

  @doc """
  `recorded_outputs/4` from the step entries `recorded_steps/4` already
  read for `pipeline` on `exchange_id` (nil: read them here).
  """
  @spec recorded_outputs(map(), String.t() | nil, term(), String.t(), [map()] | nil) :: map()
  def recorded_outputs(%{id: id} = pipeline, exchange_id, actor, tenant_id, steps)
      when is_binary(id) and is_binary(exchange_id) do
    {outputs, _callees} =
      (steps || recorded_entries(id, exchange_id, actor, tenant_id))
      |> collect_recorded(pipeline, {%{}, %{}}, {exchange_id, actor, tenant_id}, 0)

    outputs
  end

  def recorded_outputs(_pipeline, _exchange_id, _actor, _tenant_id, _steps), do: %{}

  @doc """
  The step entries recorded for `pipeline_id` on `exchange_id` that
  `recorded_outputs/4` and `recorded_calls/4` both start from (see
  `recorded_entries/4`), read once for a caller that needs both
  (`recorded_outputs/5`, `recorded_calls_of/1`).
  """
  @spec recorded_steps(String.t(), String.t(), term(), String.t()) :: [map()]
  def recorded_steps(pipeline_id, exchange_id, actor, tenant_id),
    do: recorded_entries(pipeline_id, exchange_id, actor, tenant_id)

  @doc """
  `recorded_outputs/4` of a stored pipeline, its saved outputs ignored, for
  the copy of a connected exchange (`Changes.SnapshotLinkedExchange`): the
  saved outputs may be forgotten later, and a preview prefers them anyway
  (`ExchangeSnapshot.recorded_outputs/2`).
  """
  @spec recorded_outputs_of_stored(Pipeline.t(), String.t(), term(), String.t()) :: map()
  def recorded_outputs_of_stored(%Pipeline{} = stored, exchange_id, actor, tenant_id) do
    stored
    |> preview_pipeline(%{}, tenant_id)
    |> Map.put(:step_outputs, %{})
    |> recorded_outputs(exchange_id, actor, tenant_id)
  end

  # A call's entry lists the called pipeline's step outcomes under `calls`;
  # they are found under the called pipeline's id, as far down as calls
  # nest. A step that called pipelines itself (a Script's `pipeline.call`)
  # lists one call entry per call under its `calls` (`RecordedCalls`).
  # The accumulator is `{outputs, callees}`: each called pipeline is read
  # once however many times it was called.
  defp collect_recorded(entries, pipeline, acc, read, depth) do
    Enum.reduce(entries, acc, fn entry, {outputs, callees} = acc ->
      step_id = detail(entry, :id)

      cond do
        not is_binary(step_id) ->
          acc

        RecordedCalls.call?(entry) ->
          if depth < Runner.max_call_depth(),
            do: recorded_in_callee(entry, pipeline, acc, read, depth),
            else: acc

        detail(entry, :plugin) in FlowCheck.opener_plugins() ->
          {put_refusal(outputs, pipeline, step_id, entry), callees}

        true ->
          case RecordedCalls.nested(entry) do
            [_ | _] = nested -> collect_recorded(nested, pipeline, acc, read, depth)
            [] -> {recorded_step(outputs, pipeline, step_id, entry, read), callees}
          end
      end
    end)
  end

  defp recorded_step(outputs, pipeline, step_id, entry, read) do
    with false <- saved_output?(pipeline, step_id),
         call_id when is_binary(call_id) <- last_call_id(entry) do
      put_recorded(outputs, pipeline, step_id, call_id, entry, read)
    else
      _saved_or_no_call -> outputs
    end
  end

  # A Throttle or Circuit breaker step that refused the exchange, failing
  # or skipping to After: the preview refuses it again (`Runner`'s
  # `with_recorded_refusal/4`), as the step is now set to. One that let it
  # through needs nothing, a dry run lets it through.
  defp put_refusal(acc, pipeline, step_id, entry) do
    case refused_type(entry) do
      type when is_binary(type) ->
        refusal = %{"refused" => %{"type" => type, "message" => detail(entry, :error)}}
        Map.update(acc, pipeline.id, %{step_id => refusal}, &Map.put(&1, step_id, refusal))

      nil ->
        acc
    end
  end

  defp refused_type(entry) do
    case detail(entry, :outcome) do
      outcome when outcome in ["failed", :failed] ->
        detail(entry, :error_type)

      outcome when outcome in ["responded", :responded] ->
        entry |> detail(:summary) |> detail(:refused)

      _let_through ->
        nil
    end
  end

  defp saved_output?(pipeline, step_id),
    do: is_map_key(Map.get(pipeline, :step_outputs) || %{}, step_id)

  # The pipeline the Call step called is the one its entry recorded
  # (`summary.pipeline_id`): the step may have been pointed elsewhere since,
  # or have taken its target from a variable. An entry recorded without it
  # falls back to the step's settings.
  defp recorded_in_callee(entry, pipeline, {outputs, callees}, read, depth) do
    callee_id =
      case RecordedCalls.callee_id(entry) do
        id when is_binary(id) -> String.trim(id)
        _not_recorded -> configured_callee(pipeline, detail(entry, :id))
      end

    {callee, callees} = read_callee(callee_id, callees, read)

    case callee do
      {:ok, callee} ->
        entry
        |> RecordedCalls.nested()
        |> collect_recorded(callee, {outputs, callees}, read, depth + 1)

      other ->
        Logger.info(
          "Pipeline #{inspect(Map.get(pipeline, :id))}: the pipeline step " <>
            "#{inspect(detail(entry, :id))} called could not be read for its recorded calls: " <>
            inspect(other)
        )

        {outputs, callees}
    end
  end

  # The called pipeline in preview form, read once per walk (`callees`).
  defp read_callee(id, callees, {_exchange_id, actor, tenant_id}) when is_binary(id) do
    case Map.fetch(callees, id) do
      {:ok, read} ->
        {read, callees}

      :error ->
        read =
          case Ash.get(Pipeline, id, actor: actor, tenant: tenant_id) do
            {:ok, %Pipeline{} = stored} -> {:ok, preview_pipeline(stored, %{}, tenant_id)}
            other -> other
          end

        {read, Map.put(callees, id, read)}
    end
  end

  defp read_callee(id, callees, _read), do: {{:no_callee, id}, callees}

  defp configured_callee(pipeline, step_id) do
    case find_step(pipeline, step_id) do
      %{} = node ->
        get_in(node, ["settings", "pipeline_id"]) || get_in(node, [:settings, :pipeline_id])

      nil ->
        nil
    end
  end

  defp put_recorded(acc, pipeline, step_id, call_id, entry, {exchange_id, actor, tenant_id}) do
    meta = %{tenant_id: tenant_id, source: "recorded", preview_exchange_id: exchange_id}
    # The recorded call's own fingerprint, so the preview reads it as
    # current while the step resolves the same call.
    fingerprint = entry |> detail(:summary) |> detail(:fingerprint)

    with {:ok, call} <- read_call(call_id, actor, tenant_id),
         {:ok, output} <- output_from_call(pipeline, step_id, call, fingerprint, meta) do
      Map.update(acc, pipeline.id, %{step_id => output}, &add_output(&1, step_id, output))
    else
      other ->
        Logger.info(
          "Pipeline #{inspect(Map.get(pipeline, :id))}: the call step #{step_id} recorded " <>
            "(exchange #{call_id}) cannot stand in for it in a preview: #{inspect(other)}"
        )

        acc
    end
  end

  # A step that called once holds its output; one that called again (in a
  # For each, or in a pipeline called more than once) holds a list in the
  # order the calls were made, which the preview takes one by one
  # (`Runner`'s `recorded_output/3`).
  defp add_output(by_step, step_id, output) do
    Map.update(by_step, step_id, output, fn
      prior when is_list(prior) -> prior ++ [output]
      prior -> [prior, output]
    end)
  end

  @doc """
  The output a step that reaches outside takes from one call it made, as
  "Use the recorded call" builds it (`Pipelines.SavedStepOutputs.entry/2`):
  the step's plugin replays `call` with the step's settings in `pipeline`
  (stored form). `call` holds a recorded exchange's fields (`status_code`,
  `response_headers`, the response body columns, `method`, `url`,
  `request_headers`): a recorded exchange, or a pipeline test's call stub
  (spec 067). `meta` is `SavedStepOutputs.entry/2`'s. `steps` is
  `prepared_steps/1` of `pipeline`, for a caller that replays several calls
  of one pipeline (a test's call stubs): preparing it is most of the cost,
  and nil prepares it here.
  """
  @spec output_from_call(map(), String.t(), map(), String.t() | nil, map(), [map()] | nil) ::
          {:ok, map()} | {:error, term()}
  def output_from_call(pipeline, step_id, call, fingerprint, meta, steps \\ nil) do
    with {:ok, module} <- outside_step(pipeline, step_id),
         {:ok, opts} <- step_opts(module, steps || prepared_steps(pipeline), step_id),
         {:ok, writes, summary, record} <- replay(module, opts, call, step_id) do
      {:ok,
       SavedStepOutputs.entry(
         %{
           plugin: StepKinds.meta(module).id,
           fingerprint: fingerprint,
           writes: writes,
           summary: summary,
           record: record
         },
         meta
       )}
    end
  end

  @doc """
  What a live call answered as `call` fails step `step_id` with, as its
  plugin judges it against the step's settings (`replay_failure/2`: a
  Request step's `success_statuses` and `retry`), or nil when the step
  takes the answer or its plugin has no such rule. For a pipeline test's
  call stubs (`Pipelines.TestRun`); a preview replays a recorded call
  whatever it answered.

  `opts`: `:steps` as in `output_from_call/6`, and `:tenant_id`, the tenant
  the run is for. With it the failure is cut at that tenant's error body
  cap, as a live one is, and is built from the call as the tenant's
  recording would keep it (`DataRedactor`: header values by name, the URL's
  query, a text body by the body patterns), as the output the step takes
  on success is (`SavedStepOutputs.entry/2`).
  """
  @spec call_failure(map(), String.t(), map(), keyword()) :: map() | nil
  def call_failure(pipeline, step_id, call, opts \\ []) do
    tenant_id = Keyword.get(opts, :tenant_id)
    steps = Keyword.get(opts, :steps) || prepared_steps(pipeline)

    with {:ok, module} <- outside_step(pipeline, step_id),
         true <- function_exported?(module, :replay_failure, 2),
         {:ok, step_opts} <- step_opts(module, steps, step_id) do
      module.replay_failure(
        Map.put(step_opts, :tenant_id, tenant_id),
        redacted_call(call, tenant_id)
      )
    else
      _no_rule -> nil
    end
  end

  defp redacted_call(call, nil), do: call

  defp redacted_call(call, tenant_id) do
    call
    |> redact_field(:response_headers, &is_map/1, &DataRedactor.redact_headers(&1, tenant_id))
    |> redact_field(:url, &is_binary/1, &DataRedactor.redact_url_query(&1, tenant_id))
    |> redact_field(
      :response_text_body,
      &is_binary/1,
      &DataRedactor.redact_body(&1, tenant_id, :response)
    )
  end

  defp redact_field(call, key, fits?, redact) do
    case Map.get(call, key) do
      nil -> call
      value -> if fits?.(value), do: Map.put(call, key, redact.(value)), else: call
    end
  end

  @doc """
  A function that judges a call of a stored pipeline's step
  (`call_failure/4`), `fn step_id, call -> failure | nil end`: the pipeline
  is read and prepared once, at the first call. A pipeline that cannot be
  read judges every call as taken (nil), logged.
  """
  @spec call_judge(String.t(), term(), String.t()) :: (String.t(), map() -> map() | nil)
  def call_judge(pipeline_id, actor, tenant_id) do
    case Ash.get(Pipeline, pipeline_id, actor: actor, tenant: tenant_id) do
      {:ok, %Pipeline{} = stored} ->
        pipeline = preview_pipeline(stored, %{}, tenant_id)
        steps = prepared_steps(pipeline)
        &call_failure(pipeline, &1, &2, steps: steps, tenant_id: tenant_id)

      other ->
        Logger.warning(
          "Pipeline #{inspect(pipeline_id)} could not be read to judge its steps' " <>
            "recorded calls: #{inspect(other)}"
        )

        fn _step_id, _call -> nil end
    end
  end

  defp run_play(pipeline, exchange, source, step_id, tenant_id) do
    {:ok, Preview.run(pipeline, exchange, play: step_id)}
  rescue
    error ->
      Logger.error(
        "Pipeline #{inspect(Map.get(pipeline, :id))} of tenant #{tenant_id}: playing step " <>
          "#{step_id} against exchange #{source.id} failed: " <>
          Exception.format(:error, error, __STACKTRACE__)
      )

      {:error, "Playing the step failed: #{Exception.message(error)}"}
  end

  # `final` first: what the client gets, after the way out, so a reader
  # does not take this pipeline's own `response.after` for it.
  defp shown(result, source, actor, tenant_id, marks \\ %{}) do
    masked = Preview.mask(result, MaskingAccess.scope(actor, tenant_id), marks)

    masked
    |> Map.put(:final, Preview.final(masked))
    |> Map.put(:exchange, source)
    |> Preview.external()
  end

  # The fingerprint the step's dry run resolves on `exchange` now.
  defp dry_fingerprint(pipeline, exchange, step_id) do
    result = Preview.run(Map.put(pipeline, :step_outputs, %{}), exchange)

    result
    |> all_outcomes()
    |> Enum.find_value(fn outcome ->
      if Map.get(outcome, :id) == step_id,
        do: get_in(outcome, [:summary, :fingerprint])
    end)
  rescue
    error ->
      Logger.error(
        "Pipeline #{inspect(Map.get(pipeline, :id))}: the preview to fingerprint step " <>
          "#{step_id} failed: " <> Exception.format(:error, error, __STACKTRACE__)
      )

      nil
  end

  defp all_outcomes(result) do
    bodies =
      for {_side, %{outcomes: outcomes}} <- Map.get(result, :bodies, %{}),
          do: outcomes

    response = (Map.get(result, :response) || %{}) |> Map.get(:outcomes, [])
    Enum.concat([result.request_outcomes, response | bodies])
  end

  defp required_pipeline(arguments, tenant_id, context) do
    case Map.get(arguments, :pipeline_id) do
      id when is_binary(id) ->
        stored_with_copies(id, tenant_id, context)

      _none ->
        Logger.info("A played step was asked for without a pipeline")
        {:error, invalid(:pipeline_id, "a played step's output is kept on a saved pipeline")}
    end
  end

  # The stored pipeline with the private copies a preview reads: its linked
  # exchange's copy and the outputs of its played steps.
  defp stored_with_copies(nil, _tenant_id, _context), do: {:ok, nil}

  defp stored_with_copies(id, tenant_id, context) do
    Pipeline
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.ensure_selected([
      :step_outputs,
      :linked_exchange_snapshot,
      :linked_exchange_snapshot_at
    ])
    |> Ash.read_one(actor: Map.get(context, :actor), tenant: tenant_id)
    |> case do
      {:ok, %Pipeline{} = pipeline} ->
        {:ok, pipeline}

      {:ok, nil} ->
        Logger.info("Pipeline #{id} of tenant #{tenant_id} is not stored")
        {:error, NotFound.exception(resource: Pipeline, primary_key: id)}

      {:error, error} ->
        Logger.warning(
          "Pipeline #{id} of tenant #{tenant_id} could not be read: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  # Whether the actor may write the pipeline's saved outputs, asked before
  # anything is sent: the save comes after the call.
  defp may_save(stored, step_id, actor, tenant_id) do
    subject = {stored, :save_step_output, %{step_id: step_id || "", entry: %{}}}

    case Ash.can(subject, actor,
           tenant: tenant_id,
           return_forbidden_error?: true,
           maybe_is: false
         ) do
      {:ok, true} ->
        :ok

      {:ok, false, error} ->
        log_refused(stored, actor)
        {:error, error}

      {:ok, false} ->
        log_refused(stored, actor)
        {:error, Forbidden.exception([])}

      {:error, error} ->
        Logger.error(
          "Pipeline #{stored.id}: could not check whether #{inspect(actor_id(actor))} may " <>
            "save step outputs: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  defp log_refused(stored, actor) do
    Logger.warning(
      "Pipeline #{stored.id}: #{inspect(actor_id(actor))} may not preview a draft, play or " <>
        "save step outputs (the right to edit the pipeline is needed)"
    )
  end

  defp save_output(stored, step_id, entry, actor, tenant_id) do
    stored
    |> Ash.Changeset.for_update(:save_step_output, %{step_id: step_id, entry: entry},
      actor: actor,
      tenant: tenant_id
    )
    # `step_outputs` is not selected by default: without this the record
    # comes back with it nil, and the preview run on it shows no output.
    |> Ash.Changeset.ensure_selected([:step_outputs])
    |> Ash.update()
    |> case do
      {:ok, pipeline} ->
        {:ok, pipeline}

      {:error, error} ->
        Logger.error(
          "Pipeline #{stored.id}: failed to save the output of step #{step_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  # The upstream call's response body over 64 KB goes to the pipeline's
  # file rather than its row (`PreviewUpstream.keep_body/3`), after the
  # entry's redaction, so the file holds what the entry would.
  defp kept_upstream_body(entry, step_id, tenant_id, pipeline_id) do
    if step_id == PreviewUpstream.key(),
      do: PreviewUpstream.keep_body(entry, tenant_id, pipeline_id),
      else: entry
  end

  # A step that can be played: the upstream call (`PreviewUpstream.key/0`),
  # or a step whose plugin reaches outside.
  defp playable_step(pipeline, step_id) do
    if step_id == PreviewUpstream.key() do
      :ok
    else
      with {:ok, _module} <- outside_step(pipeline, step_id), do: :ok
    end
  end

  # The step `step_id` of the pipeline when its plugin reaches outside.
  defp outside_step(pipeline, step_id) do
    case find_step(pipeline, step_id) do
      nil ->
        Logger.info("Play asked for step #{inspect(step_id)}, which the pipeline does not have")
        {:error, invalid(:step_id, "the pipeline has no step #{inspect(step_id)}")}

      node ->
        plugin_id = Node.step_kind(node)

        with {:ok, module} <- plugin_module(plugin_id),
             true <- module.side_effect?() do
          {:ok, module}
        else
          _not_outside ->
            Logger.info("Play asked for step #{step_id}, whose plugin does not reach outside")

            {:error,
             invalid(:step_id, "step #{step_id} (#{plugin_id}) does not reach outside the proxy")}
        end
    end
  end

  defp plugin_module(plugin_id) do
    case StepKinds.fetch(plugin_id) do
      {:ok, module} -> {:ok, module}
      _error -> :error
    end
  end

  # The stored node of step `step_id`, anywhere in the sections or On error.
  defp find_step(pipeline, step_id) do
    pipeline
    |> Map.take(Flow.keys())
    |> Map.values()
    |> Enum.find_value(&find_node(&1, step_id))
  end

  defp find_node(nodes, step_id) when is_list(nodes),
    do: Enum.find_value(nodes, &find_node(&1, step_id))

  defp find_node(%{} = node, step_id) do
    if Node.step_kind(node) && Step.id(node) == step_id do
      node
    else
      node
      |> Map.values()
      |> Enum.find_value(fn
        value when is_list(value) or is_map(value) -> find_node(value, step_id)
        _other -> nil
      end)
    end
  end

  defp find_node(_other, _step_id), do: nil

  # The step's opts as the runner prepares them (`Runner.prepare/2`), with
  # the direction its place gives it: a Request step in an Implementation of
  # own steps may write the response, which its bare settings, prepared
  # with no place, are refused for ("there is no response yet"). A step
  # prepared more than once (On error, for each direction) takes the first
  # preparation its plugin accepts.
  # The prepared steps of a pipeline and of its inline scopes (a For each's
  # or an Async's own steps, prepared as a callee on the step's opts), at
  # any depth: a stub may answer a step inside one.
  defp with_inline_steps(prepared) do
    prepared
    |> Runner.steps()
    |> Enum.flat_map(fn
      %{opts: %{callee: %{inline?: true} = callee}} = step -> [step | with_inline_steps(callee)]
      step -> [step]
    end)
  end

  @doc """
  The prepared steps of `pipeline`, those of the pipelines it inlines
  included, as `output_from_call/6` reads a step's settings from them: a
  pipeline in stored form is prepared here, one already prepared
  (`Runner.prepare_pipeline/2`, a test run's callee) is read as it is.
  """
  @spec prepared_steps(map()) :: [map()]
  def prepared_steps(pipeline) do
    if Runner.prepared?(pipeline) do
      with_inline_steps(pipeline)
    else
      pipeline
      |> Map.take(Flow.keys())
      |> Runner.prepare(%{
        pipeline_id: Map.get(pipeline, :id),
        tenant_id: Map.get(pipeline, :tenant_id)
      })
      |> with_inline_steps()
    end
  end

  defp step_opts(module, steps, step_id) do
    prepared = Enum.filter(steps, &(&1.id == step_id and &1.module == module))

    case Enum.find(prepared, &is_nil(&1.error)) || List.first(prepared) do
      %{error: nil, opts: opts} ->
        {:ok, opts}

      %{error: messages} ->
        Logger.info("Step #{step_id} has settings its plugin refuses: #{inspect(messages)}")
        {:error, invalid(:step_id, "step #{step_id} has settings its plugin refuses")}

      nil ->
        Logger.info("Step #{step_id} is not among the pipeline's prepared steps")
        {:error, invalid(:step_id, "the pipeline has no step #{inspect(step_id)}")}
    end
  end

  defp replay(module, opts, call, step_id) do
    if function_exported?(module, :replay_recorded, 2) do
      case module.replay_recorded(opts, call) do
        {:ok, writes, summary, record} ->
          {:ok, writes, summary, record}

        {:error, reason} ->
          Logger.info("Step #{step_id}: the recorded call cannot be used: #{reason}")
          {:error, invalid(:step_id, "the recorded call cannot be used: #{reason}")}
      end
    else
      Logger.info("Step #{step_id}: its plugin cannot use a recorded call")
      {:error, invalid(:step_id, "step #{step_id}'s plugin cannot use a recorded call")}
    end
  end

  defp recorded_exchange_id(arguments, stored) do
    case Map.get(arguments, :exchange_id) || stored.source_exchange_id do
      id when is_binary(id) ->
        {:ok, id}

      _none ->
        Logger.info("Pipeline #{stored.id}: a recorded call was asked for without an exchange")

        {:error,
         invalid(:exchange_id, "the pipeline has no linked exchange to take a recorded call from")}
    end
  end

  defp recorded_call_id(pipeline_id, exchange_id, step_id, actor, tenant_id) do
    case Map.get(recorded_calls(pipeline_id, exchange_id, actor, tenant_id), step_id) do
      id when is_binary(id) ->
        {:ok, id}

      nil ->
        Logger.info(
          "Pipeline #{pipeline_id}: no recorded call of step #{step_id} for exchange #{exchange_id}"
        )

        {:error,
         invalid(
           :step_id,
           "exchange #{exchange_id} did not go through step #{step_id} with a call on live traffic"
         )}
    end
  end

  defp read_call(call_id, actor, tenant_id) do
    case Preview.load_exchange(call_id, actor, tenant_id) do
      {:ok, exchange} ->
        {:ok, exchange}

      :gone ->
        {:error, invalid(:step_id, "the recorded call (exchange #{call_id}) is no longer stored")}

      :error ->
        {:error, "The recorded call #{call_id} could not be read"}
    end
  end

  # The step entries recorded for `pipeline_id` on `exchange_id`: its own
  # newest execution's, else those under the Call step that ran it inside
  # another pipeline's execution of the exchange (as far down as calls
  # nest, the newest execution first). `[]` without either.
  defp recorded_entries(pipeline_id, exchange_id, actor, tenant_id) do
    case execution(pipeline_id, exchange_id, actor, tenant_id) do
      {:ok, %{summary: summary}} ->
        summary |> detail(:steps) |> List.wrap()

      _none ->
        pipeline_id
        |> other_executions(exchange_id, actor, tenant_id)
        |> Enum.find_value([], fn %{summary: summary} ->
          summary |> detail(:steps) |> List.wrap() |> entries_called(pipeline_id, 0)
        end)
    end
  end

  # The `calls` of the first call entry that ran `pipeline_id` (a Call or
  # For each step's, or one a Script's `pipeline.call` made:
  # `RecordedCalls`); nil when none did.
  defp entries_called(entries, pipeline_id, depth) do
    Enum.find_value(entries, fn entry ->
      cond do
        RecordedCalls.call?(entry) and depth < Runner.max_call_depth() ->
          calls = RecordedCalls.nested(entry)

          if RecordedCalls.callee_id(entry) == pipeline_id,
            do: calls,
            else: entries_called(calls, pipeline_id, depth + 1)

        RecordedCalls.call?(entry) ->
          nil

        true ->
          case RecordedCalls.nested(entry) do
            [] -> nil
            calls -> entries_called(calls, pipeline_id, depth)
          end
      end
    end)
  end

  # The other pipelines' executions of `exchange_id`, the newest first: the
  # ones whose Call steps may have run `pipeline_id`. None for an id that is
  # no pipeline's (`saved_id?/1`).
  defp other_executions(pipeline_id, exchange_id, actor, tenant_id) do
    if saved_id?(pipeline_id),
      do: read_other_executions(pipeline_id, exchange_id, actor, tenant_id),
      else: []
  end

  defp read_other_executions(pipeline_id, exchange_id, actor, tenant_id) do
    PipelineExecution
    |> Ash.Query.filter(id >= ^TrafficQuery.id_floor_for(exchange_id))
    |> Ash.Query.filter(pipeline_id != ^pipeline_id and exchange_id == ^exchange_id)
    |> Ash.Query.sort(inserted_at: :desc)
    |> Ash.Query.limit(10)
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, executions} ->
        executions

      {:error, error} ->
        Logger.error(
          "Pipeline #{pipeline_id}: failed to read other executions of exchange " <>
            "#{exchange_id}: #{inspect(error)}"
        )

        []
    end
  end

  @doc false
  # The execution `pipeline_id` recorded for `exchange_id`: `{:ok, execution}`,
  # `:none` or `:error` (logged). Also read by `Testing.PipelineTestFromExchange`.
  def execution(pipeline_id, exchange_id, actor, tenant_id) do
    if saved_id?(pipeline_id),
      do: read_execution(pipeline_id, exchange_id, actor, tenant_id),
      else: :none
  end

  # A pipeline not yet saved has an id that is no row's (the flow's draft
  # id, `new:…`, while it previews an exchange before Create): it has
  # recorded nothing, and a filter on it is refused as an invalid UUID.
  defp saved_id?(pipeline_id), do: match?({:ok, _uuid}, Ecto.UUID.cast(pipeline_id))

  defp read_execution(pipeline_id, exchange_id, actor, tenant_id) do
    # `pipeline_executions` is partitioned: `RequireTimeRange` refuses a read
    # it cannot prune. An execution is written at or after its exchange, so
    # the exchange's own id is the floor.
    PipelineExecution
    |> Ash.Query.filter(id >= ^TrafficQuery.id_floor_for(exchange_id))
    |> Ash.Query.filter(pipeline_id == ^pipeline_id and exchange_id == ^exchange_id)
    # Its match before a run of it a step called (`PipelineExecution.called?/1`),
    # which is all a private pipeline has.
    |> Ash.Query.sort(called: :asc, id: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read_one(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, nil} ->
        :none

      {:ok, execution} ->
        {:ok, execution}

      {:error, error} ->
        Logger.error(
          "Pipeline #{pipeline_id}: failed to read its execution for exchange #{exchange_id}: " <>
            inspect(error)
        )

        :error
    end
  end

  # The exchange id of the last call a recorded step entry made: its own
  # summary's, else a phase entry's (`response`, `request_body`,
  # `response_body`, `body.request`, `body.response`).
  @doc false
  def last_call_id(step) do
    step
    |> step_calls()
    |> Enum.map(&detail(&1, :exchange_id))
    |> Enum.filter(&is_binary/1)
    |> List.last()
  end

  # The exchange ids of a recorded step entry's attempts, in order: of each
  # attempt its last call (a redirect followed is the same attempt), for a
  # pipeline test's stubs, which answer one attempt each. An attempt that
  # left no exchange (a connection that failed) has no answer to keep, so
  # the step is then its last call alone, as a preview takes it.
  @doc false
  def attempt_call_ids(step) do
    ids =
      step
      |> step_calls()
      |> Enum.chunk_by(&detail(&1, :attempt))
      |> Enum.map(&(&1 |> List.last() |> detail(:exchange_id)))

    if ids != [] and Enum.all?(ids, &is_binary/1),
      do: ids,
      else: List.wrap(last_call_id(step))
  end

  defp step_calls(step) do
    [
      step,
      detail(step, :response),
      detail(step, :request_body),
      detail(step, :response_body),
      step |> detail(:body) |> detail(:request),
      step |> detail(:body) |> detail(:response)
    ]
    |> Enum.flat_map(fn
      %{} = entry -> entry |> detail(:summary) |> detail(:calls) |> List.wrap()
      _other -> []
    end)
    |> Enum.filter(&is_map/1)
  end

  defp detail(%{} = map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
  defp detail(_other, _key), do: nil

  defp actor_id(%{id: id}), do: to_string(id)
  defp actor_id(_actor), do: nil

  defp preview_exchange(exchange_id, _stored, actor, tenant_id) when is_binary(exchange_id) do
    case Preview.load_exchange(exchange_id, actor, tenant_id) do
      {:ok, exchange} -> {:ok, exchange, %{id: exchange_id}}
      :gone -> {:error, NotFound.exception(resource: HttpExchange, primary_key: exchange_id)}
      :error -> {:error, "Exchange #{exchange_id} could not be read"}
    end
  end

  defp preview_exchange(nil, %{source_exchange_id: id} = stored, actor, tenant_id)
       when is_binary(id) do
    case Preview.load_exchange(id, actor, tenant_id) do
      {:ok, exchange} -> {:ok, exchange, %{id: id}}
      :gone -> linked_copy(stored, id, actor, tenant_id)
      :error -> {:error, "The linked exchange #{id} could not be read"}
    end
  end

  defp preview_exchange(nil, _stored, _actor, _tenant_id) do
    Logger.info("Pipeline preview asked for without an exchange")

    {:error,
     invalid(
       :exchange_id,
       "no exchange to preview against: pass exchange_id, or link the pipeline to an exchange"
     )}
  end

  # The pipeline's copy of its linked exchange, made when it was linked, for
  # once the exchange itself is gone (`linked_exchange_snapshot`). The
  # assistant reads no copy of its own model call (`AssistantTraffic`): the
  # exchange it cannot read reaches here as gone.
  defp linked_copy(stored, id, actor, tenant_id) do
    case Map.get(stored, :linked_exchange_snapshot) do
      %{"exchange_id" => ^id} = copy ->
        if HideAssistantTraffic.conversation_key?(actor) and
             AssistantTraffic.marked?(copy["request_headers"]) do
          Logger.warning(
            "Pipeline preview: refused the assistant a copy of its own model call #{id}"
          )

          {:error, AssistantTraffic.refusal()}
        else
          copy_of(stored, copy, id, tenant_id)
        end

      _none ->
        Logger.info("Pipeline preview: the linked exchange #{id} is gone and has no copy")
        {:error, NotFound.exception(resource: HttpExchange, primary_key: id)}
    end
  end

  defp copy_of(stored, copy, id, tenant_id) do
    Logger.info("Pipeline preview: exchange #{id} is gone; previewing against the copy")

    {:ok, ExchangeSnapshot.as_exchange(copy, tenant_id),
     %{id: id, copy: copy, copy_at: Map.get(stored, :linked_exchange_snapshot_at)}}
  end

  # A raise is a failed request, not a crashed caller. Its message may
  # quote a recorded value, so the caller gets a fixed text and the log
  # keeps the detail.
  defp run_outcomes(pipeline, exchange, source, recorded, outputs) do
    {:ok,
     pipeline
     |> Preview.run(exchange,
       outer: recorded.outer,
       outer_vars: recorded.outer_vars,
       recorded_outputs: outputs
     )
     |> outcomes_only(source)}
  rescue
    error ->
      Logger.error(
        "Pipeline outcomes preview failed for exchange #{source.id}: " <>
          Exception.format(:error, error, __STACKTRACE__)
      )

      {:error, "The preview failed; the server log has the details"}
  end

  # What a preview shows that the pipeline's configuration decided, with no
  # value from the recorded exchange: no head, no body, no step summary or
  # error text (either may quote a value), no variables. What is left is
  # the match, each step's id, plugin and outcome (with the error's type
  # from `Runner.Error`'s fixed list), how each phase stopped, the names of
  # the headers that changed, were added or removed, and whether a body
  # changed. A header name is not masked anywhere, so it is kept, though a
  # step that names a header after a recorded value would show that value.
  defp outcomes_only(result, source) do
    %{
      exchange: source,
      match: %{
        matched?: result.match.matched?,
        host?: result.match.host?,
        conditions: Enum.map(result.match.conditions, &%{holds?: &1.holds?})
      },
      request: %{
        outcomes: Enum.map(result.request_outcomes, &step_outcome/1),
        stop: stop_outline(Map.get(result, :request_stop)),
        changed: change_outline(result.request)
      },
      response: response_outline(result.response),
      bodies:
        Map.new(Map.get(result, :bodies) || %{}, fn {side, body} -> {side, body_outline(body)} end)
    }
    |> Preview.external()
  end

  defp response_outline(nil), do: nil

  defp response_outline(response) do
    %{
      outcomes: Enum.map(Map.get(response, :outcomes, []), &step_outcome/1),
      stop: stop_outline(Map.get(response, :stop)),
      changed: change_outline(response)
    }
  end

  # What changed on a head, by name: the flags the preview sets, and the
  # header names a step set, added or removed (`changed` alone lists only
  # those present on both sides).
  defp change_outline(%{before: before, after: after_view} = view) do
    before_names = header_names(before)
    after_names = header_names(after_view)

    view
    |> Map.get(:changed, %{})
    |> Map.merge(%{
      headers_added: after_names -- before_names,
      headers_removed: before_names -- after_names
    })
  end

  defp change_outline(view), do: Map.get(view, :changed)

  defp header_names(%{headers: headers}) when is_map(headers),
    do: headers |> Map.keys() |> Enum.sort()

  defp header_names(_head), do: []

  defp body_outline(nil), do: nil
  defp body_outline({:skipped, reason}), do: %{skipped: to_string(reason)}

  defp body_outline(%{unheld: reason} = body),
    do: %{
      unheld: reason,
      outcomes: Enum.map(body.outcomes, &step_outcome/1),
      stop: stop_outline(body.stop)
    }

  defp body_outline(body) do
    %{
      outcomes: Enum.map(Map.get(body, :outcomes, []), &step_outcome/1),
      stop: stop_outline(Map.get(body, :stop)),
      changed?: Map.get(body, :changed?)
    }
  end

  @outcome_keys [
    :id,
    :path,
    :plugin,
    :outcome,
    :section,
    :phase,
    :error_type,
    :branch,
    :branch_name
  ]

  defp step_outcome(outcome), do: Map.take(outcome, @outcome_keys)

  defp stop_outline(nil), do: nil

  defp stop_outline(stop) do
    %{
      status: Map.get(stop, :status),
      answer_status: stop |> Map.get(:answer) |> status_of(),
      error_type: stop |> Map.get(:error) |> type_of(),
      fail_closed_type: Map.get(stop, :fail_closed_type)
    }
  end

  defp status_of(%{status: status}) when is_integer(status), do: status
  defp status_of(_answer), do: nil

  defp type_of(%{type: type}), do: type
  defp type_of(_error), do: nil

  # The values the preview stands in for, as the editor's preview starts
  # from them: what the pipelines around it recorded on the exchange
  # (`PreviewInputs.values/1`: the variables it starts with, what the
  # pipelines inside it changed, the values they wrote to its inner
  # parameters, and `recorded_context/3`), with what the caller passes
  # over them, name by name: `inputs`, the parameters a caller passes a
  # pipeline another calls (spec 059); `outer_values`, what the pipelines
  # inside a wrapper write to its inner parameters (merged over the
  # recorded ones, `Preview`'s `inner_vars/1`); and `context_values`, the
  # context the pipelines around it wrote (spec 063).
  defp preview_inputs(arguments, recorded, actor, tenant_id) do
    context =
      recorded
      |> recorded_context(actor, tenant_id)
      |> Map.merge(Map.new(Map.get(arguments, :context_values) || %{}, &by_name/1))

    recorded
    |> PreviewInputs.values()
    |> Map.merge(%{
      call: Map.get(arguments, :inputs),
      outer_values: Map.get(arguments, :outer_values),
      context: if(context == %{}, do: nil, else: context)
    })
  end

  defp by_name({name, value}), do: {to_string(name), value}

  # The context the outer pipelines wrote on the exchange, as recorded
  # (`PreviewInputs`' `way_in`, each step's `context`), as the editor's
  # Context group starts from it: a value recorded whole, not redacted and
  # shown to the actor unmasked; any other is left out.
  defp recorded_context(%{way_in: way_in}, actor, tenant_id) do
    written =
      for pipeline <- way_in,
          step <- Map.get(pipeline, :steps, []),
          is_map(step),
          context = Map.get(step, :context) || Map.get(step, "context"),
          is_map(context),
          {name, value} <- context,
          into: %{},
          do: {to_string(name), value}

    if written == %{} do
      %{}
    else
      shown = StepVars.shown(written, tenant_id, MaskingAccess.scope(actor, tenant_id))

      for {name, value} <- written,
          not match?(%{"$cut" => true}, value),
          not redacted_name?(name, tenant_id),
          Map.get(shown, name) == PreviewInputs.text(value),
          into: %{},
          do: {name, value}
    end
  end

  defp redacted_name?(name, tenant_id) do
    probe = %{name => "probe"}
    DataRedactor.redact_headers(probe, tenant_id) != probe
  end

  # A preview that raises is a failed request, not a crashed caller.
  # `:marks`, the recorded steps' header marks (`PreviewInputs`' `marks`),
  # go to `Preview.mask/3`, so a variable an outer pipeline wrote from a
  # header stays masked as that header.
  defp run_preview(pipeline, exchange, source, actor, tenant_id, opts \\ []) do
    {marks, opts} = Keyword.pop(opts, :marks, %{})

    {:ok,
     pipeline
     |> Preview.run(exchange, opts)
     |> shown(source, actor, tenant_id, marks)}
  rescue
    error ->
      Logger.error(
        "Pipeline preview failed for exchange #{source.id}: " <>
          Exception.format(:error, error, __STACKTRACE__)
      )

      {:error, "The preview failed: #{Exception.message(error)}"}
  end

  @doc """
  `Pipelines.MatchTest.run/3` on the arguments (`method`, `url`,
  `headers`, and `pipeline_id` for `matched`), shown to the actor
  (`MatchTest.shown/3` under `MaskingAccess.scope/2`: a value from a store
  marked secret as the placeholder, masked and redacted names as the
  tenant sets them), JSON-ready.

  The assistant's conversation key at the tenant's `:config_only` data
  access gets no value at all: a Store step's get reads the store for
  real in this dry run, and the store's values are what that level
  withholds (`Assistant.ToolScope`'s traffic tools). It is answered which
  pipelines matched, each step's id, plugin and outcome, and the names of
  what changed (`changes`), without `transformed`.
  """
  @spec match_test(map(), map()) :: {:ok, map()} | {:error, term()}
  def match_test(arguments, context) do
    actor = Map.get(context, :actor)

    with {:ok, tenant_id} <- tenant(context),
         {:ok, result} <-
           MatchTest.run(tenant_id, arguments, pipeline_id: Map.get(arguments, :pipeline_id)) do
      shown =
        if config_only_assistant?(actor, tenant_id),
          do: match_outline(result),
          else: MatchTest.shown(result, tenant_id, MaskingAccess.scope(actor, tenant_id))

      {:ok, Preview.external(shown)}
    end
  end

  # A conversation key is one with a `conversation_id`
  # (`Assistant.ToolScope.conversation_key?/1`, out of this boundary).
  defp config_only_assistant?(actor, tenant_id) do
    match?(%{conversation_id: id} when is_binary(id), ApiKey.from_actor(actor)) and
      Settings.get_assistant_data_access(tenant_id) == :config_only
  end

  # A match test's result with no value a step read or wrote: the request
  # as the caller gave it, the changes by name, and each step as
  # `outcomes_only/2` keeps one.
  defp match_outline(result) do
    result
    |> Map.delete(:transformed)
    |> Map.update!(:pipelines, fn pipelines ->
      Enum.map(pipelines, &%{&1 | steps: Enum.map(&1.steps, fn step -> step_outcome(step) end)})
    end)
    |> Map.put(:values, "left out: this assistant may not read traffic")
  end

  @doc false
  @spec tenant(map()) :: {:ok, String.t()} | {:error, term()}
  def tenant(context) do
    case Map.get(context, :tenant) do
      nil ->
        Logger.warning("Pipeline API action called without a tenant")
        {:error, invalid(:tenant, "no tenant selected: switch to a tenant first")}

      tenant_id ->
        {:ok, to_string(tenant_id)}
    end
  end

  @doc false
  @spec stored(String.t() | nil, String.t(), map()) :: {:ok, struct() | nil} | {:error, term()}
  def stored(nil, _tenant_id, _context), do: {:ok, nil}

  def stored(id, tenant_id, context) do
    case Ash.get(Pipeline, id, actor: Map.get(context, :actor), tenant: tenant_id) do
      {:ok, pipeline} ->
        {:ok, pipeline}

      {:error, error} ->
        Logger.warning(
          "Pipeline #{id} of tenant #{tenant_id} could not be read: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  @doc false
  @spec invalid(atom(), String.t()) :: Exception.t()
  def invalid(field, message), do: InvalidArgument.exception(field: field, message: message)
end
