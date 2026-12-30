defmodule Alternera.Pipelines.Preview do
  @moduledoc """
  Runs a pipeline, saved or not, against a recorded exchange without
  sending anything: the pipeline editor's preview.

  `run/3` takes the pipeline as the editor holds it (host pattern,
  conditions, steps in their stored form) and the exchange read raw, and
  answers four questions with the same code live traffic uses, starting
  from the request as the client sent it (`Proxy.OriginalRequest` when a
  pipeline changed the recorded head):

    * **match** — whether the host pattern and each condition hold for the
      recorded request (`Pipelines.Matcher`), with the request body
      available to body conditions;
    * **request** — the request before and after the request phase
      (`Pipelines.Runner.run_request/2`, with the path template's values
      put on it as the cascade puts them), the directives its Configuration
      steps would set, and each step's outcome. It runs whether or not the
      pipeline matches, so a pipeline still being written shows its effect.
      A disabled step does not run in any phase and is listed as
      `:disabled`;
    * **response** — the response head before and after the response
      phase (`Runner.run_response/2`). It starts from the recorded response,
      when the exchange has one, with the headers as the upstream sent
      them (`Proxy.OriginalResponse`) when a response step changed them.
      When the request side ended the steps it starts from what live
      traffic sends instead (`Streaming.LocalAnswer.for_stop/1`): an
      answer, with its body in the body phase, which After runs on; or
      the fail-closed 502, which no step runs on. An answer's body in a
      `Content-Encoding` (a response cache's hit is the stored response,
      as the upstream coded it) is decoded first, as traffic decodes it
      (`answer_input/1`); a coding the proxy cannot decode is a body
      traffic would not hold;
    * **bodies** — per side, the recorded body before and after the body
      phase (`Runner.run_body/4`) when a step asks for it, under the same
      gate (`body_transformations_enabled`) and cap
      (`body_inspect_max_bytes`) the codecs apply, with the content type
      of the side's head after the head phase in the steps' context
      (`content_type`). A content type a body step sets is the body's
      `content_type_after`, and the head's after view carries it, so the
      request or response shows it as a changed header. A body the exchange did
      not store, recorded only in part, stored still compressed, whose file
      cannot be read or lies outside the tenant's storage
      (`Proxy.RecordedBody`) is reported as skipped with the reason,
      unless a step must run without it (a Respond or Fail after a body
      step, a Validate: `Runner.runs_unheld?/3`). A body traffic would not
      hold (body transformations off, over the cap, a 206, an event
      stream, a coding the proxy cannot decode, or none at all) runs the
      phase as the codecs run it (`BodyRewrite.unheld/5`): a refusing
      pipeline's body step fails with `body_too_large` or
      `body_unavailable`, a bypassing one's is skipped. The result names
      the reason (`:unheld`) beside the steps' outcomes and the stop a
      step set. The body of an answer the request side gave
      (a Respond, the fail-closed 502), or an On error's answer to an
      upstream failure as the exchange recorded it, that no response body
      step runs on is shown as it is, marked `answer?`. A response step
      that answers or fails (a Respond in After or in On error, an error
      nothing answered) ends the exchange as live traffic serves it
      (`Streaming.LocalAnswer.for_stop/1`): the answer replaces the
      upstream's response as it stands, so the response's after view is
      the answer's status and headers, its body the answer's, marked the
      same way, and no step after it runs (`answered_response/2`).
    * **passed** — per side whose `bodies` entry is nil because no body
      step runs on it, the body as it goes through, for the editor to show:
      the recorded request body, the recorded response body or that of a
      call made from the editor, with its content type (`""` for a response
      the upstream answered with no body); the reason when it cannot be
      shown whole (not recorded, kept in part, stored compressed); nil for
      a request without a body. Read with the body phase's own input, never
      a second time. `external/1` leaves it out.

  `step_input/4` answers a narrower question with the same code: the body
  of one side as the pipeline's steps leave it (the pipeline editor's
  Script starter, `Plugins.Script.Starter`, is built from it).

  Nothing is forwarded, recorded or written, with one exception: a step
  that reaches outside (`Alternera.Plugin`'s `side_effect?/0`, the
  Request step) runs for real when `run/3` is asked to play it (`:play`,
  its step id). Its call is sent and recorded as on traffic, its writes
  reach the steps after it, and the result carries `played`: the step id
  and what `Pipelines.SavedStepOutputs.entry/2` saves. Every other such step
  runs dry; one with a saved output (the pipeline map's `:step_outputs`)
  writes the saved writes, so the steps after it can be previewed, and its
  outcome's summary carries `saved_output` (when, from where, stale or
  not). An Implementation of own steps that only such a step would have
  answered goes on with the recorded response. A step that raises is caught by the runner as on live traffic. The result holds raw values, and what
  changed is judged on them (`:changed` on the request and response,
  `:changed?` on a body). `mask/2` then prepares it for display with the
  shared masking code (`DataMasker.shown_headers/3`, `shown_url/3`,
  `shown_body/3`): every value, before and after, the request URL's query,
  the headers of both sides and both bodies, redacted as the tenant's
  recording would store it and masked for the viewer's scope
  (`MaskingAccess.scope/2`). A value a step wrote under a masked name is
  masked like a recorded one, and a masked value a step replaced still
  reads as changed.
  """

  require Logger

  alias Alternera.BodyStorage
  alias Alternera.DataMasker

  alias Alternera.Pipelines.{
    BodySample,
    CallAnswers,
    CalledDrafts,
    Callers,
    CallHarness,
    CallTargets,
    Flow,
    Matcher,
    Nesting,
    PreviewUpstream,
    Private,
    Releases,
    Runner
  }

  alias Alternera.HttpUtils
  alias Alternera.Pipelines.{SavedStepOutputs, StepVars, WireSecrets}
  alias Alternera.Plugin.Body
  alias Alternera.Plugin.Location
  alias Alternera.Proxy.ConnectionKeyExchange
  alias Alternera.Proxy.OriginalRequest
  alias Alternera.Proxy.OriginalResponse
  alias Alternera.Proxy.RecordedBody
  alias Alternera.Proxy.Streaming.BodyRewrite
  alias Alternera.Proxy.Streaming.BodyRewrite.Unheld
  alias Alternera.Proxy.Streaming.LocalAnswer
  alias Alternera.Settings
  alias Alternera.Settings.Defaults

  @no_recorded_body "the exchange has no recorded body"

  # What an answer-only reverse site answers a request nothing answered
  # (`no_upstream_source/4`), as the doors send it.
  @no_upstream_answer %{
    status: 404,
    headers: %{"content-type" => "text/plain; charset=utf-8"},
    body: "Not Found"
  }

  @type body_result ::
          nil
          | {:skipped, String.t()}
          | %{unheld: String.t(), outcomes: [Runner.outcome()], stop: map() | nil}
          | %{
              optional(:answer?) => true,
              optional(:sampled) => %{
                size: non_neg_integer(),
                sample_size: non_neg_integer(),
                max_items: pos_integer(),
                max_bytes: pos_integer(),
                items?: boolean(),
                capped?: boolean()
              },
              before: binary(),
              after: binary(),
              outcomes: [Runner.outcome()],
              content_type: String.t() | nil,
              content_type_after: String.t() | nil,
              changed?: boolean()
            }

  @type result :: %{
          tenant_id: String.t() | nil,
          played: nil | %{step_id: String.t() | nil, played: map()},
          match: %{
            matched?: boolean(),
            host?: boolean(),
            conditions: [map()],
            us: non_neg_integer()
          },
          request: %{
            before: map(),
            after: map(),
            changed: %{method: boolean(), url: boolean(), headers: [String.t()]}
          },
          directives: map(),
          request_outcomes: [Runner.outcome()],
          response:
            nil
            | %{
                before: map(),
                after: map(),
                outcomes: [Runner.outcome()],
                changed: %{status: boolean(), headers: [String.t()]}
              },
          bodies: %{request: body_result(), response: body_result()},
          passed: %{request: passed_body(), response: passed_body()},
          cut_bodies: %{optional(:request | :response) => %{host: String.t() | nil}},
          outer_on_error: [
            %{pipeline_id: String.t() | nil, name: String.t() | nil, outcomes: [Runner.outcome()]}
          ],
          variables: %{
            vars: map(),
            outer: map(),
            written: %{vars: [String.t()], outer: [String.t()]}
          },
          given_context: map()
        }

  @typedoc """
  A body no body step runs on, as it goes through: what the steps would
  have seen, for a side whose `bodies` entry is nil. `%{unavailable:
  reason}` when there is one but it cannot be shown whole (recorded only in
  part, unreadable); nil when there is none. A response body shown while
  sampling (`:sample`) is the sample, with `sampled` as a body result
  carries it.
  """
  @type passed_body ::
          nil
          | %{
              optional(:sampled) => map(),
              body: binary(),
              content_type: String.t() | nil
            }
          | %{unavailable: String.t()}

  @doc """
  Previews `pipeline` against `exchange`.

  `pipeline` needs `:host_pattern`, `:conditions`, its sections
  (`:before`, `:implementation`, `:after`) and `:on_error` (stored form; a
  map in the shape before the sections, `:on_receive` and `:on_send`, is
  read as `Runner.prepare/2` reads it);
  `:id`,
  `:name` and `:tenant_id` go into the step contexts. The request and the
  response results carry `stop` (`request_stop`): the answer a step gave,
  or the failure that ended the phase's steps.
  Options: `:play`, the id of the step to run for real (see the module
  doc); `:body_transformations_enabled` and `:body_cap` replace the
  tenant's settings (tests use them); `:sample`, `%{max_items: m, max_bytes: b}`,
  runs the response body steps on a sample of a response body over
  `BodySample.threshold_bytes/0` (`Pipelines.BodySample`: every array of
  a JSON body cut to its first `m` items, then any body still over `b`
  bytes cut to fit, a JSON one kept valid) and marks the body's result
  `sampled`. Only the pipeline editor asks for it, and only for the
  response: the request body is what a call to the upstream sends and
  what its staleness compares. The cap and the limit still judge the
  whole body, so a body live traffic would not hold is not held here
  either. The pipeline's `:step_outputs`, when given, are the outputs
  saved of its played steps. `:recorded_outputs` (`ApiActions.recorded_outputs/4`,
  pipeline id => step id => entry) stand in, read off the recorded
  exchange, for the steps that reach outside and have no saved output,
  this pipeline's and those of the pipelines it calls. `:answer_only`, true when the exchange came
  through an answer-only reverse site (no upstream; by default what
  `load_exchange/3` put in the exchange's metadata): a request no step
  answered and no step moved to another host or port gets the proxy's own
  404 there, so the upstream node is `"no_upstream"` and the response side
  shows that 404 with no step run on it, as on traffic.
  `:ignore_cache`, true to run every response cache lookup as a miss that
  reads no entry (a preview never writes one either way).
  `:inputs`, `%{start: vars, inner: vars}`
  (`Pipelines.PreviewInputs.values/2`), stand in for the pipelines the
  preview does not run: `start` are the variables the steps begin with,
  `inner` are merged in at a Continue whose response comes back, before
  After, as the pipelines inside it would have left them.
  `outer_values` (name => value) are the values the pipelines inside a
  wrapper write to its inner parameters (spec 059 Q10), put in with
  `inner`; `context` (name => value) the context the pipelines around it
  wrote (spec 063), which every step reads; `call` (name => value) the inputs a caller passes, for a
  pipeline another calls: the preview then runs it as a Call runs it
  (`as_call/3`), so the values are bound as a call binds them (a failure
  is the Call's `input_error`), its result is the response, and the
  steps listed are its own; `request` (any of `:method`, `:url`,
  `:headers`, `:body`) what is typed over the recorded request: the match
  and the steps run on it, what it leaves out stays as recorded, and the
  response side stays the recorded response, as nothing is sent.
  `:called_drafts` (pipeline id => pipeline, in the form this function
  takes) are the pipelines this one calls, at any depth, as their editors
  hold them, saved or not: a call to one of them, by id or by name, runs
  that draft, prepared as a dry run, instead of the saved pipeline
  (`CallTargets.draft/2`). A pipeline of `:outer` that has a draft there
  runs as the draft on the way out and in its On error
  (`with_outer_drafts/1`): which pipelines are outer stays what the
  recording says, so a draft that changes a wrapper's match changes
  nothing about whether it wraps. The Workbench passes the drafts of the
  pipelines open beside the previewed one; nothing else does.
  `:outer`, the pipelines placed before this one on the exchange
  (`PreviewInputs`, outermost first), run their response side on the way
  out (`way_out/2`), each with its own variables as its request side left
  them on the recording (`:outer_vars`, pipeline id => vars,
  `PreviewInputs`' `outer_vars`), and on the request side their On error takes what
  this pipeline's own leaves unanswered, as the cascade's end does
  (`request_on_error/3`): the enabled ones that wrap it, inner to outer.
  The request side's stop then names the pipeline whose On error
  answered (`handled_by`), and `outer_on_error` lists what each outer
  pipeline's On error did.
  """
  @spec run(map(), map(), keyword()) :: result()
  def run(pipeline, exchange, opts \\ []) do
    pipeline
    |> do_run(exchange, opts)
    # The steps stamped their secret references with the run's token
    # (`Pipelines.WireSecrets`); what the preview shows holds them as the
    # settings write them.
    |> WireSecrets.unstamp_term()
  end

  defp do_run(pipeline, exchange, opts) do
    opts = with_outer_drafts(opts)
    tenant_id = Map.get(pipeline, :tenant_id) || Map.get(exchange, :tenant_id)
    inputs = Keyword.get(opts, :inputs) || %{}
    call = Map.get(inputs, :call)
    exchange = with_given_request(exchange, Map.get(inputs, :request))

    drafts =
      opts
      |> Keyword.get(:called_drafts)
      |> with_saved_callees(pipeline, tenant_id)
      |> prepared_drafts(tenant_id)

    # The phase checks get no request: the pipeline carries the drafts its
    # Call steps run (`CallTargets.with_callees/2`), as the request does.
    prepared =
      pipeline
      |> prepare(tenant_id, Keyword.get(opts, :play))
      |> CallTargets.with_callees(%{drafts: drafts})
      |> as_call(call, tenant_id)

    request_body = stored_body(exchange, :request)

    request =
      exchange
      |> preview_request(tenant_id, request_body, inputs)
      |> with_path_params(pipeline, call)
      |> with_recorded_outputs(Keyword.get(opts, :recorded_outputs))
      |> with_called_drafts(drafts)
      |> with_trace_steps(Keyword.get(opts, :trace_steps, false))
      |> with_ignore_cache(Keyword.get(opts, :ignore_cache, false))

    {request_result, request_handled} =
      prepared
      |> Runner.run_request(request)
      |> flow_answer(prepared)
      |> request_on_error(prepared, request_handlers(opts, call, tenant_id))

    after_request = Map.drop(request_result.message, [:pipeline_state, :pipeline_called_drafts])
    directives = request_result.directives
    request_outcomes = called_outcomes(request_result.outcomes, call)

    body_opts = body_options(tenant_id, opts)

    # The phases in traffic order, sharing the exchange as the codecs do
    # (`Runner.exchange/1`): what a step writes besides its message (a
    # variable, a header from a body step) reaches the later ones.
    shared =
      request_result.message
      |> Runner.exchange()
      |> answered_at(request_result, prepared, request_handled)

    request_type = header(after_request.headers, "content-type")

    {request_body_result, shared} =
      request_body(
        request_result,
        prepared,
        exchange,
        request_body,
        request_type,
        body_opts,
        shared
      )

    shared = keep_request_body(shared, prepared, request_body, request_body_result)

    # What the response side starts from: the recorded response, or what
    # live traffic sends instead when the request side ended the steps
    # (`Streaming.LocalAnswer.for_stop/1`).
    source = response_source(request_result, request_body_result)

    # The upstream call: the request as the request side leaves it, and
    # what the response side runs on (`PreviewUpstream`): the recorded
    # response, a played one, or one played now.
    forwarded =
      after_request
      |> forwarded_request(shared, request_body, request_body_result)
      |> PreviewUpstream.with_wire(request.secret_token)

    source =
      no_upstream_source(
        source,
        request,
        forwarded,
        Keyword.put(opts, :answer_only, answer_only?(exchange, opts) and not would_write?(shared))
      )

    {source, upstream, upstream_played} =
      upstream(
        pipeline,
        exchange,
        source,
        forwarded,
        request_body,
        request_result,
        opts
      )

    shared = with_inner_vars(shared, prepared, source, inner_vars(inputs))
    # The exchange as the response side starts, for the outer pipelines'
    # run (`way_out/2`).
    response_shared = shared
    {response, shared} = response(prepared, exchange, shared, source)
    response_type = response && header(response.after.headers, "content-type")
    response_input = response_input(exchange, source)

    {response_body_result, shared} =
      response_body_unless_answered(response, {prepared, exchange, source}, {
        response_input,
        response_type,
        body_opts,
        shared
      })

    bodies = %{
      request: with_content_type(request_body_result, request_type),
      response: with_content_type(response_body_result, response_type)
    }

    # A body step that set the content type, or wrote a header, changes the
    # head the message goes with, after the head phase.
    after_request = %{
      after_request
      | headers:
          shared.request
          |> Map.get(:headers)
          |> put_content_type(new_content_type(bodies.request))
    }

    response = with_response_head(response, shared.response)
    {response, bodies} = answered_response(response, bodies)

    before_view = request_view(request)
    after_view = request_view(after_request)

    {played, request_outcomes, response, bodies} =
      take_played(in_phase(request_outcomes), response, bodies)

    played = upstream_played || played

    # The response head as the result shows it: with the content type a
    # body step set.
    response = with_response_content_type(response, new_content_type(bodies.response))

    # This pipeline's own variables as its run leaves them, On error's
    # included (`ended_vars/2`).
    ended = ended_vars(shared, prepared)

    {way_out, end_vars} =
      (Keyword.get(opts, :outer) || [])
      |> outside_answer(request_handled)
      |> way_out(%{
        pipeline: pipeline,
        tenant_id: tenant_id,
        call: call,
        exchange: exchange,
        source: source,
        input: response_input,
        shared: response_shared,
        outer_vars: Keyword.get(opts, :outer_vars, %{}),
        drafts: drafts,
        body_opts: body_opts,
        before: response && response.after,
        before_body: own_body_after(bodies.response, response_input, body_opts)
      })

    %{
      tenant_id: tenant_id,
      played: played,
      upstream:
        upstream
        |> not_called(prepared)
        |> recorded_answer(source, shared),
      pivot: pivot_state(pipeline, tenant_id),
      match: match(pipeline, request),
      request: %{
        before: before_view,
        after: after_view,
        changed: %{
          method: before_view.method != after_view.method,
          url: before_view.url != after_view.url,
          headers: DataMasker.changed_keys(before_view.headers, after_view.headers)
        }
      },
      directives: directives,
      request_outcomes: request_outcomes,
      request_stop: request_stop(request_result, request_handled, request_body_result),
      outer_on_error: request_handled.outer,
      response: response,
      bodies: bodies,
      passed: %{
        request: passed_body(bodies.request, request_body, request_type, :request),
        response: passed_response(response, bodies, response_input, response_type, body_opts)
      },
      cut_bodies: cut_bodies(exchange, request_body, response_input, source),
      way_out: way_out,
      variables: final_variables(ended, end_vars || ended, given_vars(inputs)),
      given_context: Map.get(inputs, :context) || %{}
    }
  end

  defp passed_response(response, bodies, response_input, response_type, body_opts) do
    if response && is_nil(response_answer(response)),
      do:
        bodies.response
        |> passed_body(response_input, response_type, :response)
        |> sampled_passed(body_opts)
  end

  # The variables the exchange ends with, as the pipelines after this one
  # would read them, and the values written to the inner parameters, as
  # the wrapper around this one would read them. `written` names those
  # this pipeline's steps set or changed rather than took from the inputs.
  # `own` are the variables as this pipeline left them, `final` as the
  # exchange ends with them, after the pipelines outside it on the way out
  # (`way_out/2`; `own` again when none ran): the values shown are the
  # final ones, `written` judged on this pipeline's own.
  defp final_variables(own, final, given) do
    key = Location.outer_key()
    outer = Map.get(final, key) || %{}

    %{
      vars: Map.delete(final, key),
      outer: outer,
      written: %{
        vars: written_names(Map.delete(own, key), Map.delete(given, key)),
        outer: written_names(Map.get(own, key) || %{}, Map.get(given, key) || %{})
      }
    }
  end

  # A response head step that answered or failed ends the exchange: no
  # response body step runs, as on traffic (`answered_response/2`).
  defp response_body_unless_answered(response, {prepared, exchange, source}, rest) do
    {input, type, opts, shared} = rest

    if response_answer(response),
      do: {nil, shared},
      else: response_body(prepared, exchange, source, input, type, opts, shared)
  end

  # -- on the way out ------------------------------------------------------

  # The pipelines outside this one on the exchange (`:outer`, outermost
  # first, as `PreviewInputs` places them) run their response side on what
  # this pipeline answered or let through, as on traffic: the response
  # phases run over the cascade from this pipeline outward, so an answer
  # goes out through the wrappers' After, a failure looks outward for a
  # catch and On error, and a wrapper's parameters are checked at its
  # Continue (`Runner.run_response/3`). This pipeline runs again in that
  # run, with no step played (saved outputs stand in), from the exchange as
  # its response side began; only the outer pipelines' outcomes are
  # listed. A disabled one is left out, a run as a call has none, and so
  # has an exchange the proxy answered itself. `{view, vars}`, the
  # variables the exchange ends with; `{nil, nil}` when nothing ran.
  defp way_out([], _ctx), do: {nil, nil}
  defp way_out(_outer, %{call: call}) when not is_nil(call), do: {nil, nil}

  defp way_out(outer, ctx) do
    outer = Enum.filter(outer, &(Map.get(&1, :enabled) != false))
    ctx = %{ctx | shared: with_outer_scopes(ctx.shared, ctx.outer_vars)}

    with [_ | _] <- outer,
         %{} = head <- way_out_head(ctx.source, ctx.exchange) do
      own =
        ctx.pipeline
        |> prepare(ctx.tenant_id)
        |> Map.put(:outer_fills, Nesting.outer_fills(ctx.pipeline))

      cascade =
        outer
        |> Enum.map(&prepare(&1, ctx.tenant_id))
        |> Kernel.++([own])
        |> CallTargets.with_callees(%{drafts: ctx.drafts})

      head_result = Runner.run_response(cascade, Map.put(head, :body, <<>>), ctx.shared)
      {body_result, shared} = way_out_body(cascade, head_result, ctx)
      stop = stop_of(head_result) || (body_result && body_result.stop)

      {after_head, after_body} = way_out_after(stop, shared, head_result, body_result, ctx)

      before = ctx.before || head

      view = %{
        pipelines: way_out_entries(outer, head_result, body_result, ctx.shared.vars),
        response: %{
          before: before,
          after: after_head,
          changed: %{
            status: before.status != after_head.status,
            headers: DataMasker.changed_keys(before.headers, after_head.headers)
          }
        },
        body: %{
          before: ctx.before_body,
          after: after_body,
          changed?: is_binary(after_body) and ctx.before_body != after_body,
          # The type the client gets, else the one this pipeline sent: the
          # diff pretty-prints JSON and XML by it, as the Response body does.
          content_type:
            header(after_head.headers, "content-type") || header(before.headers, "content-type")
        },
        stop: stop
      }

      {view, own_vars(shared, own)}
    else
      _nothing -> {nil, nil}
    end
  end

  # Each outer pipeline's own variables as its request side left them on
  # the recording (`PreviewInputs`' `outer_vars`), put where the runner
  # keeps the scopes of the pipelines not running (`Runner`'s
  # `enter_vars/1`): a wrapper's After then reads what its Before wrote, as
  # on traffic. A scope the run already holds wins.
  defp with_outer_scopes(shared, outer_vars) when map_size(outer_vars) == 0, do: shared

  defp with_outer_scopes(shared, outer_vars),
    do: Map.update(shared, :var_scopes, outer_vars, &Map.merge(outer_vars, &1 || %{}))

  # This pipeline's variables after the way out (spec 063 S3: the outer
  # pipelines' are their own), with the inner parameter values the
  # exchange ends with, as `PreviewInputs`' `final` holds the recording's.
  # The live map belongs to whichever pipeline ran last; when On error
  # handlers ran, what they left (`Runner`'s `:on_error_vars`).
  defp own_vars(shared, own) do
    left =
      Map.get(shared, :on_error_vars) ||
        {shared.vars, Map.get(shared, :var_owner), Map.get(shared, :var_scopes) || %{}}

    vars_of(left, Runner.pipeline_id(own), %{})
  end

  # The variables this pipeline ends with when no way out ran: what its
  # own On error left when one ran on the response side, else the run's.
  defp ended_vars(%{on_error_vars: {_vars, _owner, _scopes}} = shared, prepared),
    do: own_vars(shared, prepared)

  defp ended_vars(shared, _prepared), do: shared.vars

  # The variables a run left, `{vars, owner, scopes}` (`Runner`'s
  # `left_vars/1`), as pipeline `id` holds them: the live map when it owns
  # it, else its scope, else `fallback`; with the inner parameter values,
  # which ride the live map whoever owns it.
  defp vars_of({vars, owner, scopes}, id, fallback) do
    key = Location.outer_key()

    own =
      cond do
        owner == id -> Map.delete(vars, key)
        Map.has_key?(scopes, id) -> Map.fetch!(scopes, id)
        true -> Map.delete(fallback, key)
      end

    case Map.get(vars, key) do
      nil -> own
      outer -> Map.put(own, key, outer)
    end
  end

  # Each outer pipeline's outcomes, in the order they run (from the
  # innermost outward), trimmed to what the way out adds: a Continue says
  # only that the response came back (its status and the headers it hands
  # over are the response's own), and a step's variables are only those it
  # changed, judged in the order the steps ran (the head phase, from this
  # pipeline outward, then the body phase), from the variables the
  # response side began with.
  # The response head and body after the outer pipelines: an answer one of
  # them gave, or the response as they left it.
  defp way_out_after(stop, shared, head_result, body_result, ctx) do
    case LocalAnswer.for_stop(stop) do
      {_kind, answer} ->
        {%{status: answer.status, headers: Map.new(answer.headers)}, answer.body}

      nil ->
        headers =
          case shared.response do
            %{headers: headers} when is_map(headers) -> headers
            _none -> head_result.message.headers
          end

        {%{status: head_result.message.status, headers: Map.new(headers)},
         (body_result && body_result.body) || ctx.before_body}
    end
  end

  defp way_out_entries(outer, head_result, body_result, start_vars) do
    own = length(outer)
    run_order = Enum.to_list(own..0//-1)

    {trimmed, _vars} =
      [{:head, head_result}, {:body, body_result}]
      |> Enum.flat_map(fn {phase, result} ->
        per = if result, do: result.outcomes, else: []
        for index <- run_order, do: {phase, index, Enum.at(per, index) || []}
      end)
      |> Enum.map_reduce(start_vars, fn {phase, index, outcomes}, vars ->
        {outcomes, vars} = outcomes |> in_phase() |> Enum.map_reduce(vars, &trim_outcome/2)
        {{{phase, index}, outcomes}, vars}
      end)

    trimmed = Map.new(trimmed)

    outer
    |> Enum.with_index()
    |> Enum.map(fn {pipeline, index} ->
      %{
        id: to_string(Map.get(pipeline, :id)),
        name: Map.get(pipeline, :name),
        # Run as an editor's unsaved draft (`with_outer_drafts/1`).
        draft?: Map.get(pipeline, :draft?) == true,
        outcomes: Map.fetch!(trimmed, {:head, index}),
        body_outcomes: Map.fetch!(trimmed, {:body, index})
      }
    end)
    |> Enum.reverse()
  end

  defp trim_outcome(%{plugin: "continue"} = outcome, vars),
    do: {outcome |> Map.put(:summary, %{}) |> Map.drop([:outputs, :vars]), vars}

  defp trim_outcome(%{vars: %{} = after_vars} = outcome, vars),
    do: {%{outcome | vars: changed_vars(vars, after_vars)}, after_vars}

  defp trim_outcome(outcome, vars), do: {outcome, vars}

  # The variables `after_vars` holds that differ from `before`; the
  # inner parameters' values one by one, under their key.
  defp changed_vars(before, after_vars) do
    key = Location.outer_key()

    for {name, value} <- after_vars, reduce: %{} do
      acc ->
        cond do
          name == key and is_map(value) ->
            was = if is_map(Map.get(before, key)), do: Map.get(before, key), else: %{}
            written = for {param, v} <- value, Map.get(was, param) != v, into: %{}, do: {param, v}
            if written == %{}, do: acc, else: Map.put(acc, key, written)

          Map.get(before, name) != value ->
            Map.put(acc, name, value)

          true ->
            acc
        end
    end
  end

  # The response head the outer pipelines' run starts from, as this
  # pipeline's own response side started from it (`response/4`); nil for an
  # exchange with no response, and for an answer the proxy gave (a failure
  # nothing answered, an answer-only site's 404), which no step runs on.
  defp way_out_head(:recorded, exchange) do
    case Map.get(exchange, :status_code) do
      nil ->
        nil

      status ->
        headers =
          OriginalResponse.headers_of_exchange(exchange) ||
            Map.get(exchange, :response_headers) || %{}

        %{status: status, headers: headers}
    end
  end

  defp way_out_head({:played, played}, _exchange),
    do: %{status: played.status, headers: Map.new(played.headers)}

  defp way_out_head({:respond, answer}, _exchange), do: Map.take(answer, [:status, :headers])
  defp way_out_head(_source, _exchange), do: nil

  # The response body phase over the cascade, on the body the response
  # side started from, held as the codecs hold it (`BodyRewrite.hold_cap/3`,
  # as `run_body/6` holds the own pipeline's): `{result, shared}`, with
  # `result` `%{outcomes: per pipeline, body: binary | nil, stop: map | nil}`,
  # nil when the head phase ended the steps or no pipeline has a response
  # body step.
  #
  # What traffic would not hold is not held here either, in the order
  # `body/6` takes it: a response without a body, the tenant's body
  # transformations off, what the head says (a 206, an event stream, a
  # coding the proxy cannot decode), a body over the hold. Each runs the
  # phase as the codecs run it (`BodyRewrite.unheld/5`, `refused/5` over a
  # refusing pipeline's limit): a refusing outer pipeline's body step fails,
  # a bypassing one's is skipped. A body the recording does not give in
  # full is a gap of the preview's own: the phase runs without it and
  # refuses nothing.
  defp way_out_body(_cascade, %{status: status} = head_result, _ctx) when status != :cont,
    do: {nil, head_result.exchange}

  defp way_out_body(cascade, head_result, ctx) do
    type = header(head_result.message.headers, "content-type")
    shared = head_result.exchange

    input = way_out_input(ctx)
    head_unheld = way_out_unheld(ctx.source, ctx.exchange)

    cond do
      not Runner.needs_phase?(cascade, :response_body) ->
        {nil, shared}

      match?(%Unheld{kind: :absent}, head_unheld) ->
        not_held_way_out(cascade, head_unheld, type, shared)

      not ctx.body_opts.enabled? ->
        not_held_way_out(cascade, Unheld.transformations_off(), type, shared)

      head_unheld != nil ->
        not_held_way_out(cascade, head_unheld, type, shared)

      match?({:ok, _body}, input) ->
        held_way_out(cascade, elem(input, 1), type, shared, ctx.body_opts)

      true ->
        without_body_way_out(cascade, type, shared, to_string(elem(input, 1)))
    end
  end

  # The body the outer pipelines' body phase starts from: the answer's own,
  # else the one this pipeline's response side read.
  defp way_out_input(%{source: {:respond, answer}}), do: answer_input(answer)
  defp way_out_input(ctx), do: ctx.input || {:error, @no_recorded_body}

  # Why traffic would not hold the body the outer pipelines run on, from
  # the head this pipeline's response side started from, as `response_body/7`
  # tells it for this pipeline.
  defp way_out_unheld(:recorded, exchange), do: response_unheld(exchange)
  defp way_out_unheld({:played, played}, _exchange), do: played_unheld(played)
  defp way_out_unheld({:respond, %{body: <<>>}}, _exchange), do: Unheld.no_body(:response)
  defp way_out_unheld({:respond, answer}, _exchange), do: answer_unheld(answer)
  defp way_out_unheld(_source, _exchange), do: nil

  defp held_way_out(cascade, body, type, shared, opts) do
    hold = BodyRewrite.hold_cap(cascade, :response, opts.cap)
    cap = BodyRewrite.cap_bytes(hold)

    cond do
      byte_size(body) <= cap ->
        {given, _sampled} = sampled_body(:response_body, body, opts)
        run_opts = BodyRewrite.run_opts(hold, :response)
        written = run_opts[:cap]

        case Runner.run_body(cascade, :response_body, given, type, shared, run_opts) do
          # A bypassing pipeline's changed result over the exchange's
          # number: traffic sends the original body on.
          %{body: new_body} = result
          when is_integer(written) and new_body != given and byte_size(new_body) > written ->
            {result, _shared} = way_out_result(result)
            {%{result | body: nil}, shared}

          result ->
            way_out_result(result)
        end

      Map.get(hold, :ceiling?) == true ->
        without_body_way_out(cascade, type, shared, over_hold(hold, "recorded body is"))

      hold.over_limit == :refuse ->
        {:unchanged, outcomes, new_shared} =
          BodyRewrite.refused(cascade, :response, hold, type, shared)

        stop = refused_stop(new_shared)
        {%{outcomes: outcomes, body: nil, stop: stop}, new_shared}

      # Over the tenant's cap: traffic does not hold it, so a refusing
      # pipeline's body steps fail (`BodyRewrite.unheld/5`).
      true ->
        not_held_way_out(cascade, Unheld.over_hold(hold, :response), type, shared)
    end
  end

  # A body traffic would not hold: the phase as the codecs run it
  # (`BodyRewrite.unheld/5`). When no step had to run, the phase runs
  # without the body all the same, so each body step is listed skipped.
  defp not_held_way_out(cascade, %Unheld{} = unheld, type, shared) do
    case BodyRewrite.unheld(cascade, :response, unheld, type, shared) do
      {:skip, reason} ->
        without_body_way_out(cascade, type, shared, reason, unheld.kind == :absent)

      {:unchanged, outcomes, new_shared} ->
        stop = refused_stop(new_shared)
        # Not held, the body goes on as it came.
        {%{outcomes: outcomes, body: nil, stop: stop}, new_shared}
    end
  end

  # No body to run the outer body steps on (`reason`): the phase runs
  # without it, refusing nothing (`Runner.run_body/6`'s `unheld:`, and
  # `bodiless:` for a response that has none by the protocol).
  defp without_body_way_out(cascade, type, shared, reason, bodiless? \\ false) do
    cascade
    |> Runner.run_body(:response_body, <<>>, type, shared, unheld: reason, bodiless: bodiless?)
    |> way_out_result()
    # Not held, the body goes on as it came.
    |> then(fn {result, shared} -> {%{result | body: nil}, shared} end)
  end

  defp way_out_result(result),
    do: {%{outcomes: result.outcomes, body: result.body, stop: stop_of(result)}, result.exchange}

  # The body this pipeline's response side leaves: what its body steps made,
  # else the body as it came, its sample while sampling, as the outer
  # pipelines' run gets it (`way_out_body/3`).
  defp own_body_after(%{after: body}, _input, _opts) when is_binary(body), do: body

  defp own_body_after(_result, {:ok, body}, opts) when is_binary(body),
    do: :response_body |> sampled_body(body, opts) |> elem(0)

  defp own_body_after(_result, _input, _opts), do: nil

  # What the preview began with or put in from the inputs: the variables
  # at the start and those of the inner pipelines.
  defp given_vars(inputs) do
    start = Map.get(inputs, :start) || %{}
    inner = inner_vars(inputs)
    key = Location.outer_key()

    start
    |> Map.merge(Map.delete(inner, key))
    |> Map.put(key, Map.merge(Map.get(start, key) || %{}, Map.get(inner, key) || %{}))
  end

  defp written_names(values, given) do
    for {name, value} <- values,
        not Map.has_key?(given, name) or given[name] != value,
        do: to_string(name)
  end

  # The variables the pipelines outside this one had set when it began
  # (`:inputs`' `start`, `Pipelines.PreviewInputs`): the runner starts from
  # the request's `pipeline_vars`, as a door hands them over.
  defp with_start_vars(request, vars) when is_map(vars) and map_size(vars) > 0,
    do: Map.put(request, :pipeline_vars, vars)

  defp with_start_vars(request, _vars), do: request

  # The request typed over the recorded one (`:inputs`' `request`). The head
  # goes where the client's own head is kept (`Proxy.OriginalRequest`), which
  # everything here reads first; a given body stands in for the stored one
  # (`stored_body/2`), its head saying its length as a client's would.
  defp with_given_request(exchange, %{} = given) when map_size(given) > 0 do
    recorded = OriginalRequest.head_of_exchange(exchange)
    head = Map.merge(recorded, Map.take(given, [:method, :url, :headers]))

    exchange
    |> Map.put(:original_request, with_given_length(head, given))
    |> with_given_body(given)
  end

  defp with_given_request(exchange, _none), do: exchange

  defp with_given_length(head, %{body: body}) do
    length = Integer.to_string(byte_size(body))

    headers =
      Map.new(head.headers || %{}, fn {name, value} ->
        if String.downcase(to_string(name)) == "content-length",
          do: {name, length},
          else: {name, value}
      end)

    %{head | headers: headers}
  end

  defp with_given_length(head, _no_body), do: head

  defp with_given_body(exchange, %{body: body}) do
    exchange
    |> Map.put(:given_request_body, body)
    |> Map.put(:request_body_size, byte_size(body))
  end

  defp with_given_body(exchange, _no_body), do: exchange

  # The request the run starts from, with the run's own token, as a door
  # mints one per exchange: a step played for real, and "call upstream
  # now", resolve what the steps stamped with it.
  defp preview_request(exchange, tenant_id, request_body, inputs) do
    exchange
    |> request_from_exchange(tenant_id, request_body)
    |> Map.put(:secret_token, WireSecrets.new_token())
    |> with_start_vars(Map.get(inputs, :start))
    |> with_given_context(Map.get(inputs, :context))
  end

  # The outputs read off the recorded exchange (`:recorded_outputs`), on the
  # request as the runner takes them (`Runner`'s `with_recorded_output/3`).
  defp with_recorded_outputs(request, outputs) when is_map(outputs) and map_size(outputs) > 0,
    do: Map.put(request, :pipeline_recorded_outputs, outputs)

  defp with_recorded_outputs(request, _none), do: request

  # The drafts of the pipelines this one calls that run in place of their
  # saved versions (`:called_drafts`, pipeline id => the pipeline as its
  # editor holds it), prepared as this one is, a dry run, on the request
  # as the runner takes them (`Runner`'s `callee/3`). They ride the
  # message into the later phases, as the recorded outputs do.
  defp with_called_drafts(request, drafts) when map_size(drafts) > 0,
    do: Map.put(request, :pipeline_called_drafts, drafts)

  defp with_called_drafts(request, _none), do: request

  # The preview runs what is saved, its callees too. Under release control
  # a call would otherwise find the released list (`CallTargets.fetch/2`,
  # the engine's), where a pipeline never released is missing and a changed
  # one is at its released revision: the saved pipelines its calls reach
  # (`CalledDrafts.reachable/3`) stand in as drafts, behind any draft an
  # editor holds, as the calls of a request in an environment that
  # follows saves find the saved set (`Engine`). A failed read (logged) leaves the calls to the released
  # list. A pipeline that calls nothing reads nothing: the preview runs
  # after every edit.
  defp with_saved_callees(drafts, pipeline, tenant_id) do
    drafts = drafts || %{}

    with true <- Releases.control?(tenant_id),
         [_ | _] <- Callers.call_targets(pipeline),
         {:ok, saved} <- Releases.candidate_pipelines(tenant_id) do
      all = Map.merge(Map.new(saved, &{to_string(&1.id), &1}), drafts)
      ids = CalledDrafts.reachable(pipeline, all, [])
      Map.merge(Map.take(all, ids), drafts)
    else
      _released -> drafts
    end
  end

  defp prepared_drafts(drafts, tenant_id) when is_map(drafts),
    do: Map.new(drafts, fn {id, draft} -> {id, prepare(draft, tenant_id)} end)

  defp prepared_drafts(_none, _tenant_id), do: %{}

  # `:trace_steps`: every step's outcome keeps what it was given and what
  # it left (`Runner`'s `trace_steps?`), shown masked as its `changes`
  # (`mask/3`). The flow view's preview asks for it.
  defp with_trace_steps(request, true), do: Map.put(request, :pipeline_trace_steps, true)
  defp with_trace_steps(request, _no), do: request

  # `:ignore_cache`: every response cache lookup misses, and reads no entry
  # (`Runner`'s `ignore_cache?`), so the preview shows the way a miss goes.
  defp with_ignore_cache(request, true), do: Map.put(request, :pipeline_ignore_cache, true)
  defp with_ignore_cache(request, _no), do: request

  # An outer pipeline with a draft among `:called_drafts` (a wrapper open
  # beside the previewed one) runs as the draft, keeping the stored one's
  # `enabled`: the draft says what its steps are, the recording which
  # pipelines are outer.
  defp with_outer_drafts(opts) do
    drafts = Keyword.get(opts, :called_drafts) || %{}

    case Keyword.get(opts, :outer) do
      [_ | _] = outer when map_size(drafts) > 0 ->
        Keyword.put(opts, :outer, Enum.map(outer, &outer_draft(&1, drafts)))

      _none ->
        opts
    end
  end

  defp outer_draft(pipeline, drafts) do
    case Map.fetch(drafts, to_string(Map.get(pipeline, :id))) do
      {:ok, draft} -> Map.merge(draft, %{enabled: Map.get(pipeline, :enabled), draft?: true})
      :error -> pipeline
    end
  end

  # The context the pipelines around this one wrote (`:inputs`' `context`,
  # spec 063), as a call's harness takes it.
  defp with_given_context(request, values), do: CallHarness.with_context(request, values)

  # The preview of a pipeline another calls, run as a call (`:inputs`'
  # `call`, spec 059 FR-009): the pipeline as the editor holds it called
  # by `CallHarness.caller/3`, so the preview shows what a caller gets.
  defp as_call(prepared, nil, _tenant_id), do: prepared

  defp as_call(prepared, values, tenant_id) when is_map(values),
    do: CallHarness.caller(prepared, values, tenant_id: tenant_id, dry_run?: true)

  # Run as a call, the steps listed are the called pipeline's own, nested
  # under the Call step that ran them.
  defp called_outcomes(outcomes, nil), do: outcomes
  defp called_outcomes(outcomes, _call), do: CallHarness.unwrapped(outcomes)

  # The inner variables, with the values a wrapper's preview is given for
  # what the pipelines inside it write to its inner parameters
  # (`:inputs`' `outer_values`), held under the key the run holds them
  # under (`Location.outer_key/0`).
  defp inner_vars(inputs) do
    inner = Map.get(inputs, :inner) || %{}

    case Map.get(inputs, :outer_values) do
      %{} = written when map_size(written) > 0 ->
        key = Location.outer_key()
        Map.update(inner, key, written, &Map.merge(&1 || %{}, written))

      _none ->
        inner
    end
  end

  # What the pipelines inside this one changed (`:inputs`' `inner`), put in
  # where they would have run: at a Continue whose response comes back
  # (the recorded one or a played call), before After. An answer the
  # request side gave never reached them, and an Upstream skips them.
  defp with_inner_vars(shared, prepared, source, vars)
       when is_map(vars) and map_size(vars) > 0 do
    continue? = match?(%{kind: :continue}, Runner.pivot(prepared))
    reached? = source == :recorded or match?({:played, _}, source)

    if continue? and reached?,
      do: %{shared | vars: Map.merge(shared.vars, vars)},
      else: shared
  end

  defp with_inner_vars(shared, _prepared, _source, _vars), do: shared

  # The sides the preview has no body for because the recording kept only
  # part of it (`RecordedBody`'s `:truncated`), with the host the exchange
  # went to, so the editor can say how to have it recorded whole. The
  # response side counts only while it runs on the recording: a call made
  # from the preview has a body of its own.
  defp cut_bodies(exchange, request_body, response_input, source) do
    host = exchange |> Map.get(:url) |> url_host()

    [request: request_body, response: if(source == :recorded, do: response_input)]
    |> Enum.filter(fn {_side, input} -> input == {:error, cut_body()} end)
    |> Map.new(fn {side, _input} -> {side, %{host: host}} end)
  end

  # `stored_body/2`'s reason for a body the recording kept only part of.
  defp cut_body, do: "the body " <> RecordedBody.describe(:truncated)

  defp url_host(url) when is_binary(url), do: URI.parse(url).host
  defp url_host(_url), do: nil

  # The body a side carries when no body step ran on it (its result is
  # nil), so the editor can show it although nothing changed it. An empty
  # response is passed as such: the upstream answered with no body, which
  # the editor says. A request without a body has nothing to show.
  defp passed_body(nil, {:ok, ""}, _content_type, :request), do: nil

  defp passed_body(nil, {:ok, body}, content_type, _side),
    do: %{body: body, content_type: content_type}

  defp passed_body(nil, {:error, reason}, _content_type, _side), do: %{unavailable: reason}

  defp passed_body(_result, _input, _content_type, _side), do: nil

  # A response body no step runs on is shown as the steps would see it:
  # its sample while sampling.
  defp sampled_passed(%{body: body} = passed, opts) do
    case sampled_body(:response_body, body, opts) do
      {_body, nil} -> passed
      {sample, sampled} -> %{passed | body: sample} |> Map.put(:sampled, sampled)
    end
  end

  defp sampled_passed(passed, _opts), do: passed

  @doc """
  The body of `side` (`:request` or `:response`) of `exchange` as the
  body phase of `pipeline`'s steps leaves it, run as `run/3` runs it:
  the recorded body, decoded, through the enabled steps that ask for that
  phase, in order; a step that fails or skips leaves the body as it
  stood. Without such a step, the recorded body. With `:sample` the
  response side's input is its sample (`run/3`'s option), as the step
  editors' starters and suggestions follow the preview. The response side starts,
  as in `run/3`, from the response of a call from the preview when the
  pipeline keeps one (`step_outputs` under `PreviewUpstream.key/0`), and
  from the recorded response otherwise. `{:ok, body,
  content_type}`, the content type being the one the next step's context
  would carry: the side's head after the head phase, or the one a body
  step set. `{:error, reason}` when there is no body to run on, it is over
  the cap, or body transformations are off for the tenant (the steps
  would not run on traffic either). Takes `run/3`'s options. The body is
  raw: never show it as it is.
  """
  @spec step_input(map(), map(), :request | :response, keyword()) ::
          {:ok, binary(), String.t() | nil} | {:error, String.t()}
  def step_input(pipeline, exchange, side, opts \\ []) when side in [:request, :response] do
    {stored, content_type, result} = step_phase(pipeline, exchange, side, opts)

    case result do
      nil ->
        with {:ok, body} <- stored,
             do: {:ok, sampled_input(side, body, opts), content_type}

      {:skipped, reason} ->
        {:error, reason}

      %{unheld: reason} ->
        {:error, reason}

      %{after: body} = result ->
        {:ok, body, new_content_type(result) || content_type}
    end
  end

  # Without an earlier body step, the response side's input is the stored
  # body: sampled here as the phase samples it.
  defp sampled_input(:response, body, opts) do
    {body, _sampled} = sampled_body(:response_body, body, %{sample: Keyword.get(opts, :sample)})
    body
  end

  defp sampled_input(:request, body, _opts), do: body

  @doc """
  The content type a step on `side` would carry in its context, run as
  `step_input/4` runs it: the side's head after the head phase, or the one
  the last body step before it set, when the body phase ran. nil when the
  side has none (the editor prefills a new step's content type with it).
  """
  @spec step_content_type(map(), map(), :request | :response, keyword()) :: String.t() | nil
  def step_content_type(pipeline, exchange, side, opts \\ [])
      when side in [:request, :response] do
    {_stored, content_type, result} = step_phase(pipeline, exchange, side, opts)
    new_content_type(result) || content_type
  end

  # One side's body phase as `run/3` runs it: the stored body, the content
  # type the phase starts from and the phase's result (nil without a body
  # step).
  defp step_phase(pipeline, exchange, side, opts) do
    tenant_id = Map.get(pipeline, :tenant_id) || Map.get(exchange, :tenant_id)
    prepared = prepare(pipeline, tenant_id)
    phase = if side == :request, do: :request_body, else: :response_body
    source = if side == :response, do: called_source(pipeline, exchange), else: :recorded

    stored =
      if source == :recorded,
        do: stored_body(exchange, side),
        else: response_input(exchange, source)

    content_type = side_content_type(prepared, exchange, tenant_id, side, source)

    head_unheld =
      case {side, source} do
        {:request, _source} -> request_unheld(exchange, stored)
        {:response, :recorded} -> response_unheld(exchange)
        {:response, {:played, played}} -> played_unheld(played)
      end

    body_opts =
      tenant_id
      |> body_options(opts)
      |> Map.put(:head_unheld, head_unheld)

    result = body(prepared, phase, stored, content_type, body_opts)
    {stored, content_type, result}
  end

  # The content type a side's body phase starts from: the head after the
  # head phase, as on traffic.
  defp side_content_type(prepared, exchange, tenant_id, :request, _source) do
    request = request_from_exchange(exchange, tenant_id, stored_body(exchange, :request))
    header(Runner.run_request(prepared, request).message.headers, "content-type")
  end

  defp side_content_type(prepared, exchange, _tenant_id, :response, source) do
    case response(prepared, exchange, Runner.exchange(nil), source) do
      {nil, _shared} -> nil
      {response, _shared} -> header(response.after.headers, "content-type")
    end
  end

  @doc """
  Reads exchange `exchange_id` raw, as `actor` in `tenant_id`, for `run/3`.
  Answers `{:ok, exchange}`, `:gone` when the exchange is no longer
  stored, or `:error` when it could not be read (logged). The values it
  holds are masked by `mask/2` on the result, never stored masked.
  """
  @spec load_exchange(String.t(), term(), String.t()) :: {:ok, struct()} | :gone | :error
  def load_exchange(exchange_id, actor, tenant_id) do
    case Ash.get(Alternera.Proxy.HttpExchange, exchange_id, actor: actor, tenant: tenant_id) do
      {:ok, exchange} ->
        {:ok, put_answer_only(exchange, tenant_id)}

      {:error, error} ->
        if not_found?(error) do
          Logger.info("Pipeline preview: exchange #{exchange_id} is no longer stored")
          :gone
        else
          Logger.error(
            "Pipeline preview: failed to read exchange #{exchange_id}: #{inspect(error)}"
          )

          :error
        end
    end
  end

  @doc """
  `load_exchange/3`'s answer for an exchange already read (as
  `Pipelines.ExchangeExecutions.load/3` reads it, with the same actor): the
  exchange, `:gone` or `:error` (logged by that read), so the caller does
  not read it twice.
  """
  @spec exchange_state(struct() | :gone | :error, String.t()) :: {:ok, struct()} | :gone | :error
  def exchange_state(state, _tenant_id) when state in [:gone, :error], do: state

  def exchange_state(%Alternera.Proxy.HttpExchange{} = exchange, tenant_id),
    do: {:ok, put_answer_only(exchange, tenant_id)}

  # An exchange of a reverse site whose site has no upstream (an answer-only
  # site) carries `answer_only: true` in its metadata, which `run/3` reads
  # for its `:answer_only` option. The site as it is now: the preview shows
  # what traffic would get today. A site since deleted reads as having one.
  defp put_answer_only(%{reverse_site_id: site_id} = exchange, tenant_id)
       when is_binary(site_id) do
    case Ash.get(Alternera.Proxy.ReverseSite, site_id, tenant: tenant_id, authorize?: false) do
      {:ok, %{upstream_host: nil}} ->
        Ash.Resource.put_metadata(exchange, :answer_only, true)

      {:ok, _site} ->
        exchange

      {:error, error} ->
        if not not_found?(error) do
          Logger.error(
            "Pipeline preview: failed to read reverse site #{site_id}: #{inspect(error)}"
          )
        end

        exchange
    end
  end

  defp put_answer_only(exchange, _tenant_id), do: exchange

  defp answer_only?(exchange, opts) do
    Keyword.get_lazy(opts, :answer_only, fn ->
      match?(%{__metadata__: %{answer_only: true}}, exchange)
    end)
  end

  # A step's dry run would have written the response
  # (`Runner.building_answer/2`'s `:would_write`): the request never comes
  # to the upstream call, so an answer-only site's 404 is not its answer.
  defp would_write?(shared), do: match?(%{building: %{would_write?: true}}, shared)

  defp not_found?(%Ash.Error.Query.NotFound{}), do: true
  defp not_found?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &not_found?/1)
  defp not_found?(_error), do: false

  @doc """
  What the client gets, in one place: `%{status, from, error}`. `from` is
  `"way_out"` when the pipelines around this one ran their response side
  after it (`way_out`), whose answer may differ from this pipeline's own
  (a wrapper's required inner parameter left unfilled fails its Continue),
  else `"pipeline"`; `error` is what stopped the way out (or this
  pipeline's request side), `%{type, message, pipeline_name, step_id}`, or
  nil. `response.after` alone is this pipeline's own result: reading it as
  the client's is the mistake this guards against.
  """
  @spec final(result() | map()) :: %{
          status: integer() | nil,
          from: String.t(),
          error: map() | nil
        }
  def final(%{way_out: %{response: %{after: %{status: status}}} = way_out}),
    do: %{status: status, from: "way_out", error: final_error(Map.get(way_out, :stop))}

  def final(result) when is_map(result) do
    %{
      status: get_in(result, [:response, :after, :status]),
      from: "pipeline",
      error: final_error(Map.get(result, :request_stop))
    }
  end

  defp final_error(%{error: %{} = error}) do
    step = Map.get(error, :step) || %{}

    %{
      type: Map.get(error, :type),
      message: Map.get(error, :message),
      pipeline_name: Map.get(step, "pipeline_name") || Map.get(step, :pipeline_name),
      step_id: Map.get(error, :step_id)
    }
  end

  defp final_error(_stop), do: nil

  @doc """
  A (masked) result as plain JSON-ready data, for the APIs: structs become
  maps (a `Runner.Error` its summary, a date its ISO 8601 text), tuples
  lists, a skipped body `%{skipped: reason}`, and a binary that is not
  valid UTF-8 (a binary body) `%{base64: data}`. Keys and the `:changed`
  flags are kept as they are.
  """
  @spec external(result() | map()) :: map()
  def external(result) when is_map(result) do
    result
    |> Map.delete(:passed)
    |> Map.update(:bodies, nil, &external_bodies/1)
    |> jsonable()
  end

  defp external_bodies(bodies) when is_map(bodies), do: Map.new(bodies, &external_body/1)
  defp external_bodies(other), do: other

  defp external_body({side, {:skipped, reason}}), do: {side, %{skipped: to_string(reason)}}
  defp external_body(entry), do: entry

  defp jsonable(%Runner.Error{} = error), do: error |> Runner.Error.summary() |> jsonable()

  defp jsonable(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp jsonable(%NaiveDateTime{} = value), do: NaiveDateTime.to_iso8601(value)
  defp jsonable(%Date{} = value), do: Date.to_iso8601(value)

  defp jsonable(%_{} = struct),
    do: struct |> Map.from_struct() |> Map.drop([:__meta__, :__metadata__]) |> jsonable()

  defp jsonable(map) when is_map(map), do: Map.new(map, fn {k, v} -> {key(k), jsonable(v)} end)
  defp jsonable(list) when is_list(list), do: Enum.map(list, &jsonable/1)
  defp jsonable(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> jsonable()

  defp jsonable(binary) when is_binary(binary) do
    if String.valid?(binary), do: binary, else: %{base64: Base.encode64(binary)}
  end

  defp jsonable(other) when is_number(other) or is_boolean(other) or is_nil(other), do: other
  defp jsonable(atom) when is_atom(atom), do: Atom.to_string(atom)
  defp jsonable(other), do: inspect(other)

  defp key(key) when is_atom(key) or is_binary(key), do: key
  defp key(key), do: inspect(key)

  @doc """
  Prepares a result for display to a viewer: `scope` is
  `MaskingAccess.scope/2`'s answer, `:unmasked` or the tenant id whose
  masking settings apply. Every value is redacted by the result's tenant
  (`DataRedactor`, whatever the scope: a value the recording would not
  store is not shown) and masked under `scope`, before and after alike;
  the `:changed` flags, judged on the raw values, are kept.
  `extra_marks` (variable name => header, `StepVars.header_marks/1`) add
  the header marks of steps the result does not hold.
  """
  @spec mask(result(), :unmasked | String.t(), map()) :: result()
  def mask(result, scope, extra_marks \\ %{}) do
    tenant_id = Map.get(result, :tenant_id) || if(is_binary(scope), do: scope)
    # A variable a step wrote from a response header is masked as that
    # header too, wherever it shows (`StepVars.header_marks/1`); `extra_marks`
    # are those of the steps the preview did not run (the recorded
    # pipelines', `PreviewInputs`' `marks`), for the variables they wrote.
    # A step's outputs carry marks of their own, keyed `steps.<id>.<output>`
    # (`StepVars.step_output_marks/1`), for what a template read of them.
    marks =
      extra_marks
      |> Map.merge(StepVars.header_marks(result))
      |> Map.merge(StepVars.step_output_marks(result))

    result
    |> Map.delete(:played)
    |> Map.update(:upstream, nil, &mask_upstream(&1, tenant_id, scope))
    |> update_in([:request, :before], &mask_request(&1, tenant_id, scope))
    |> update_in([:request, :after], &mask_request(&1, tenant_id, scope))
    |> Map.update!(:request_outcomes, &mask_outcomes(&1, tenant_id, scope, marks))
    |> Map.update(:request_stop, nil, &mask_stop(&1, tenant_id, scope))
    |> Map.update(:outer_on_error, [], fn handlers ->
      Enum.map(handlers, &%{&1 | outcomes: mask_outcomes(&1.outcomes, tenant_id, scope, marks)})
    end)
    |> Map.update!(:response, fn
      nil ->
        nil

      response ->
        %{
          response
          | before: mask_response(response.before, tenant_id, scope),
            after: mask_response(response.after, tenant_id, scope),
            outcomes: mask_outcomes(response.outcomes, tenant_id, scope, marks),
            stop: mask_stop(Map.get(response, :stop), tenant_id, scope)
        }
    end)
    |> Map.update(:passed, nil, &mask_passed(&1, tenant_id, scope))
    |> Map.update(:variables, nil, &mask_variables(&1, tenant_id, scope, marks))
    |> Map.update(
      :given_context,
      %{},
      &StepVars.shown(&1, tenant_id, scope, StepVars.context_marks(marks))
    )
    |> Map.update(:way_out, nil, &mask_way_out(&1, tenant_id, scope, marks))
    |> Map.update!(:bodies, fn bodies ->
      Map.new(bodies, fn
        {side, %{before: before, after: after_body} = body} ->
          {side,
           %{
             body
             | before: DataMasker.shown_body(before, tenant_id, scope),
               after: DataMasker.shown_body(after_body, tenant_id, scope),
               outcomes: mask_outcomes(Map.get(body, :outcomes, []), tenant_id, scope, marks)
           }
           |> Map.update(:stop, nil, &mask_stop(&1, tenant_id, scope))}

        {side, %{unheld: _reason} = body} ->
          {side,
           %{
             body
             | outcomes: mask_outcomes(body.outcomes, tenant_id, scope, marks),
               stop: mask_stop(body.stop, tenant_id, scope)
           }}

        other ->
          other
      end)
    end)
  end

  @doc """
  Step outcomes as a recorded execution's are shown: redacted as the
  recording redacts them (`StepVars.redact_summary/3`: the variables,
  context, inputs and outputs each carries, by their names and marks, a
  value read from a store marked secret as the placeholder), then masked
  under `scope` as `mask/3` masks a result's. The marks are those the
  outcomes themselves hold. For outcomes shown outside a preview result
  (`Pipelines.MatchTest.shown/3`).
  """
  @spec shown_outcomes([map()], String.t() | nil, :unmasked | String.t()) :: [map()]
  def shown_outcomes(outcomes, tenant_id, scope) do
    marks = Map.merge(StepVars.header_marks(outcomes), StepVars.step_output_marks(outcomes))

    # First as a recording keeps them (`StepVars.redact_summary/3`, which
    # also covers a step's `outputs`: a secret store's `value`, a call's
    # headers and body), then as a viewer is shown a recorded one.
    %{steps: redacted} = StepVars.redact_summary(%{steps: outcomes}, tenant_id, marks)
    mask_outcomes(redacted, tenant_id, scope, marks)
  end

  # -- the request -----------------------------------------------------------

  # The request as the codecs build it for the engine
  # (`H1PoolForwarder.build_pipeline_request/2`), from what the exchange
  # recorded: the head as the client sent it when a pipeline changed it
  # (`Proxy.OriginalRequest`), so the preview does not run on top of the
  # pipelines' own effect; otherwise the recorded head, which then is the
  # original.
  defp request_from_exchange(exchange, tenant_id, body) do
    head = OriginalRequest.head_of_exchange(exchange)
    url = head.url || ""
    uri = URI.parse(url)
    query_string = uri.query || ""

    %{
      method: head.method |> to_string() |> String.upcase(),
      url: url,
      headers: head.headers || %{},
      host: uri.host || "",
      path: if(uri.path in [nil, ""], do: "/", else: uri.path),
      query_string: query_string,
      query_params: decode_query(query_string),
      scheme: uri.scheme || "http",
      port: uri.port,
      client_ip: Map.get(exchange, :client_ip),
      tenant_id: tenant_id,
      auth_info: %{client_id: Map.get(exchange, :client_id)},
      body: body_or_empty(body),
      has_body: (Map.get(exchange, :request_body_size) || 0) > 0 or body_or_empty(body) != ""
    }
    # The key exchange of both connections, from their recorded rows, as a
    # live request carries them, for a `key_exchange` condition.
    |> Map.merge(ConnectionKeyExchange.of_exchange(exchange))
  end

  defp decode_query(""), do: %{}

  defp decode_query(query) do
    URI.decode_query(query)
  rescue
    error ->
      Logger.warning(
        "Preview: a query string of #{byte_size(query)} bytes could not be decoded: " <>
          inspect(error.__struct__)
      )

      %{}
  end

  defp body_or_empty({:ok, body}), do: body
  defp body_or_empty(_), do: ""

  defp request_view(request),
    do: %{method: request.method, url: request_url(request), headers: request.headers}

  # The URL after the steps: a step may change host, port, path, scheme or
  # query without touching `url`, so it is rebuilt from the parts, the way
  # the proxy builds it (`HttpUtils.build_url/1`). A host rewrite leaves the
  # port in `:host` as well as in `:port` ("localhost:8114" and 8114);
  # `build_url/1` takes the hostname alone, so the port appears once.
  defp request_url(request), do: HttpUtils.build_url(request)

  # The outcomes of the steps that take part in the head phase: a step that
  # runs only in the body phase is recorded `:skipped` with no reason in the
  # head phase and would only clutter the list. A step that cannot run
  # (`:unavailable`) stays, with its reason, and so does a disabled one
  # (`:disabled`), so the list shows every step that does not run.
  defp in_phase(outcomes) do
    Enum.reject(outcomes, &match?(%{outcome: :skipped, summary: summary} when summary == %{}, &1))
  end

  # The answer or the failure that ended a phase's steps, for the preview to
  # show: `%{status: :respond, answer}` or `%{status: :error, error}`; nil
  # when the steps went on.
  defp stop_of(%{status: :cont}), do: nil

  defp stop_of(%{status: status, answer: answer, error: error} = result),
    do: put_fail_closed_type(%{status: status, answer: answer, error: error}, result)

  # A failure fails closed in the type the runner chose for it, as live
  # traffic does (`LocalAnswer.for_stop/1`): the one on the phase's stop,
  # or, for the request phase (`Runner.run_request/2` sets no stop; the
  # cascade does), the one its request gives. The answer is the one live
  # traffic gets at the tenant's level, naming the request `"preview"`: a
  # preview has no exchange of its own, and the recorded one's id would
  # name a different exchange.
  defp put_fail_closed_type(%{status: :error} = stop, result) do
    {type, request} =
      case Runner.stop(result.exchange) do
        %{fail_closed_type: type} ->
          {type, Map.get(result.exchange, :request) || result.message}

        _request_phase ->
          {Runner.fail_closed_type(result.message, result.message, nil), result.message}
      end

    with_preview_answer(stop, request, type)
  end

  defp put_fail_closed_type(stop, _result), do: stop

  defp with_preview_answer(%{status: :error, error: error} = stop, request, type) do
    request = Map.put(request || %{}, :id, "preview")

    stop
    |> Map.put(:fail_closed_type, type)
    |> Map.put(:fail_closed_answer, Runner.fail_closed_answer(error, request, type))
  end

  defp with_preview_answer(stop, _request, _type), do: stop

  # -- the upstream call ------------------------------------------------------

  # The request the upstream would get: the head after the request phase,
  # with what the body steps wrote, and the body as they left it.
  defp forwarded_request(after_request, shared, request_body, request_body_result) do
    headers =
      shared.request
      |> Map.get(:headers)
      |> put_content_type(new_content_type(request_body_result))

    body =
      case request_body_result do
        %{after: body} -> body
        _none -> body_or_empty(request_body)
      end

    PreviewUpstream.forwarded(after_request.method, request_url(after_request), headers, body)
  end

  # `{source, upstream, played}`: what the response side runs on, the node
  # the preview shows, and the played entry when the upstream was played now.
  defp upstream(_pipeline, exchange, {kind, _answer} = source, forwarded, _body, _result, _opts)
       when kind in [:respond, :fail_closed] do
    {source, upstream_node("answered", forwarded, exchange), nil}
  end

  defp upstream(_pipeline, exchange, {:no_upstream, _answer} = source, forwarded, _, _, _opts) do
    {source, upstream_node("no_upstream", forwarded, exchange), nil}
  end

  defp upstream(pipeline, exchange, :recorded, forwarded, request_body, request_result, opts) do
    saved = pipeline |> Map.get(:step_outputs) |> saved_upstream()
    node = upstream_node(nil, forwarded, exchange)

    cond do
      Keyword.get(opts, :play) == PreviewUpstream.key() ->
        play_upstream(node, forwarded, exchange, request_result, saved, pipeline)

      saved != nil ->
        played_upstream(node, saved, forwarded, exchange, pipeline)

      true ->
        recorded_upstream(node, exchange, forwarded, request_body)
    end
  end

  defp saved_upstream(%{} = outputs) do
    case Map.get(outputs, PreviewUpstream.key()) do
      %{} = entry -> if PreviewUpstream.saved_response(entry), do: entry
      _none -> nil
    end
  end

  defp saved_upstream(_outputs), do: nil

  # What the response side starts from for `step_input/4`: a kept call's
  # response, read as `played_upstream/5` reads it, else the recording.
  defp called_source(pipeline, exchange) do
    case pipeline |> Map.get(:step_outputs) |> saved_upstream() do
      nil ->
        :recorded

      saved ->
        file = PreviewUpstream.body_file(Map.get(exchange, :tenant_id), Map.get(pipeline, :id))
        {:played, PreviewUpstream.saved_response(saved, file)}
    end
  end

  defp upstream_node(state, forwarded, exchange) do
    {playable?, reason} =
      case PreviewUpstream.playable(exchange) do
        :ok -> {true, nil}
        {:error, reason} -> {false, reason}
      end

    %{
      state: state,
      forwarded: %{method: forwarded.method, url: forwarded.url},
      safe_method?: PreviewUpstream.safe_method?(forwarded.method),
      playable?: playable? and state not in ["answered", "no_upstream"],
      unplayable_reason: reason,
      stale?: false,
      changed: [],
      call_then: nil,
      call_now: nil,
      saved_output: nil,
      play_error: nil
    }
  end

  defp play_upstream(node, forwarded, exchange, request_result, saved, pipeline) do
    with true <- node.playable?,
         {:ok, played, response} <-
           PreviewUpstream.play(
             forwarded,
             exchange,
             Map.get(exchange, :tenant_id),
             request_result.directives
           ) do
      # The body is already `{:ok, decoded}` or why it is not
      # (`PreviewUpstream.decoded_body/2`).
      source = {:played, response}

      {source, %{node | state: "called"}, %{step_id: PreviewUpstream.key(), played: played}}
    else
      false ->
        {:recorded, %{node | state: "recorded", play_error: node.unplayable_reason}, nil}

      {:error, message} ->
        {source, node, nil} = fallback(node, saved, forwarded, exchange, pipeline)
        {source, %{node | play_error: message}, nil}
    end
  end

  # A failed play leaves the response side on what it ran on before.
  defp fallback(node, nil, _forwarded, _exchange, _pipeline),
    do: {:recorded, %{node | state: "recorded"}, nil}

  defp fallback(node, saved, forwarded, exchange, pipeline),
    do: played_upstream(node, saved, forwarded, exchange, pipeline)

  defp played_upstream(node, saved, forwarded, exchange, pipeline) do
    tenant_id = Map.get(exchange, :tenant_id)

    now = %{method: forwarded.method, url: forwarded.url}

    shown =
      SavedStepOutputs.shown(saved, %{
        fingerprint: PreviewUpstream.fingerprint(forwarded),
        call: now
      })

    changed =
      if shown.stale? do
        # The kept copy was redacted; compare it with the request now
        # redacted the same way, so a redacted value does not read as changed.
        then = saved_forwarded(saved)

        if then,
          do:
            PreviewUpstream.changed(
              then,
              PreviewUpstream.redacted(forwarded, tenant_id)
            ),
          else: shown.changed
      else
        []
      end

    node = %{
      node
      | state: "called",
        stale?: shown.stale?,
        changed: changed,
        call_then: shown.call_then,
        call_now: now,
        saved_output: shown
    }

    file = PreviewUpstream.body_file(tenant_id, Map.get(pipeline, :id))
    {{:played, PreviewUpstream.saved_response(saved, file)}, node, nil}
  end

  # The forwarded request a saved entry was played with, from its record.
  defp saved_forwarded(%{"record" => %{"request" => request}}) do
    # A body the copy cut cannot be compared; a binary one by its bytes.
    body =
      case Map.get(request, "body") do
        %{"text" => text, "truncated" => false} ->
          text

        %{"base64" => data, "truncated" => false} ->
          case Base.decode64(data) do
            {:ok, bytes} -> bytes
            :error -> nil
          end

        _other ->
          nil
      end

    %{
      method: Map.get(request, "method"),
      url: Map.get(request, "url"),
      headers: Enum.map(Map.get(request, "headers") || [], fn [n, v] -> {n, v} end),
      body: body
    }
  end

  defp saved_forwarded(_entry), do: nil

  defp recorded_upstream(node, exchange, forwarded, request_body) do
    recorded = PreviewUpstream.recorded(exchange, request_body)
    changed = PreviewUpstream.changed(recorded, forwarded)

    node = %{
      node
      | state: "recorded",
        stale?: changed != [],
        changed: changed,
        call_then: %{method: recorded.method, url: recorded.url},
        call_now: %{method: forwarded.method, url: forwarded.url}
    }

    {:recorded, node, nil}
  end

  # -- the played step ---------------------------------------------------------

  # The played step's `played` summary entry lifted out of the outcomes, so
  # the raw call it holds is never shown: `{%{step_id, played} | nil,
  # request_outcomes, response, bodies}`.
  defp take_played(request_outcomes, response, bodies) do
    {found, request_outcomes} = strip_played(request_outcomes, nil)

    {found, response} =
      case response do
        %{outcomes: outcomes} ->
          {found, outcomes} = strip_played(outcomes, found)
          {found, %{response | outcomes: outcomes}}

        nil ->
          {found, nil}
      end

    {found, bodies} =
      Enum.reduce(bodies, {found, bodies}, fn
        {side, %{outcomes: outcomes} = body}, {found, acc} ->
          {found, outcomes} = strip_played(outcomes, found)
          {found, Map.put(acc, side, %{body | outcomes: outcomes})}

        _other, acc ->
          acc
      end)

    {found, request_outcomes, response, bodies}
  end

  # `{found, outcomes}`, as `take_played/3` reads it (`Enum.map_reduce/3`
  # answers the other way round).
  defp strip_played(outcomes, found) when is_list(outcomes) do
    {outcomes, found} =
      Enum.map_reduce(outcomes, found, fn
        %{summary: %{played: played} = summary} = outcome, found ->
          {%{outcome | summary: Map.delete(summary, :played)},
           found || %{step_id: Map.get(outcome, :id), played: played}}

        outcome, found ->
          {outcome, found}
      end)

    {found, outcomes}
  end

  defp strip_played(outcomes, found), do: {found, outcomes}

  # -- the match ---------------------------------------------------------------

  defp match(pipeline, request) do
    conditions = Map.get(pipeline, :conditions) || []
    conditions = if is_list(conditions), do: conditions, else: []

    # The time is the gate as the proxy runs it, host then every condition
    # in one go, stopping at the first that fails; the per-condition
    # results below evaluate each on its own, so they are not timed.
    started = System.monotonic_time(:microsecond)
    host? = host_matches?(pipeline, request)
    _gate = host? and Matcher.conditions_match?(%{conditions: conditions}, request)
    us = System.monotonic_time(:microsecond) - started

    results =
      Enum.map(conditions, fn condition ->
        %{
          condition: condition,
          holds?: Matcher.conditions_match?(%{conditions: [condition]}, request)
        }
      end)

    %{
      matched?: host? and Enum.all?(results, & &1.holds?),
      host?: host?,
      conditions: results,
      us: us
    }
  end

  # A private pipeline (`Pipelines.Private`) matches no request.
  defp host_matches?(pipeline, request) do
    case not Private.private?(pipeline) and Map.get(pipeline, :host_pattern) do
      pattern when is_binary(pattern) and pattern != "" ->
        Matcher.host_matches?(%{host_pattern: pattern}, request)

      _ ->
        false
    end
  end

  # The pipeline's sections and On error as the editor holds them (stored
  # form), prepared as the cache prepares them; a map without sections in
  # the shape before them. Calls run against the tenant's saved pipelines.
  defp prepare(pipeline, tenant_id, run_step_id \\ nil) do
    sections =
      if Flow.sectioned?(pipeline),
        do: Map.take(pipeline, Flow.keys()),
        else: Map.take(pipeline, [:flow, :on_receive, :on_send, :on_error, :continue])

    Map.merge(
      %{
        id: Map.get(pipeline, :id),
        name: Map.get(pipeline, :name),
        tenant_id: tenant_id,
        deadline_ms: Map.get(pipeline, :deadline_ms),
        # The hold a body phase takes (`BodyRewrite.hold_cap/3`).
        body_max_bytes: Map.get(pipeline, :body_max_bytes),
        over_limit: Map.get(pipeline, :over_limit),
        # When its bodies' JSON index is built (`Runner.json_index/2`).
        request_body_index: Map.get(pipeline, :request_body_index),
        response_body_index: Map.get(pipeline, :response_body_index),
        # What a call binds when the preview runs it as one (`as_call/3`),
        # and a wrapper's inner parameters, with each json parameter's
        # schema resolved from the newest stored schemas, as a test's are.
        parameters:
          Runner.prepare_parameters(Map.get(pipeline, :parameters) || [], %{
            tenant_id: tenant_id,
            schemas: :newest,
            pipeline_id: Map.get(pipeline, :id),
            pipeline_name: Map.get(pipeline, :name)
          }),
        # The context its steps may write (spec 063).
        context: Map.get(pipeline, :context) || []
      },
      Runner.prepare(sections, %{
        tenant_id: tenant_id,
        schemas: :newest,
        pipeline_id: Map.get(pipeline, :id),
        pipeline_name: Map.get(pipeline, :name),
        # Nothing leaves the proxy from a preview: a Request step says what
        # it would call, unless it is the step being played. A saved output
        # stands in for a step's dry run.
        dry_run?: true,
        run_step_id: run_step_id,
        step_outputs: Map.get(pipeline, :step_outputs) || %{}
      })
    )
  end

  # An Implementation of own steps answers with the response they made once
  # its request head phase is done (`Runner.building_answer/2`), as the
  # cascade's end does on traffic; one whose steps read the request body
  # answers in the request body phase (`Runner.run_body/6`).
  defp flow_answer(%{status: :cont} = result, prepared) do
    if Runner.answers_on_head?(prepared) do
      case Runner.building_answer(result.exchange.building, prepared) do
        {:ok, summary} -> %{result | status: :respond, answer: summary.answer}
        {:error, error} -> %{result | status: :error, error: error}
        :would_write -> result
      end
    else
      result
    end
  end

  defp flow_answer(result, _prepared), do: result

  # -- On error on the request side -----------------------------------------

  # The pipelines whose On error takes what this one's leaves unanswered on
  # the request side: the outer pipelines (`:outer`, outermost first) that
  # are enabled and wrap the ones after them (a Continue), inner to outer,
  # as the cascade passes an error outward. A run as a call has none: a
  # call's failure is its caller's.
  defp request_handlers(_opts, call, _tenant_id) when not is_nil(call), do: []

  defp request_handlers(opts, nil, tenant_id) do
    opts
    |> Keyword.get(:outer, [])
    |> Enum.filter(&(Map.get(&1, :enabled) != false and Nesting.wrapper?(&1)))
    |> Enum.reverse()
    |> Enum.map(&prepare(&1, tenant_id))
  end

  # The request head phase hands an error no try caught to On error as the
  # cascade's end does (`Runner.finish_cascade/2`), which
  # `Runner.run_request/2` leaves to its caller: this pipeline's own first,
  # then the outer pipelines', inner to outer, each starting from the
  # variables the last one left (`Runner.handle_error/5`). The own On
  # error's outcomes join the request's, an answer becomes the request
  # side's, and the variables this pipeline ends with are those its own On
  # error left, with the inner parameter values the handlers wrote
  # (`handled_vars/3`), so the Values show what On error wrote. `{result,
  # handled}`: `handled_by`, the pipeline whose On error answered (nil when
  # none did), and `outer`, what each outer pipeline's On error did.
  defp request_on_error(%{status: :error, error: error} = result, prepared, handlers) do
    handled =
      Runner.handle_error([prepared | handlers], error, :request, result.message, result.exchange)

    own_id = Map.get(prepared, :id)
    {own, theirs} = Enum.split_with(handled.outcomes_by_handler, &(elem(&1, 0) == own_id))

    result = %{
      result
      | outcomes: result.outcomes ++ Enum.flat_map(own, &elem(&1, 1)),
        message: handled_vars(result.message, handled.vars, own_id)
    }

    result =
      case handled.summary do
        %{status: :respond, answer: answer} -> %{result | status: :respond, answer: answer}
        summary -> %{result | error: summary.error}
      end

    outer =
      Enum.map(theirs, fn {id, outcomes} ->
        handler = Enum.find(handlers, &(Map.get(&1, :id) == id)) || %{}
        %{pipeline_id: id, name: Map.get(handler, :name), outcomes: in_phase(outcomes)}
      end)

    {result, %{handled_by: handled.handled_by, outer: outer}}
  end

  defp request_on_error(result, _prepared, _handlers),
    do: {result, %{handled_by: nil, outer: []}}

  # The request with this pipeline's variables as the On error handlers
  # left them (`Runner.handle_error/6`'s `vars`, `{vars, owner, scopes}`):
  # the live map when this pipeline's handler ran last, else its scope (an
  # outer handler ran after it), else what the request steps left (it has
  # no handler). The inner parameter values ride the live map whoever owns
  # it.
  defp handled_vars(request, nil, _own_id), do: request

  defp handled_vars(request, left, own_id),
    do: Map.put(request, :pipeline_vars, vars_of(left, own_id, request[:pipeline_vars] || %{}))

  # How the request side ended: the head phase's stop, naming the pipeline
  # whose On error answered, else the request body phase's.
  defp request_stop(request_result, handled, body_result),
    do: request_result |> stop_of() |> with_handled_by(handled) || body_stop(body_result)

  # The request side's stop names the pipeline whose On error answered.
  defp with_handled_by(%{status: :respond} = stop, %{handled_by: by}) when not is_nil(by),
    do: Map.put(stop, :handled_by, by)

  defp with_handled_by(stop, _handled), do: stop

  # The request body phase. A request head phase that answered or failed
  # ends the request side: no request body step runs after it, as on
  # traffic.
  defp request_body(%{status: :cont}, prepared, exchange, stored, type, opts, shared) do
    opts = Map.put(opts, :head_unheld, request_unheld(exchange, stored))
    body(prepared, :request_body, stored, type, opts, shared)
  end

  defp request_body(_stopped, _prepared, _exchange, _stored, _type, _opts, shared),
    do: {nil, shared}

  # An answer an outer pipeline's On error gave goes out through the
  # pipelines outside that one only (`:outer` is outermost first): it and
  # the ones inside it are not on the way out, and when the outermost
  # answered there is none. `handled_by` is `Runner.pipeline_id/1` of the
  # same map, so the ids compare as they are.
  defp outside_answer(outer, %{handled_by: by, outer: [_ | _] = handlers}) do
    if Enum.any?(handlers, &(&1.pipeline_id == by)),
      do: Enum.take_while(outer, &(Runner.pipeline_id(&1) != by)),
      else: outer
  end

  defp outside_answer(outer, _handled), do: outer

  # The path values the pipeline's path template matches in the request,
  # put on it as the cascade puts them (`Runner.put_path_params/2`), so its
  # steps read `${path.<name>}` as on traffic. A run as a call reads its
  # inputs instead.
  defp with_path_params(request, _pipeline, call) when not is_nil(call), do: request
  defp with_path_params(request, pipeline, nil), do: Runner.put_path_params(request, pipeline)

  # An answer on the request side is the pipeline's own: its After runs on
  # it when its Implementation made it (its own steps, a Respond among
  # them), not when a Respond in Before answered early, nor when an On
  # error answered, its own or an outer pipeline's (`Runner`'s
  # `answered_at` and `answered_own`). A refused Throttle or Circuit
  # breaker step that skipped to After answers as its own, its After
  # running from below the Close (`answered_below`), as a Response cache
  # step's hit does (`answered_by: "cache"`).
  defp answered_at(shared, %{status: :respond} = result, prepared, handled) do
    responded =
      result.outcomes
      |> List.flatten()
      |> Enum.reverse()
      |> Enum.find(&match?(%{outcome: :responded}, &1))

    below = if is_nil(handled.handled_by), do: Runner.skipped_to(responded)

    own? =
      is_binary(below) or
        (is_nil(handled.handled_by) and is_nil(Runner.pivot(prepared)) and
           (is_nil(responded) or
              String.starts_with?(to_string(Map.get(responded, :path)), "implementation/")))

    shared
    |> Map.put(:answered_at, Map.get(prepared, :id) || "preview")
    |> Map.put(:answered_own, own?)
    |> Map.put(:answered_below, below)
    |> Map.put(:answered_by, if(is_binary(below), do: answered_by(responded)))
  end

  defp answered_at(shared, _result, _prepared, _handled), do: shared

  # A Response cache step's hit says so (`Runner`'s `answered_by`).
  defp answered_by(%{summary: %{cache: %{status: "hit"}}}), do: "cache"
  defp answered_by(_responded), do: nil

  # What the Implementation is, as the editor shows it: `continue` or
  # `upstream` with the pivot's step id; own steps, `none` when a step can
  # make the response, a stored callee's through a Call included
  # (`CallAnswers`), `empty` when none can.
  defp pivot_state(pipeline, tenant_id) do
    sections =
      if Flow.sectioned?(pipeline),
        do: pipeline,
        else: Flow.from_list(List.wrap(Map.get(pipeline, :flow)))

    case Flow.split(sections) do
      %{pivot: %{kind: kind, id: id}} ->
        %{state: Atom.to_string(kind), step_id: id}

      %{own: own} ->
        answers = tenant_id |> CallAnswers.for_tenant() |> CallAnswers.answering()

        %{
          state: if(Runner.produces_response?(own, answers), do: "none", else: "empty"),
          step_id: nil
        }
    end
  end

  # An Implementation of own steps never reaches the upstream.
  defp not_called(upstream, prepared) do
    if is_map(upstream) and is_nil(Runner.pivot(prepared)),
      do: %{upstream | state: "not_called", playable?: false},
      else: upstream
  end

  # The steps' dry run left the answer to a recorded response unknown
  # (`would_write?/1`): what the preview shows is the recording, which the
  # upstream node says.
  defp recorded_answer(%{} = upstream, :recorded, shared) do
    if would_write?(shared), do: Map.put(upstream, :recorded_answer?, true), else: upstream
  end

  defp recorded_answer(upstream, _source, _shared), do: upstream

  # -- the response head -------------------------------------------------------

  # `:recorded` when the request reached the upstream; `{:respond, answer}`
  # when a request step (or On error) answered, which live traffic serves
  # with no upstream contact and runs On send on; `{:fail_closed, answer}`
  # for a failure nothing answered, which goes out as it is.
  defp response_source(request_result, request_body_result) do
    stop = stop_of(request_result) || body_stop(request_body_result)

    case LocalAnswer.for_stop(stop) do
      nil -> :recorded
      {kind, answer} -> {kind, %{answer | headers: Map.new(answer.headers)}}
    end
  end

  # On an answer-only reverse site (`:answer_only`), a request that reaches
  # the upstream call unanswered and unmoved gets the proxy's 404
  # (`H1PoolForwarder.serve_no_upstream/2`, `H2HolderCodec`). Moved means
  # another host or port than the client's, as on traffic: a step that
  # rewrote only the path still gets the 404.
  defp no_upstream_source(:recorded, request, forwarded, opts) do
    if Keyword.get(opts, :answer_only, false) and
         same_host_and_port?(request.url, forwarded.url),
       do: {:no_upstream, @no_upstream_answer},
       else: :recorded
  end

  defp no_upstream_source(source, _request, _forwarded, _opts), do: source

  defp same_host_and_port?(url_a, url_b) do
    a = URI.parse(url_a || "")
    b = URI.parse(url_b || "")
    String.downcase(a.host || "") == String.downcase(b.host || "") and a.port == b.port
  end

  defp body_stop(%{stop: stop}), do: stop
  defp body_stop(_result), do: nil

  # An answer-only site's own 404 (`no_upstream_source/4`) goes out as it
  # is, like a fail-closed answer: no pipeline answered, so no step runs.
  defp response(prepared, exchange, shared, {:no_upstream, answer}),
    do: response(prepared, exchange, shared, {:fail_closed, answer})

  defp response(_prepared, _exchange, shared, {:fail_closed, answer}) do
    head = Map.take(answer, [:status, :headers])

    {%{
       before: head,
       after: head,
       outcomes: [],
       stop: nil,
       changed: %{status: false, headers: []}
     }, shared}
  end

  defp response(prepared, _exchange, shared, {:played, played}),
    do:
      run_response_head(
        prepared,
        %{status: played.status, headers: Map.new(played.headers)},
        shared
      )

  defp response(prepared, _exchange, shared, {:respond, answer}),
    do: run_response_head(prepared, Map.take(answer, [:status, :headers]), shared)

  defp response(prepared, exchange, shared, :recorded) do
    case Map.get(exchange, :status_code) do
      nil ->
        {nil, shared}

      status ->
        # The headers as the upstream sent them when a response step changed
        # them (`Proxy.OriginalResponse`), so the preview does not run on top
        # of the pipelines' own effect; otherwise the recorded headers, which
        # then are the original.
        headers =
          OriginalResponse.headers_of_exchange(exchange) ||
            Map.get(exchange, :response_headers) || %{}

        run_response_head(prepared, %{status: status, headers: headers}, shared)
    end
  end

  defp run_response_head(prepared, before, shared) do
    result = Runner.run_response([prepared], Map.put(before, :body, <<>>), shared)
    [outcomes] = result.outcomes
    after_response = Map.take(result.message, [:status, :headers])

    {%{
       before: before,
       after: after_response,
       outcomes: in_phase(outcomes),
       stop: stop_of(result),
       changed: %{
         status: before.status != after_response.status,
         headers: DataMasker.changed_keys(before.headers, after_response.headers)
       }
     }, result.exchange}
  end

  # The response body phase on what the response side starts from: the
  # recorded body, or the answer's. A fail-closed answer runs no steps. The
  # body of an answer the steps did not run on is shown as it is
  # (`answer_body/1`), since it is what the client gets.
  defp response_body(_prepared, _exchange, {kind, answer}, _input, _type, _opts, shared)
       when kind in [:fail_closed, :no_upstream],
       do: {answer_body(answer), shared}

  defp response_body(prepared, _exchange, {:played, played}, input, type, opts, shared),
    do:
      body(
        prepared,
        :response_body,
        input,
        type,
        Map.put(opts, :head_unheld, played_unheld(played)),
        shared
      )

  defp response_body(prepared, _exchange, {:respond, %{body: <<>>}}, _input, type, opts, shared) do
    stored = {:error, "the answer has no body"}
    opts = Map.merge(opts, %{bodiless?: true, head_unheld: Unheld.no_body(:response)})
    body(prepared, :response_body, stored, type, opts, shared)
  end

  defp response_body(prepared, _exchange, {:respond, answer}, _input, type, opts, shared) do
    opts =
      case answer_unheld(answer) do
        nil -> opts
        unheld -> Map.put(opts, :head_unheld, unheld)
      end

    {result, shared} = body(prepared, :response_body, answer_input(answer), type, opts, shared)
    {result || answer_body(answer), shared}
  end

  defp response_body(prepared, exchange, :recorded, input, type, opts, shared) do
    opts =
      Map.merge(opts, %{
        bodiless?: bodiless_response?(exchange),
        head_unheld: response_unheld(exchange)
      })

    {result, shared} = body(prepared, :response_body, input, type, opts, shared)
    {result || recorded_answer_body(exchange, input), shared}
  end

  # An answer's body as the body steps take it. A step's answer may carry a
  # coded body: a response cache's hit is the stored response, in the
  # `Content-Encoding` the upstream sent it in. Traffic decodes it before
  # the body steps (`MockResponseSteps` through `BodyRewrite.rewrite/7`),
  # so the preview does too (`PreviewUpstream.decoded_body/3`), within the
  # preview's hold; a stream that does not decode is not previewed.
  #
  # A large hit's body is kept in a file (`ResponseFill.pin/2`'s handle,
  # which traffic holds and decodes as it does a binary): read within the
  # preview's in-memory hold, then decoded the same way.
  defp answer_input(%{body: body} = answer) when is_binary(body) and body != <<>>,
    do: PreviewUpstream.decoded_body(answer_headers(answer), body, "the answer's")

  defp answer_input(%{body: {:file, _path, size} = handle} = answer) do
    max = Defaults.in_memory_hold_max_bytes()

    if size > max do
      {:error,
       "the answer's body cannot be previewed: it is #{size} bytes, past the #{max} a preview holds"}
    else
      try do
        PreviewUpstream.decoded_body(answer_headers(answer), Body.read(handle), "the answer's")
      rescue
        error in File.Error ->
          Logger.warning(
            "Pipeline preview: the answer's body file not read: #{Exception.message(error)}"
          )

          {:error, "the answer's body cannot be previewed: its file could not be read"}
      end
    end
  end

  defp answer_input(answer), do: {:ok, Map.get(answer, :body) || <<>>}

  defp answer_headers(answer),
    do: Enum.map(answer.headers || [], fn {k, v} -> {to_string(k), to_string(v)} end)

  # Why traffic would not hold an answer's body, from its head as for a
  # recorded response (`head_unheld/3`): a 206, an event stream, a coding
  # the proxy cannot decode; nil otherwise.
  defp answer_unheld(%{body: <<>>}), do: nil

  defp answer_unheld(answer),
    do: head_unheld(false, answer.status, Map.new(answer.headers || []))

  # The body the response body phase starts from when the upstream answered:
  # the recorded one, or that of a call made from the editor. Read once, for
  # the phase and for `passed_body/3`. An answer carries its own.
  defp response_input(exchange, :recorded), do: stored_body(exchange, :response)
  defp response_input(_exchange, {:played, played}), do: played.body
  defp response_input(_exchange, _source), do: nil

  # An upstream failure an On error answered is recorded with the
  # pipeline's answer as its response; with no response body step to run on
  # it, that answer is shown as it is, as for an answer on the request.
  defp recorded_answer_body(exchange, {:ok, body}) do
    if Map.get(exchange, :answered_by) == "pipeline" and upstream_failed?(exchange),
      do: answer_body(%{body: body})
  end

  defp recorded_answer_body(_exchange, _stored), do: nil

  defp upstream_failed?(exchange),
    do: to_string(Map.get(exchange, :termination)) == "upstream_aborted"

  # The body of an answer a step or the proxy gave, unchanged by any step.
  defp answer_body(%{body: body}) when is_binary(body) and body != <<>> do
    %{
      before: body,
      after: body,
      outcomes: [],
      stop: nil,
      changed?: false,
      content_type_after: nil,
      answer?: true
    }
  end

  defp answer_body(_answer), do: nil

  # What a response-side stop sends, when the response head or body phase
  # ended the steps: `{:respond, answer}` or `{:fail_closed, answer}`
  # (`Streaming.LocalAnswer.for_stop/1`); nil when the steps went on.
  defp response_answer(%{stop: stop}), do: LocalAnswer.for_stop(stop)
  defp response_answer(_response), do: nil

  # A response step that answered or failed (a Respond in On send or in On
  # error, or an error nothing answered) ends the exchange as live traffic
  # serves it (`H1PoolForwarder.answer_response/7`): the answer replaces the
  # upstream's response as it stands, status, headers and body, and no step
  # after it runs. The response's after view becomes the answer's head and
  # its body the answer's, shown as it is (`answer_body/1`); the outcomes of
  # the phase that stopped, and its stop, stay with the body so the panel
  # shows how it ended. An answer with no body shows as the body phase left
  # things, with the stop; the head says what the client gets.
  defp answered_response(nil, bodies), do: {nil, bodies}

  defp answered_response(response, bodies) do
    stop = Map.get(response, :stop) || body_stop(bodies.response)

    case LocalAnswer.for_stop(stop) do
      nil ->
        {response, bodies}

      {_kind, answer} ->
        after_response = %{status: answer.status, headers: Map.new(answer.headers)}

        response = %{
          response
          | after: after_response,
            changed: %{
              status: response.before.status != after_response.status,
              headers: DataMasker.changed_keys(response.before.headers, after_response.headers)
            }
        }

        {response, %{bodies | response: answered_body(bodies.response, answer, stop)}}
    end
  end

  defp answered_body(body_result, answer, stop) do
    case answer_body(answer) do
      nil ->
        body_result

      answered ->
        answered
        |> Map.merge(%{outcomes: body_outcomes(body_result), stop: stop})
        |> with_content_type(Map.get(answer, :content_type))
    end
  end

  defp body_outcomes(%{outcomes: outcomes}) when is_list(outcomes), do: outcomes
  defp body_outcomes(_body_result), do: []

  # A response without a body by the protocol, as the codecs tell it.
  defp bodiless_response?(exchange) do
    status = Map.get(exchange, :status_code)
    Map.get(exchange, :method) == "HEAD" or status in [204, 304] or status in 100..199
  end

  # Why traffic would not hold the recorded request's body, from its head,
  # as the codecs tell it (`BodyRewrite.Unheld`): a request that has none.
  # One that declares `Content-Length: 0` has an empty body, which the
  # steps run on.
  # nil when it has one, or when what it had was not recorded.
  defp request_unheld(exchange, stored) do
    headers =
      case OriginalRequest.of_exchange(exchange) do
        %{headers: headers} when is_map(headers) -> headers
        _ -> Map.get(exchange, :request_headers) || %{}
      end

    has_body? =
      match?({:ok, <<_, _::binary>>}, stored) or
        (Map.get(exchange, :request_body_size) || 0) > 0 or
        header(headers, "transfer-encoding") != nil or
        header(headers, "content-length") != nil

    if has_body?, do: nil, else: Unheld.no_body(:request)
  end

  # Why traffic would not hold the recorded response's body, from its head
  # (`BodyRewrite.Unheld`): none by the protocol, a 206, an event stream, a
  # coding the proxy cannot decode; nil otherwise.
  defp response_unheld(exchange) do
    headers =
      OriginalResponse.headers_of_exchange(exchange) || Map.get(exchange, :response_headers) ||
        %{}

    head_unheld(bodiless_response?(exchange), Map.get(exchange, :status_code), headers)
  end

  defp played_unheld(played) do
    headers = Map.new(played.headers)
    head_unheld(played.status in [204, 304] or played.status in 100..199, played.status, headers)
  end

  defp head_unheld(true, _status, _headers), do: Unheld.no_body(:response)
  defp head_unheld(_bodiless?, 206, _headers), do: Unheld.partial()

  defp head_unheld(_bodiless?, _status, headers) do
    content_type = header(headers, "content-type")

    if String.starts_with?(String.downcase(to_string(content_type || "")), "text/event-stream"),
      do: Unheld.event_stream(content_type),
      else: BodyRewrite.undecodable_coding(header(headers, "content-encoding"))
  end

  # The response head as the response body steps left it (a header they
  # wrote), when they ran.
  defp with_response_head(nil, _shared_response), do: nil

  defp with_response_head(response, %{headers: headers}) when is_map(headers) do
    after_response = %{response.after | headers: headers}

    %{
      response
      | after: after_response,
        changed: %{
          response.changed
          | headers: DataMasker.changed_keys(response.before.headers, headers)
        }
    }
  end

  defp with_response_head(response, _shared_response), do: response

  # A response step that reads the request body has it kept (the body as
  # the request body steps left it), as the codecs keep it.
  defp keep_request_body(%{request_body: nil} = shared, prepared, recorded, result) do
    cond do
      not Runner.keep_request_body?([prepared]) -> shared
      match?(%{after: _}, result) -> %{shared | request_body: result.after}
      match?({:ok, _}, recorded) -> %{shared | request_body: elem(recorded, 1)}
      true -> shared
    end
  end

  defp keep_request_body(shared, _prepared, _recorded, _result), do: shared

  # -- bodies ---------------------------------------------------------------

  # The content type the body phase started from rides along so the editor
  # can diff the body as JSON or text (`ResponseDiffer.diff_bodies/3`);
  # `content_type_after` is the one a body step set (nil when none did).
  defp with_content_type(%{before: _} = result, content_type),
    do: Map.put(result, :content_type, content_type)

  defp with_content_type(result, _content_type), do: result

  defp body_options(tenant_id, opts) do
    %{
      enabled?:
        Keyword.get_lazy(opts, :body_transformations_enabled, fn ->
          Settings.body_transformations_enabled?(tenant_id)
        end),
      cap:
        Keyword.get_lazy(opts, :body_cap, fn ->
          case tenant_id && Settings.get_body_inspect_max_bytes(tenant_id) do
            n when is_integer(n) and n > 0 -> n
            _ -> BodyStorage.inline_threshold()
          end
        end),
      sample: Keyword.get(opts, :sample)
    }
  end

  # A header's value in a head's headers (a map or a list), whatever the
  # case of its name.
  defp header(headers, name) do
    Enum.find_value(headers || %{}, fn {key, value} ->
      if String.downcase(to_string(key)) == name, do: value
    end)
  end

  # The content type a body step set, nil when none did.
  defp new_content_type(%{content_type_after: value}), do: value
  defp new_content_type(_result), do: nil

  # `headers` (a map) with the content type a body step set, under the name
  # the head already uses for it.
  defp put_content_type(headers, nil), do: headers

  defp put_content_type(headers, value) do
    headers = headers || %{}

    name =
      Enum.find_value(Map.keys(headers), "content-type", fn key ->
        if String.downcase(to_string(key)) == "content-type", do: key
      end)

    Map.put(headers, name, value)
  end

  defp with_response_content_type(nil, _value), do: nil
  defp with_response_content_type(response, nil), do: response

  defp with_response_content_type(response, value) do
    after_response = %{response.after | headers: put_content_type(response.after.headers, value)}

    %{
      response
      | after: after_response,
        changed: %{
          response.changed
          | headers: DataMasker.changed_keys(response.before.headers, after_response.headers)
        }
    }
  end

  defp body(prepared, phase, stored, content_type, opts),
    do: prepared |> body(phase, stored, content_type, opts, Runner.exchange(nil)) |> elem(0)

  # A body phase within the shared exchange: `{result, shared}`, the
  # exchange as the steps left it (as it was when they did not run).
  #
  # What traffic would not hold is not held here either, in the codecs'
  # order (`BodyRewrite.unheld/5`, which refuses a refusing pipeline's body
  # steps): a message without a body, the tenant's body transformations
  # off, then what the recorded head says (a 206, an event stream, a coding
  # the proxy cannot decode). A body the recording does not give in full
  # is a gap of the preview's own, never of traffic's: it is not previewed
  # and refuses nothing.
  defp body(prepared, phase, stored, content_type, opts, shared) do
    head_unheld = Map.get(opts, :head_unheld)

    cond do
      not Runner.needs_phase?([prepared], phase) ->
        {nil, shared}

      match?(%Unheld{kind: :absent}, head_unheld) ->
        unheld_body(prepared, phase, head_unheld, content_type, shared)

      not opts.enabled? ->
        unheld_body(prepared, phase, Unheld.transformations_off(), content_type, shared)

      head_unheld != nil ->
        unheld_body(prepared, phase, head_unheld, content_type, shared)

      true ->
        run_body(prepared, phase, stored, content_type, opts, shared)
    end
  end

  # A body traffic would not hold: the phase as the codecs run it
  # (`BodyRewrite.unheld/5`), shown as `%{unheld: reason, outcomes, stop}`,
  # or `{:skipped, reason}` when no step had to run.
  defp unheld_body(prepared, phase, %Unheld{} = unheld, content_type, shared) do
    side = if phase == :request_body, do: :request, else: :response

    case BodyRewrite.unheld([prepared], side, unheld, content_type, shared) do
      {:skip, reason} ->
        {{:skipped, reason}, shared}

      {:unchanged, [outcomes], new_shared} ->
        stop = refused_stop(new_shared)
        {%{unheld: unheld.reason, outcomes: outcomes, stop: stop}, new_shared}
    end
  end

  defp run_body(prepared, phase, {:error, reason}, content_type, opts, shared),
    do: without_body(prepared, phase, reason, content_type, opts, shared)

  # The body is held as the codecs hold it (`BodyRewrite.hold_cap/3`): the
  # tenant's cap, or the pipeline's `body_max_bytes` when that is larger.
  # Over a pipeline's limit that refuses, the body steps fail as on traffic
  # (`BodyRewrite.refused/5`). The preview holds the body in memory, so a
  # pipeline without a limit (0) is previewed up to
  # `Defaults.in_memory_hold_max_bytes/0`; a larger recorded body is shown
  # as not held, never as refused.
  defp run_body(prepared, phase, {:ok, body}, content_type, %{cap: tenant_cap} = opts, shared) do
    side = if phase == :request_body, do: :request, else: :response
    hold = BodyRewrite.hold_cap([prepared], side, tenant_cap)

    cond do
      byte_size(body) <= BodyRewrite.cap_bytes(hold) ->
        {body, sampled} = sampled_body(phase, body, opts)

        {result, shared} = held_body(prepared, phase, body, content_type, hold, shared)
        {with_sampled(result, sampled), shared}

      Map.get(hold, :ceiling?) == true ->
        reason = over_hold(hold, "recorded body is")
        without_body(prepared, phase, reason, content_type, opts, shared)

      hold.over_limit == :refuse ->
        {:unchanged, [outcomes], new_shared} =
          BodyRewrite.refused([prepared], side, hold, content_type, shared)

        stop = refused_stop(new_shared)

        {%{unheld: over_hold(hold, "recorded body is"), outcomes: outcomes, stop: stop},
         new_shared}

      # Over the tenant's cap: traffic does not hold it, so a refusing
      # pipeline's body steps fail (`BodyRewrite.unheld/5`).
      true ->
        case unheld_body(prepared, phase, Unheld.over_hold(hold, side), content_type, shared) do
          {%{} = result, new_shared} ->
            {%{result | unheld: over_hold(hold, "recorded body is")}, new_shared}

          {{:skipped, _reason}, new_shared} ->
            {{:skipped, over_hold(hold, "recorded body is")}, new_shared}
        end
    end
  end

  # The response body the steps run on in the editor while sampling is on
  # (`:sample`): its sample when it is over the threshold with something
  # to cut, with what was cut for the result; the body as it is otherwise.
  defp sampled_body(:response_body, body, %{sample: %{} = sample_opts}) do
    case BodySample.sample(body, sample_opts) do
      {:sampled, sample, cut} ->
        {sample,
         Map.merge(cut, %{
           size: byte_size(body),
           sample_size: byte_size(sample),
           max_items: sample_opts.max_items,
           max_bytes: sample_opts.max_bytes
         })}

      :as_is ->
        {body, nil}
    end
  end

  defp sampled_body(_phase, body, _opts), do: {body, nil}

  defp with_sampled(result, nil), do: result
  defp with_sampled(%{} = result, sampled), do: Map.put(result, :sampled, sampled)
  defp with_sampled({:skipped, reason}, sampled), do: {:skipped, reason <> sampled_note(sampled)}

  defp sampled_note(sampled), do: " (on a sample: #{BodySample.describe(sampled)})"

  # A step of a refusing pipeline that leaves a body over the cap fails as
  # on traffic (`Runner.run_body/6`'s `cap:`, the exchange's number, with
  # the codecs' options, `BodyRewrite.run_opts/2`); a bypassing pipeline's
  # changed result over it is shown as not previewed, since traffic sends
  # the original.
  defp held_body(prepared, phase, body, content_type, hold, shared) do
    side = if phase == :request_body, do: :request, else: :response
    run_opts = BodyRewrite.run_opts(hold, side)
    cap = run_opts[:cap]

    case Runner.run_body([prepared], phase, body, content_type, shared, run_opts) do
      %{body: new_body} when is_integer(cap) and new_body != body and byte_size(new_body) > cap ->
        {{:skipped, over_hold(hold, "rewritten body would be")}, shared}

      %{body: new_body, outcomes: [outcomes], content_type: new_type, exchange: new_shared} =
          result ->
        {%{
           before: body,
           after: new_body,
           outcomes: outcomes,
           stop: stop_of(result),
           changed?: body != new_body,
           content_type_after: if(new_type != content_type, do: new_type)
         }, new_shared}
    end
  end

  defp over_hold(%{ceiling?: true} = hold, what),
    do: "the #{what} over the preview's #{BodyRewrite.cap_bytes(hold)}-byte bound"

  defp over_hold(%{source: :tenant, cap: cap}, what), do: "the #{what} over the #{cap}-byte cap"

  defp over_hold(%{cap: cap}, what),
    do: "the #{what} over the pipeline's #{cap}-byte limit"

  # The refusal's stop as the exchange carries it (`Runner.stop/1`; a phase
  # starts without one), in `stop_of/1`'s shape, with the answer live
  # traffic sends (`with_preview_answer/3`).
  defp refused_stop(exchange) do
    case Runner.stop(exchange) do
      nil ->
        nil

      stop ->
        request = Map.get(exchange, :request)
        type = Map.get(stop, :fail_closed_type) || Runner.fail_closed_type(request, request, nil)

        stop
        |> Map.take([:status, :answer, :error])
        |> with_preview_answer(request, type)
    end
  end

  # No body to run the steps on (`reason`): the phase runs without one when a
  # step must (a Respond or Fail after a body step, a Validate), as the codecs
  # run it (`BodyRewrite.unheld/5`, `bodiless/5` for a message that has no
  # body by the protocol); the result names the reason and the steps'
  # outcomes, and carries the stop a step set.
  defp without_body(prepared, phase, reason, content_type, opts, shared) do
    bodiless? = Map.get(opts, :bodiless?, false)

    if Runner.runs_unheld?([prepared], phase, bodiless: bodiless?) do
      result =
        Runner.run_body([prepared], phase, <<>>, content_type, shared,
          unheld: reason,
          bodiless: bodiless?
        )

      [outcomes] = result.outcomes
      {%{unheld: reason, outcomes: outcomes, stop: stop_of(result)}, result.exchange}
    else
      {{:skipped, reason}, shared}
    end
  end

  # The body as recorded, in full and decoded (`Proxy.RecordedBody`): a
  # body recorded only in part, stored still content-encoded, or whose file
  # cannot be read (or lies outside the tenant's storage) is reported
  # rather than previewed as if it were the whole body.
  defp stored_body(%{given_request_body: body}, :request), do: {:ok, body}

  defp stored_body(exchange, side) do
    case RecordedBody.read(exchange, side) do
      {:ok, body} -> {:ok, body}
      {:error, :none} -> {:error, @no_recorded_body}
      {:error, reason} -> {:error, "the body " <> RecordedBody.describe(reason)}
    end
  end

  # -- masking --------------------------------------------------------------

  defp mask_passed(passed, tenant_id, scope) do
    Map.new(passed, fn
      {side, %{body: body} = passed_body} ->
        {side, %{passed_body | body: DataMasker.shown_body(body, tenant_id, scope)}}

      other ->
        other
    end)
  end

  defp mask_request(view, tenant_id, scope) do
    %{
      view
      | headers: DataMasker.shown_headers(view.headers, tenant_id, scope),
        url: DataMasker.shown_url(view.url, tenant_id, scope)
    }
  end

  # The variables the exchange ends with are shown as a step's are
  # (`StepVars.shown/4`), and so are the inner parameters' values.
  defp mask_variables(%{vars: vars, outer: outer} = variables, tenant_id, scope, marks),
    do: %{
      variables
      | vars: StepVars.shown(vars, tenant_id, scope, marks),
        outer: StepVars.shown(outer, tenant_id, scope, StepVars.outer_marks(marks))
    }

  defp mask_variables(variables, _tenant_id, _scope, _marks), do: variables

  # The outer pipelines' outcomes, heads and bodies, masked as this
  # pipeline's are.
  defp mask_way_out(nil, _tenant_id, _scope, _marks), do: nil

  defp mask_way_out(way_out, tenant_id, scope, marks) do
    shown_body = fn
      body when is_binary(body) -> DataMasker.shown_body(body, tenant_id, scope)
      other -> other
    end

    %{
      way_out
      | pipelines:
          Enum.map(way_out.pipelines, fn entry ->
            %{
              entry
              | outcomes: mask_outcomes(entry.outcomes, tenant_id, scope, marks),
                body_outcomes: mask_outcomes(entry.body_outcomes, tenant_id, scope, marks)
            }
          end),
        response: %{
          way_out.response
          | before: mask_response(way_out.response.before, tenant_id, scope),
            after: mask_response(way_out.response.after, tenant_id, scope)
        },
        body: %{
          way_out.body
          | before: shown_body.(way_out.body.before),
            after: shown_body.(way_out.body.after)
        },
        stop: mask_stop(way_out.stop, tenant_id, scope)
    }
  end

  defp mask_response(view, tenant_id, scope),
    do: %{view | headers: DataMasker.shown_headers(view.headers, tenant_id, scope)}

  # A Rewrite step's summary lists its rewrites, with the header and query
  # values it writes: those under a masked or redacted name are shown as
  # the after column shows them. The variables a step leaves are shown as
  # header values are (`StepVars.shown/4`).
  defp mask_outcomes(outcomes, tenant_id, scope, marks) when is_list(outcomes) do
    outcomes
    |> Enum.map(&mask_trace(&1, tenant_id, scope, marks))
    |> Enum.map(&mask_vars(&1, tenant_id, scope, marks))
    |> Enum.map(&mask_saved_output(&1, tenant_id, scope))
    |> Enum.map(&mask_outputs(&1, tenant_id, scope))
    |> Enum.map(&mask_changes(&1, tenant_id, scope, marks))
    |> Enum.map(fn
      # A called pipeline's outcomes are masked like the caller's.
      %{calls: calls} = outcome when is_list(calls) ->
        %{outcome | calls: mask_outcomes(calls, tenant_id, scope, marks)}

      outcome ->
        outcome
    end)
    |> Enum.map(fn
      %{summary: %{rewrites: rewrites} = summary} = outcome when is_list(rewrites) ->
        %{
          outcome
          | summary: %{
              summary
              | rewrites: Enum.map(rewrites, &mask_rewrite(&1, tenant_id, scope))
            }
        }

      outcome ->
        outcome
    end)
  end

  defp mask_outcomes(outcomes, _tenant_id, _scope, _marks), do: outcomes

  # A step's `trace` (`:trace_steps`) as what it changed, shown as the
  # result's before and after are: `changes`, `%{kind: :request, before,
  # after, changed, answer}` (the request head), `%{kind: :response, …}`
  # (the response head) or `%{kind: :body, side, body}` (a body, as
  # `BeforeAfterComponents.body_change/1` takes it). The flags are judged
  # on the raw values; the raw trace never leaves.
  defp mask_trace(%{trace: trace} = outcome, tenant_id, scope, marks) do
    outcome
    |> Map.delete(:trace)
    |> Map.put(:changes, step_changes(trace, tenant_id, scope))
    |> put_templates(Map.get(trace, :templates), tenant_id, scope, marks)
  end

  defp mask_trace(outcome, _tenant_id, _scope, _marks), do: outcome

  # What the step's templates gave (`Runner`'s `traced_templates/2`), as
  # `templates`, `%{template => {:ok, text} | {:error, message}}`, the text
  # shown as the values it read are: the piece each reference to a
  # variable, context name, input or step output gave is masked as that
  # part of the value is, at the path the reference took
  # (`StepVars.shown_read/6`: by the header it came from, a step output by
  # its marks, `StepVars.step_output_marks/1`, and a variable, context name
  # or input by its name too), then the whole text as a body is
  # (`DataMasker.shown_body/3`). The pieces are joined after masking, so a
  # masked value is masked where it was read and nowhere else.
  defp put_templates(outcome, %{} = templates, tenant_id, scope, marks)
       when map_size(templates) > 0 do
    Map.put(
      outcome,
      :templates,
      Map.new(templates, fn {template, resolved} ->
        {template, shown_template(resolved, tenant_id, scope, marks)}
      end)
    )
  end

  defp put_templates(outcome, _templates, _tenant_id, _scope, _marks), do: outcome

  defp shown_template(%{pieces: pieces}, tenant_id, scope, marks) do
    text =
      Enum.map_join(pieces, fn
        text when is_binary(text) -> text
        read -> shown_read(read, tenant_id, scope, marks)
      end)

    {:ok, DataMasker.shown_body(text, tenant_id, scope)}
  end

  defp shown_template(%{error: message}, _tenant_id, _scope, _marks), do: {:error, message}

  defp shown_read(%{namespace: "steps"} = read, tenant_id, scope, marks),
    do:
      StepVars.shown_read(
        read.value,
        Map.get(marks, "steps." <> read.name),
        read.segments,
        nil,
        tenant_id,
        scope
      )

  defp shown_read(
         %{namespace: "error", segments: segments, value: value},
         tenant_id,
         scope,
         _marks
       ),
       do: StepVars.shown_error_read(value, segments, tenant_id, scope)

  defp shown_read(%{namespace: "error_output", name: name} = read, tenant_id, scope, marks),
    do: StepVars.shown_read(read.value, Map.get(marks, name), [], name, tenant_id, scope)

  defp shown_read(%{namespace: namespace, name: name} = read, tenant_id, scope, marks) do
    mark = if namespace == "context", do: "context." <> name, else: name

    StepVars.shown_read(
      read.value,
      Map.get(marks, mark),
      read.segments,
      name,
      tenant_id,
      scope
    )
  end

  defp step_changes(
         %{phase: :request, before: %{msg: %{} = before}, after: after_view},
         tenant_id,
         scope
       ) do
    old = request_view(before)
    new = if is_map(after_view.msg), do: request_view(after_view.msg), else: old

    %{
      kind: :request,
      before: mask_request(old, tenant_id, scope),
      after: mask_request(new, tenant_id, scope),
      changed: %{
        method: old.method != new.method,
        url: old.url != new.url,
        # Added and removed headers too, which `changed_keys/2` (a value
        # replaced) leaves to the diff.
        headers?: old.headers != new.headers,
        headers: DataMasker.changed_keys(old.headers, new.headers)
      },
      answer: traced_answer(after_view, tenant_id, scope)
    }
  end

  defp step_changes(
         %{phase: :response, before: %{msg: %{} = before}, after: after_view},
         tenant_id,
         scope
       ) do
    old = Map.take(before, [:status, :headers])
    new = if is_map(after_view.msg), do: Map.take(after_view.msg, [:status, :headers]), else: old

    %{
      kind: :response,
      before: mask_response(Map.put_new(old, :headers, %{}), tenant_id, scope),
      after: mask_response(Map.put_new(new, :headers, %{}), tenant_id, scope),
      changed: %{
        status: Map.get(old, :status) != Map.get(new, :status),
        headers?: old[:headers] != new[:headers],
        headers: DataMasker.changed_keys(old[:headers] || %{}, new[:headers] || %{})
      },
      answer: traced_answer(after_view, tenant_id, scope)
    }
  end

  defp step_changes(
         %{phase: phase, before: %{body: old}, after: %{body: new} = after_view},
         tenant_id,
         scope
       )
       when phase in [:request_body, :response_body] and is_binary(old) and is_binary(new) do
    %{
      kind: :body,
      side: if(phase == :request_body, do: :request, else: :response),
      body: %{
        before: DataMasker.shown_body(old, tenant_id, scope),
        after: DataMasker.shown_body(new, tenant_id, scope),
        changed?: old != new,
        content_type: Map.get(after_view, :content_type)
      },
      answer: traced_answer(after_view, tenant_id, scope)
    }
  end

  defp step_changes(_trace, _tenant_id, _scope), do: nil

  defp traced_answer(%{answer: %{} = answer}, tenant_id, scope),
    do: mask_stop(%{answer: answer}, tenant_id, scope).answer

  defp traced_answer(_after, _tenant_id, _scope), do: nil

  # An answer's headers and body are shown as the exchange's would be.
  defp mask_stop(%{answer: %{} = answer} = stop, tenant_id, scope) do
    headers =
      answer
      |> Map.get(:headers, [])
      |> Map.new(fn {name, value} -> {name, value} end)
      |> DataMasker.shown_headers(tenant_id, scope)
      |> Enum.to_list()

    answer =
      case Map.get(answer, :body) do
        body when is_binary(body) and body != "" ->
          Map.put(answer, :body, DataMasker.shown_body(body, tenant_id, scope))

        _none ->
          answer
      end

    %{stop | answer: Map.put(answer, :headers, headers)}
  end

  defp mask_stop(stop, _tenant_id, _scope), do: stop

  # The upstream node's URLs and the copy of a played response are shown
  # as the exchange's would be.
  defp mask_upstream(nil, _tenant_id, _scope), do: nil

  defp mask_upstream(upstream, tenant_id, scope) do
    saved =
      case upstream.saved_output do
        %{record: %{} = record} = shown ->
          record =
            Map.new(record, fn {side, message} ->
              {side, mask_record(message, tenant_id, scope)}
            end)

          shown
          |> Map.put(:record, record)
          |> Map.update(:call_then, nil, &mask_call(&1, tenant_id, scope))
          |> Map.update(:call_now, nil, &mask_call(&1, tenant_id, scope))

        other ->
          other
      end

    %{
      upstream
      | forwarded: mask_call(upstream.forwarded, tenant_id, scope),
        call_then: mask_call(upstream.call_then, tenant_id, scope),
        call_now: mask_call(upstream.call_now, tenant_id, scope),
        saved_output: saved
    }
  end

  # A saved output's copy of the call is shown as the call's recorded
  # exchange would be.
  defp mask_saved_output(
         %{summary: %{saved_output: %{record: %{} = record} = saved} = summary} = outcome,
         tenant_id,
         scope
       ) do
    record =
      Map.new(record, fn {side, message} -> {side, mask_record(message, tenant_id, scope)} end)

    saved =
      saved
      |> Map.put(:record, record)
      |> Map.update(:call_then, nil, &mask_call(&1, tenant_id, scope))
      |> Map.update(:call_now, nil, &mask_call(&1, tenant_id, scope))

    summary = mask_summary_call(%{summary | saved_output: saved}, tenant_id, scope)
    %{outcome | summary: summary}
  end

  defp mask_saved_output(%{summary: %{call: %{}}} = outcome, tenant_id, scope),
    do: %{outcome | summary: mask_summary_call(outcome.summary, tenant_id, scope)}

  defp mask_saved_output(outcome, _tenant_id, _scope), do: outcome

  # A step's outputs (`Plugin.StepOutputs`), which the outcome carries as
  # the step left them: first as a recording keeps them
  # (`StepVars.redact_entry_outputs/2`: a secret store's `value` as the
  # placeholder, whatever the scope), then masked under `scope`: `headers`
  # as headers, `body` as a body, and an output a header mark names
  # (`StepVars.output_marks/1`) as that header.
  defp mask_outputs(%{outputs: %{}} = outcome, tenant_id, scope) do
    %{outputs: outputs} = redacted = StepVars.redact_entry_outputs(outcome, tenant_id)

    outputs =
      redacted
      |> StepVars.output_marks()
      |> Enum.reduce(outputs, fn {name, mark}, acc ->
        update_present(acc, name, &mask_marked_output(&1, mark, tenant_id, scope))
      end)
      |> update_present("headers", &DataMasker.shown_headers(&1, tenant_id, scope))
      |> update_present("body", &mask_output_body(&1, tenant_id, scope))

    %{redacted | outputs: outputs}
  end

  defp mask_outputs(outcome, _tenant_id, _scope), do: outcome

  defp mask_marked_output(%{} = value, "*", tenant_id, scope),
    do: DataMasker.shown_headers(value, tenant_id, scope)

  defp mask_marked_output(value, mark, tenant_id, scope)
       when is_binary(value) and is_binary(mark) and mark != "*",
       do: Map.fetch!(DataMasker.shown_headers(%{mark => value}, tenant_id, scope), mark)

  defp mask_marked_output(value, _mark, _tenant_id, _scope), do: value

  # A body output is text, a cut one's head (`StepVars.cut/1`), or a
  # decoded value: that one is masked as the JSON text it came as, and a
  # mask that changed it leaves that text.
  defp mask_output_body(body, tenant_id, scope) when is_binary(body),
    do: DataMasker.shown_body(body, tenant_id, scope)

  defp mask_output_body(%{"$cut" => true, "head" => head} = body, tenant_id, scope)
       when is_binary(head),
       do: %{body | "head" => DataMasker.shown_body(head, tenant_id, scope)}

  defp mask_output_body(body, tenant_id, scope) when is_map(body) or is_list(body) do
    case Jason.encode(body) do
      {:ok, text} ->
        shown = DataMasker.shown_body(text, tenant_id, scope)
        if shown == text, do: body, else: shown

      {:error, _not_json} ->
        body
    end
  end

  defp mask_output_body(body, _tenant_id, _scope), do: body

  # A dry run's resolved call (`:call`) shows its URL as the exchange's is.
  defp mask_summary_call(summary, tenant_id, scope),
    do: Map.update(summary, :call, nil, &mask_call(&1, tenant_id, scope))

  defp mask_call(%{url: url} = call, tenant_id, scope),
    do: %{call | url: DataMasker.shown_url(url, tenant_id, scope)}

  defp mask_call(call, _tenant_id, _scope), do: call

  defp mask_record(%{} = message, tenant_id, scope) do
    message
    |> update_present("headers", fn headers ->
      Enum.map(List.wrap(headers), fn
        [name, value] ->
          [name, %{name => value} |> DataMasker.shown_headers(tenant_id, scope) |> Map.get(name)]

        other ->
          other
      end)
    end)
    |> update_present("url", &DataMasker.shown_url(&1, tenant_id, scope))
    |> update_present("body", fn
      %{"text" => text} = body ->
        %{body | "text" => DataMasker.shown_body(text, tenant_id, scope)}

      body ->
        body
    end)
  end

  defp mask_record(message, _tenant_id, _scope), do: message

  # Only the keys a saved message has are masked; none is added.
  defp update_present(map, key, fun) do
    case Map.fetch(map, key) do
      {:ok, value} -> Map.put(map, key, fun.(value))
      :error -> map
    end
  end

  defp mask_vars(%{vars: vars} = outcome, tenant_id, scope, marks),
    do:
      mask_context(
        %{outcome | vars: StepVars.shown(vars, tenant_id, scope, marks)},
        tenant_id,
        scope,
        marks
      )

  defp mask_vars(outcome, tenant_id, scope, marks),
    do: mask_context(outcome, tenant_id, scope, marks)

  # The context a step wrote (spec 063), and the inputs a Call step gave
  # its callee, masked as variables of those names.
  defp mask_context(%{context: %{} = context} = outcome, tenant_id, scope, marks),
    do:
      mask_inputs(
        %{
          outcome
          | context: StepVars.shown(context, tenant_id, scope, StepVars.context_marks(marks))
        },
        tenant_id,
        scope,
        marks
      )

  defp mask_context(outcome, tenant_id, scope, marks),
    do: mask_inputs(outcome, tenant_id, scope, marks)

  defp mask_inputs(%{inputs: %{} = inputs} = outcome, tenant_id, scope, marks),
    do:
      mask_call_at(
        %{outcome | inputs: StepVars.shown(inputs, tenant_id, scope, marks)},
        tenant_id,
        scope,
        marks
      )

  defp mask_inputs(outcome, tenant_id, scope, marks),
    do: mask_call_at(outcome, tenant_id, scope, marks)

  # The request and context a call found (`Runner`'s `call_at/2`), shown
  # as a request's headers and URL and as context are.
  defp mask_call_at(outcome, tenant_id, scope, marks) do
    outcome
    |> update_present(:call_request, fn
      %{} = request ->
        request
        |> update_present(:headers, &DataMasker.shown_headers(&1, tenant_id, scope))
        |> update_present(:url, &DataMasker.shown_url(&1, tenant_id, scope))

      other ->
        other
    end)
    |> update_present(:call_context, fn
      %{} = context ->
        StepVars.shown(context, tenant_id, scope, StepVars.context_marks(marks))

      other ->
        other
    end)
  end

  # A step's Changes record (`Pipelines.Runner`): each value shown as its
  # location's kind is, a header under its name, a query parameter under
  # its name, a URL with its query masked, a variable as variables are
  # (`StepVars.shown/4`).
  defp mask_changes(%{written: changes} = outcome, tenant_id, scope, marks)
       when is_list(changes) do
    masked =
      Enum.map(changes, fn %{at: at} = change ->
        shown = &StepVars.shown_change(&1, at, tenant_id, scope, marks)
        %{change | old: shown.(change.old), new: shown.(change.new)}
      end)

    %{outcome | written: masked}
  end

  defp mask_changes(outcome, _tenant_id, _scope, _marks), do: outcome

  # A Rewrite step's `rewrites` summary, on an execution recorded before
  # Rewrite became a call/3 plugin; a step now records its writes as
  # `written` (`mask_changes/4`). Its header and query values are masked still.
  defp mask_rewrite(%{"type" => type} = rewrite, tenant_id, scope)
       when type in ["headers", "header", "query"] do
    shown =
      if type == "query",
        do: &DataMasker.shown_query_params(&1, tenant_id, scope),
        else: &DataMasker.shown_headers(&1, tenant_id, scope)

    Enum.reduce(["add", "set", "modify"], rewrite, fn key, acc ->
      case Map.get(acc, key) do
        %{} = values -> Map.put(acc, key, shown.(values))
        _ -> acc
      end
    end)
  end

  defp mask_rewrite(rewrite, _tenant_id, _scope), do: rewrite
end
