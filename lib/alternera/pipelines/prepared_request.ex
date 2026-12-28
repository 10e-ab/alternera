defmodule Alternera.Pipelines.PreparedRequest do
  @moduledoc """
  A stored request prepared by a pipeline just before it is sent: what the
  pipeline's request side leaves is the request that goes out. Replay's
  **Prepared by a pipeline** sends and previews with it.

  The pipeline is an ordinary private one, run at its last saved version
  (never a release's). What runs is everything before the request would go
  upstream: Before, and with no Continue or Upstream the Implementation's own
  steps too, as if a Continue stood after them (`request_side/1`), so they
  too read and write the request. After does not run: there is no response
  yet. The pipeline's host, conditions and access block are not asked, since
  no client sent the request.

  A simulation's run also runs After, on the answer that came back
  (`answered/4`): there a script remembers a value of the answer for the
  requests that follow (`Simulator.Links`). It is a run of its own, with the
  request as it was sent; the variables the request side set are not there.

  A pipeline that fails, or answers by itself (a Respond, an On error that
  answers), prepares nothing: `{:error, refusal}` with why, and the caller
  sends nothing. So does one with a step that takes the body when the body is
  larger than the proxy holds for it, whatever its `over_limit` says: with the
  step left out the stored body would go out in place of the prepared one.
  That is asked before any step runs.

  What a step holds until its Close in After (a Throttle's turn, a Circuit
  breaker's pass) is given back as not sent when the run ends, since After
  never comes.

  ## Secrets

  A step writes `{{secret.NAME}}` as a reference stamped with the run's
  token (`Pipelines.WireSecrets`), and the value is known only where the
  request is written to a socket. `request` carries the stamped references
  and `secret_token` their token; `shown` is the same request with the
  references as the settings write them, for a screen or a record.
  `secret_token` is nil when the pipeline wrote no secret. The sender hands
  the token on (`Proxy.ReplayExecutor`'s `:secret_token`), or resolves the
  request itself right before a send no exchange carries (`resolve/3`).

  ## Preview

  `dry_run: true` runs the same steps as a preview does: one that reaches
  outside says what it would do instead, or takes the output the pipeline
  saved of it, and a Store step writes nothing, so a counter shows its next
  number without using it up.

  Header names are matched in any case and sent as stored: a header the
  steps left alone goes out as it was, repeats included, one they changed
  keeps its place and spelling, and one they added goes last.
  """

  require Logger

  alias Alternera.HeaderUtils
  alias Alternera.HttpUtils
  alias Alternera.MaskingAccess
  alias Alternera.Pipelines.BodyPhase
  alias Alternera.Pipelines.CallTargets
  alias Alternera.Pipelines.Engine
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.PathParams
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Private
  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.WireSecrets
  alias Alternera.Plugin.Body
  alias Alternera.Proxy.Simulated
  alias Alternera.Proxy.Streaming.HeaderFold
  alias Alternera.Settings
  alias Alternera.TenantFeatures

  @typedoc "A request as it is stored and as it is sent, its body decompressed."
  @type request :: %{
          required(:method) => String.t(),
          required(:url) => String.t(),
          required(:headers) => [{String.t(), String.t()}],
          required(:body) => binary() | nil
        }

  @type prepared :: %{
          request: request(),
          shown: request(),
          secret_token: String.t() | nil,
          steps: [map()]
        }

  @typedoc """
  A pipeline ready to prepare requests (`compile/2`). `answered` is its After
  ready to run on an answer (`answered/4`), nil for a pipeline with none.
  """
  @type compiled :: %{
          pipeline: struct(),
          prepared: map(),
          answered: map() | nil,
          options: map() | keyword()
        }

  @typedoc """
  Why nothing may be sent: `reason`, a `message` to show, and the outcomes
  of the steps that ran.
  """
  @type refusal :: %{reason: atom(), message: String.t(), steps: [map()]}

  @doc """
  `request` as the private pipeline `pipeline_id` prepares it, read as
  `opts[:actor]`. Options:

    * `:tenant_id` (required)
    * `:actor` who reads the pipeline
    * `:environment_id` the environment whose variables, stores and called
      pipelines the steps use, nil for none
    * `:dry_run` a preview (see the module doc)
  """
  @spec prepare(request(), String.t(), keyword()) :: {:ok, prepared()} | {:error, refusal()}
  def prepare(request, pipeline_id, opts) do
    with {:ok, compiled} <- compile(pipeline_id, opts), do: run(request, compiled, opts)
  end

  @doc """
  The pipeline ready to prepare many requests with `run/3`: read and
  compiled once, so a run that sends hundreds a second reads nothing per
  request. `opts` as `prepare/3` takes them.
  """
  @spec compile(String.t(), keyword()) :: {:ok, compiled()} | {:error, refusal()}
  def compile(pipeline_id, opts) do
    tenant_id = Keyword.fetch!(opts, :tenant_id)

    with {:ok, pipeline} <- fetch(pipeline_id, opts[:actor], tenant_id) do
      # The tenant's switch for rewriting bodies in passing traffic is not
      # asked: this is no traffic, and a step left out would send the stored
      # body in place of the prepared one.
      dry_run? = Keyword.get(opts, :dry_run, false)

      {:ok,
       %{
         pipeline: pipeline,
         prepared: prepared_pipeline(request_side(pipeline), pipeline, tenant_id, dry_run?),
         answered:
           if(Flow.get(pipeline, :after) != [],
             do: prepared_pipeline(response_side(pipeline), pipeline, tenant_id, dry_run?)
           ),
         options: BodyPhase.options(tenant_id, body_transformations_enabled: true)
       }}
    end
  end

  @doc """
  Whether `user` may prepare a request in `tenant_id` now. A pipeline can copy
  any value of a stored request to anywhere, so while the tenant masks
  anything only someone who may see unmasked values may use one.
  """
  @spec may_prepare?(term(), String.t()) :: boolean()
  def may_prepare?(user, tenant_id),
    do: not masks_anything?(tenant_id) or MaskingAccess.unmasked?(user, tenant_id)

  @doc "Whether the tenant masks a header, a query parameter or a body pattern."
  @spec masks_anything?(String.t()) :: boolean()
  def masks_anything?(tenant_id) do
    Enum.any?(
      [
        Settings.get_mask_headers(tenant_id),
        Settings.get_mask_query_params(tenant_id),
        Settings.get_mask_body_patterns(tenant_id)
      ],
      &(&1 not in [nil, []])
    )
  end

  @doc "Why `may_prepare?/2` said no, in words."
  @spec not_permitted() :: String.t()
  def not_permitted do
    "This tenant masks values, and a pipeline could show them, so only someone who may see " <>
      "masked values can prepare a request with a pipeline."
  end

  @doc """
  The request with its secret references resolved, for a send that no
  exchange of the proxy carries (Direct to upstream). `environment_id` is
  the one it was prepared in. Never record or show the result.
  """
  @spec resolve(prepared(), String.t(), String.t() | nil) ::
          {:ok, request()} | {:error, String.t()}
  def resolve(%{secret_token: nil, request: request}, _tenant_id, _environment_id),
    do: {:ok, request}

  def resolve(%{secret_token: token, request: request}, tenant_id, environment_id) do
    owner = if environment_id, do: {tenant_id, environment_id}, else: tenant_id

    with {:ok, url} <- WireSecrets.resolve_url(request.url, owner, token),
         {:ok, headers} <- WireSecrets.resolve_headers(request.headers, owner, token),
         {:ok, body} <- WireSecrets.resolve_body(request.body || "", owner, token) do
      {:ok, %{request | url: url, headers: headers, body: body}}
    else
      {:error, message} ->
        Logger.warning("Prepared request: a secret did not resolve: #{message}")
        {:error, message}
    end
  end

  # -- the pipeline ----------------------------------------------------------

  defp fetch(pipeline_id, actor, tenant_id) do
    cond do
      TenantFeatures.off?(tenant_id, :simulator) ->
        refuse(:off, "The simulator is turned off for this tenant.")

      TenantFeatures.off?(tenant_id, :pipelines) ->
        refuse(:off, "Pipelines are turned off for this tenant.")

      true ->
        read(pipeline_id, actor, tenant_id)
    end
  end

  defp read(pipeline_id, actor, tenant_id) do
    case Ash.get(Pipeline, pipeline_id, actor: actor, tenant: tenant_id) do
      {:ok, pipeline} ->
        cond do
          not Private.private?(pipeline) ->
            refuse(
              :not_private,
              "#{pipeline.name} is not private, so it cannot prepare a request."
            )

          pipeline.enabled == false ->
            refuse(:disabled, "#{pipeline.name} is switched off.")

          true ->
            {:ok, pipeline}
        end

      {:error, error} ->
        Logger.warning(
          "Prepared request: pipeline #{inspect(pipeline_id)} not read in tenant " <>
            "#{tenant_id}: #{inspect(error)}"
        )

        refuse(:not_found, "The pipeline no longer exists, or you may not read it.")
    end
  end

  defp refuse(reason, message, steps \\ []),
    do: {:error, %{reason: reason, message: message, steps: steps}}

  # The stored pipeline with its request side ending in a Continue.
  defp request_side(pipeline) do
    %{own: own} = Flow.split(pipeline)

    pipeline
    |> Map.from_struct()
    |> Map.drop([:access_groups, :access_clients, :access_scopes])
    |> Map.merge(%{
      before: Flow.get(pipeline, :before) ++ own,
      implementation: Flow.default_implementation(:reverse),
      after: []
    })
  end

  # The stored pipeline with nothing before the request goes out, and its
  # After.
  defp response_side(pipeline) do
    pipeline
    |> Map.from_struct()
    |> Map.drop([:access_groups, :access_clients, :access_scopes])
    |> Map.merge(%{before: [], implementation: Flow.default_implementation(:reverse)})
  end

  defp prepared_pipeline(side, pipeline, tenant_id, dry_run?) do
    side
    |> CallTargets.with_tenant_id(tenant_id)
    |> Runner.prepare_pipeline(%{
      tenant_id: tenant_id,
      pipeline_id: pipeline.id,
      pipeline_name: pipeline.name,
      schemas: :newest,
      dry_run?: dry_run?,
      step_outputs: if(dry_run?, do: Map.get(pipeline, :step_outputs) || %{}, else: %{})
    })
  end

  # -- the run ---------------------------------------------------------------

  @doc """
  Prepares `request` with a pipeline from `compile/2`. Answers as `prepare/3`.

  A simulation's run passes itself as `:simulated` (`Proxy.Simulated`) and a
  trace of its own as `:trace_id`: the pipeline's calls then fall under the
  run's rules, and its steps that reach outside fail unless the run lets them.
  `:vars` are variables the steps find set (a run's `simulation` and
  `recorded`).
  """
  @spec run(request(), compiled(), keyword()) :: {:ok, prepared()} | {:error, refusal()}
  def run(request, %{pipeline: pipeline, prepared: prepared, options: options}, opts) do
    tenant_id = Keyword.fetch!(opts, :tenant_id)
    dry_run? = Keyword.get(opts, :dry_run, false)

    if BodyPhase.over_hold?([prepared], :request_body, request.body || "", options) do
      refuse(
        :body_too_large,
        "The body is larger than the proxy holds for a pipeline's steps, so " <>
          "#{pipeline.name} cannot prepare it."
      )
    else
      run_head(request, {pipeline, prepared, options}, tenant_id, dry_run?, opts)
    end
  end

  defp run_head(request, {pipeline, prepared, options}, tenant_id, dry_run?, opts) do
    token = WireSecrets.new_token()

    input =
      request
      |> runner_request(tenant_id, token, opts[:environment_id])
      |> put_run(opts[:simulated], opts[:trace_id])
      |> put_vars(opts[:vars])
      |> Map.put(:pipeline_dry_run, dry_run?)
      |> put_call_targets(tenant_id, opts[:environment_id])
      |> with_path_params(pipeline)

    {message, applied, _continue?} = Runner.cascade_step(prepared, input)
    {message, applied} = Runner.finish_cascade(message, [applied])
    head_steps = Enum.flat_map(applied, &(Map.get(&1, :step_outcomes) || []))

    case Map.get(message, :pipeline_result) do
      nil ->
        run_body(request, input, message, applied, head_steps, {options, token, pipeline})

      stop ->
        Runner.abandon_response_fills(Runner.exchange(message))
        stopped(stop, pipeline, head_steps)
    end
  end

  defp run_body(request, input, message, applied, head_steps, {options, token, pipeline}) do
    sent = Map.get(message, :body) || ""
    type = header(message.headers, "content-type")

    {result, exchange} =
      BodyPhase.run(applied, :request_body, sent, type, Runner.exchange(message), options)

    Runner.abandon_response_fills(exchange)
    steps = merge_steps(head_steps, body_steps(result))

    case result && Runner.stop(result.exchange) do
      nil ->
        body = if result, do: read_body(result.body), else: sent
        new_type = if result, do: result.content_type, else: type
        headers = message |> body_headers(exchange) |> with_type(type, new_type)
        done(request, input, %{message | headers: headers, body: body}, steps, token)

      stop ->
        stopped(stop, pipeline, steps)
    end
  end

  # What the body steps wrote to the head is on the exchange's request.
  defp body_headers(message, exchange) do
    case Map.get(exchange, :request) do
      %{headers: headers} when is_map(headers) -> headers
      _none -> message.headers
    end
  end

  defp with_type(headers, type, new_type) when new_type in [nil, type], do: headers

  defp with_type(headers, _type, new_type),
    do: HeaderUtils.put_header_case_insensitive(headers, "content-type", new_type)

  defp body_steps(nil), do: []
  defp body_steps(result), do: result |> Map.get(:outcomes) |> List.wrap() |> List.flatten()

  # Each phase names every step: one that waited for the body is a bare skip
  # in the head phase, and one that ran there a bare skip in the body phase.
  defp merge_steps(head, body) do
    ran = Enum.reject(body, &bare_skip?/1)
    paths = MapSet.new(ran, & &1.path)

    head
    |> Enum.reject(&(bare_skip?(&1) or MapSet.member?(paths, &1.path)))
    |> Kernel.++(ran)
  end

  defp bare_skip?(%{outcome: :skipped, summary: summary}), do: summary in [nil, %{}]
  defp bare_skip?(_outcome), do: false

  defp stopped(%{status: :error, error: error}, pipeline, steps) do
    with {:error, refusal} <-
           refuse(:failed, "#{pipeline.name} failed: #{error_text(error)}", steps),
         do: {:error, Map.put(refusal, :error_type, error_type(error))}
  end

  defp stopped(%{status: :respond}, pipeline, steps) do
    refuse(
      :answered,
      "#{pipeline.name} answered by itself, so there is no request to send.",
      steps
    )
  end

  defp error_text(%{type: type, message: message}),
    do: WireSecrets.unstamp("#{message} (#{type})")

  defp error_text(other), do: inspect(other)

  defp error_type(%{type: type}), do: to_string(type)
  defp error_type(_other), do: nil

  # -- the answer --------------------------------------------------------------

  @doc """
  Runs the pipeline's After on the answer `request` got: `request` as it was
  sent (`run/3`'s), `answer` with its `status`, `headers` (a list) and `body`,
  decompressed. `opts` as `run/3` takes them.

  `:ok` when the steps ran, also when one of them answered by itself: nobody
  reads what they leave. `{:error, refusal}` when one failed.
  """
  @spec answered(request(), map(), compiled(), keyword()) :: :ok | {:error, refusal()}
  def answered(_request, _answer, %{answered: nil}, _opts), do: :ok

  def answered(request, answer, %{answered: prepared, pipeline: pipeline} = compiled, opts) do
    tenant_id = Keyword.fetch!(opts, :tenant_id)

    input =
      request
      |> runner_request(tenant_id, WireSecrets.new_token(), opts[:environment_id])
      |> put_run(opts[:simulated], opts[:trace_id])
      |> put_vars(opts[:vars])
      |> Map.put(:pipeline_dry_run, Keyword.get(opts, :dry_run, false))
      |> put_call_targets(tenant_id, opts[:environment_id])
      |> with_path_params(pipeline)

    {message, applied, _continue?} = Runner.cascade_step(prepared, input)
    {message, applied} = Runner.finish_cascade(message, [applied])

    head = %{status: answer.status, headers: header_map(answer.headers), body: <<>>}
    result = Runner.run_response(applied, head, Runner.exchange(message))

    case Runner.stop(result.exchange) do
      nil -> answered_body(applied, result, answer, compiled)
      stop -> answer_stopped(stop, pipeline)
    end
  end

  defp answered_body(applied, result, answer, %{options: options, pipeline: pipeline}) do
    type = header(result.message.headers, "content-type")

    case BodyPhase.run(applied, :response_body, answer.body || "", type, result.exchange, options) do
      {nil, exchange} ->
        Runner.abandon_response_fills(exchange)
        :ok

      {body, exchange} ->
        Runner.abandon_response_fills(exchange)
        answer_stopped(Runner.stop(body.exchange), pipeline)
    end
  end

  defp answer_stopped(%{status: :error} = stop, pipeline), do: stopped(stop, pipeline, [])
  defp answer_stopped(_none_or_an_answer, _pipeline), do: :ok

  # -- the request in and out ------------------------------------------------

  defp runner_request(request, tenant_id, token, environment_id) do
    uri = URI.parse(request.url)
    query = uri.query || ""
    body = request.body || ""

    %{
      method: request.method,
      url: request.url,
      headers: header_map(request.headers),
      host: uri.host || "",
      path: if(uri.path in [nil, ""], do: "/", else: uri.path),
      query_string: query,
      query_params: decode_query(query),
      scheme: uri.scheme || "http",
      port: uri.port,
      client_ip: "127.0.0.1",
      tenant_id: tenant_id,
      auth_info: if(environment_id, do: %{environment_id: environment_id}, else: %{}),
      secret_token: token,
      secrets: [],
      body: body,
      has_body: body != ""
    }
  end

  defp put_run(request, nil, _trace_id), do: request

  defp put_run(request, simulated, trace_id) do
    Map.merge(request, %{
      auth_info: Simulated.put(request.auth_info, simulated),
      trace_id: trace_id
    })
  end

  defp put_vars(request, vars) when vars in [nil, %{}], do: request
  defp put_vars(request, vars), do: Map.put(request, :pipeline_vars, vars)

  defp decode_query(query) do
    URI.decode_query(query)
  rescue
    error ->
      # The query itself is not logged: it may hold a credential.
      Logger.warning(
        "Prepared request: the query string could not be decoded: #{Exception.message(error)}"
      )

      %{}
  end

  defp with_path_params(request, pipeline) do
    case PathParams.extract(pipeline, request.path) do
      params when params == %{} -> request
      params -> Map.put(request, :path_params, params)
    end
  end

  # The pipelines a Call step finds: the ones the environment serves, else
  # the tenant's live list, which the runner reads by itself.
  defp put_call_targets(request, tenant_id, environment_id) do
    case Engine.served_set(tenant_id, environment_id) do
      {:ok, served} ->
        Map.put(request, :pipeline_call_targets, CallTargets.by_id_and_name(served, tenant_id))

      # An unread set is logged where it was read, and fails the calls.
      _default_or_unread ->
        request
    end
  end

  defp done(request, input, message, steps, token) do
    out = %{
      method: message.method |> to_string() |> String.upcase(),
      url: url(request.url, input, message),
      headers: headers(request.headers, input.headers, message.headers),
      body: message.body
    }

    shown = WireSecrets.unstamp_term(out)

    {:ok,
     %{
       request: out,
       shown: shown,
       secret_token: if(shown != out, do: token),
       steps: WireSecrets.unstamp_term(steps)
     }}
  end

  # The stored URL as it was written, unless a step moved or rewrote it.
  defp url(stored, input, message) do
    built = HttpUtils.build_url(message)
    if built == HttpUtils.build_url(input), do: stored, else: built
  end

  defp header_map(headers) do
    Enum.reduce(headers, %{}, fn {name, value}, acc ->
      Map.update(acc, HeaderUtils.entering_name(name), value, &HeaderFold.join(name, &1, value))
    end)
  end

  defp headers(rows, before, left) do
    left = Map.new(left, fn {name, value} -> {HeaderUtils.entering_name(name), {name, value}} end)

    {kept, seen} =
      Enum.flat_map_reduce(rows, MapSet.new(), fn {name, _value} = row, seen ->
        key = HeaderUtils.entering_name(name)
        {kept_row(row, key, before, left, seen), MapSet.put(seen, key)}
      end)

    added =
      left
      |> Enum.reject(fn {key, _header} -> MapSet.member?(seen, key) end)
      |> Enum.sort()
      |> Enum.flat_map(fn {_key, {name, value}} -> values(name, value) end)

    kept ++ added
  end

  # A stored row: as it was, changed (once, for a repeated one), or removed.
  defp kept_row({name, _value} = row, key, before, left, seen) do
    was = Map.fetch!(before, key)

    case Map.fetch(left, key) do
      {:ok, {_name, ^was}} -> [row]
      {:ok, {_name, value}} -> if MapSet.member?(seen, key), do: [], else: values(name, value)
      :error -> []
    end
  end

  defp values(name, value), do: value |> List.wrap() |> Enum.map(&{name, to_string(&1)})

  defp header(headers, name), do: HeaderUtils.get_header_case_insensitive(headers, name)

  defp read_body(body) when is_binary(body), do: body
  defp read_body(body), do: body |> Body.wrap() |> Body.read()
end
