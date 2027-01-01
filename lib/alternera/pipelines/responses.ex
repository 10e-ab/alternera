defmodule Alternera.Pipelines.Responses do
  @moduledoc """
  What a pipeline may answer the client with, from its settings alone,
  nothing run: the editor's list beside On error's errors
  (`Pipelines.Raises`), and the MCP tool `get_pipeline_responses`.

  `of/1` reads one pipeline:

    * `answers`: the statuses its steps answer with, each with the steps
      that do, in every section (a Respond in Before answers early, one in
      After replaces the response, one in On error or a catch answers an
      error). A step's statuses are its plugin's optional `responses/1`
      (`Alternera.Plugin`); `:others` in it, or a plugin without it
      whose step makes a response (`StepAnalysis.produces_response?/1`),
      puts the step in `run_time` instead, as does a step whose To rows
      write the response status (`{"in": "response_status"}`).
    * `pivot`: `:upstream` (whatever the upstream answers), `:continue`
      (whatever the pipelines inside answer) or nil (its own steps).
    * `errors`: the statuses the client gets for an error nothing
      answers, grouped by status, each with its types: `Raises.of/1`'s
      types and their statuses, the runner's any-step types (each its
      type's, `ErrorAnswer.default_status/1`: 500, or 504 for a time-out), the
      types steps raise unnamed, `memory_limit` (503 for a request, else
      502) when a step holds a body, which the proxy may have no memory to
      spare for, and `body_too_large` (413 for a request body, else 502)
      when such a step's pipeline refuses past its limit (`over_limit`,
      `BodySteps.effect/2`).
      `on_error_answers?` says whether On error holds a step that answers,
      in which case those statuses apply only when it does not.

  A disabled node, and what a disabled container holds, answers nothing.
  A Call's callee is not followed: a Call whose rows write the response
  is one `run_time` step.

  `around/2` is `of/1` for each pipeline that can wrap this one
  (`Nesting.wrappers/2`, outermost first), with its class: `:matches`
  wraps every request this one takes, `:may_match` some. `proxy/2` lists
  what the proxy itself answers for a request that would reach the
  pipeline, from the settings that turn each answer on (the reverse sites
  its host pattern matches, `Pipelines.SiteUpstream`, disabled ones left out since they answer 421
  to everything; the tenant's database outage policy; the pipeline's
  access block). A pipeline takes both doors: the forward proxy's
  requests for its host as much as a reverse site's, so the forward
  door's answers are always listed.
  """

  require Logger

  alias Alternera.Pipelines.Access
  alias Alternera.Pipelines.BodySteps
  alias Alternera.Pipelines.ErrorAnswer
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Nesting
  alias Alternera.Pipelines.Node
  alias Alternera.Pipelines.Raises
  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.SiteUpstream
  alias Alternera.Pipelines.Step
  alias Alternera.Pipelines.StepAnalysis
  alias Alternera.Pipelines.StepKinds
  alias Alternera.Settings

  @sections [:before, :implementation, :after, :on_error]

  @type source :: %{
          id: String.t() | nil,
          path: String.t(),
          plugin: String.t() | nil,
          section: String.t()
        }
  @type answer :: %{status: String.t(), from: [source()]}
  @type error :: %{status: String.t(), types: [String.t()]}
  @type t :: %{
          answers: [answer()],
          run_time: [source()],
          pivot: :upstream | :continue | nil,
          errors: [error()],
          on_error_answers?: boolean()
        }
  @type proxy_answer :: %{status: String.t(), reason: String.t()}

  @doc """
  What `pipeline` (section keys holding node lists) may answer (see the
  module doc). `raises` is `Raises.of(pipeline)` when the caller has it
  already. `tenant_id` is the tenant whose API definitions and schemas
  its steps name, for an editor's draft that does not carry it; a stored
  pipeline's own `tenant_id` serves otherwise.
  """
  @spec of(map(), map() | nil, String.t() | nil) :: t()
  def of(pipeline, raises \\ nil, tenant_id \\ nil) when is_map(pipeline) do
    found =
      Enum.flat_map(@sections, fn key ->
        section = Atom.to_string(key)

        pipeline
        |> Flow.get(key)
        |> Node.flatten(section, skip_disabled: true)
        |> Enum.flat_map(fn {node, path} -> step_answers(node, path, section) end)
      end)

    {run_time, statuses} = Enum.split_with(found, &(&1.status == :others))

    answers =
      statuses
      |> Enum.group_by(& &1.status, & &1.source)
      |> Enum.map(fn {status, from} ->
        %{status: Integer.to_string(status), from: Enum.uniq(from)}
      end)
      |> Enum.sort_by(&status_order(&1.status))

    %{
      answers: answers,
      run_time: run_time |> Enum.map(& &1.source) |> Enum.uniq(),
      pivot: pivot(pipeline),
      errors:
        errors(
          pipeline,
          raises || Raises.of(pipeline),
          tenant_id || own_tenant(pipeline)
        ),
      on_error_answers?: Enum.any?(found, &(&1.source.section == "on_error"))
    }
  end

  # A record read without its tenant holds `%Ash.NotLoaded{}` there.
  defp own_tenant(pipeline) do
    case Map.get(pipeline, :tenant_id) do
      tenant_id when is_binary(tenant_id) -> tenant_id
      _none -> nil
    end
  end

  @doc """
  `of/1` for each of `others` that can wrap `pipeline` (`Nesting.wrappers/2`),
  outermost first: `%{id, name, class, responses}`.
  """
  @spec around(map(), [map()]) :: [map()]
  def around(pipeline, others) when is_map(pipeline) and is_list(others),
    do: pipeline |> Nesting.wrappers(others) |> wrapped()

  @doc """
  `around/2` on wrappers already found: each `%{pipeline, class}` as
  `Nesting.wrappers/2` gives them, extra keys ignored.
  """
  @spec wrapped([%{required(:pipeline) => map(), required(:class) => atom()}]) :: [map()]
  def wrapped(wrappers) when is_list(wrappers) do
    for %{pipeline: wrapper, class: class} <- wrappers do
      %{
        id: to_string(wrapper.id),
        name: Map.get(wrapper, :name),
        class: class,
        responses: of(wrapper)
      }
    end
  end

  @doc """
  What the proxy answers itself for a request that would reach `pipeline`
  of `tenant_id`, before or instead of its steps, each `%{status, reason}`.
  Only answers a setting turns on are listed; the request-level limits
  every request meets (a malformed head 400, a head over its size 431, a
  slow client 408) are not.
  """
  @spec proxy(map(), String.t() | nil) :: [proxy_answer()]
  def proxy(pipeline, tenant_id) when is_map(pipeline) do
    sites =
      tenant_id
      |> SiteUpstream.matching_sites(Map.get(pipeline, :host_pattern))
      |> Enum.filter(& &1.enabled)

    (forward_door() ++
       reverse_door(sites) ++
       access(pipeline) ++
       answer_only(sites, pipeline) ++
       outage(tenant_id))
    |> Enum.sort_by(&status_order(&1.status))
  end

  # ── a step's answers ───────────────────────────────────────────────────

  defp step_answers(node, path, section) do
    if Node.type(node) == :step and not Node.disabled?(node) and Step.enabled?(node) do
      source = %{
        id: Node.id(node),
        path: path,
        plugin: plugin(node),
        section: section
      }

      statuses = Enum.uniq(own_statuses(node) ++ status_rows(node))
      Enum.map(statuses, &%{status: &1, source: source})
    else
      []
    end
  end

  defp own_statuses(node) do
    settings = Node.settings(node)

    case StepKinds.fetch(plugin(node)) do
      {:ok, module} ->
        if Code.ensure_loaded?(module) and function_exported?(module, :responses, 1),
          do: module |> declared(settings) |> valid(module),
          else: undeclared(node)

      :error ->
        undeclared(node)
    end
  end

  defp declared(module, settings) do
    module.responses(settings)
  rescue
    error ->
      Logger.error("#{inspect(module)}.responses/1 raised: #{Exception.message(error)}")
      [:others]
  end

  # What is not a status or `:others` is a plugin's bug: said, and left out.
  defp valid(statuses, module) do
    {valid, invalid} = Enum.split_with(List.wrap(statuses), &valid?/1)

    if invalid != [],
      do:
        Logger.warning(
          "#{inspect(module)}.responses/1 gave what is no status (100..599) or :others, " <>
            "left out: #{inspect(invalid)}"
        )

    valid
  end

  defp valid?(:others), do: true
  defp valid?(status), do: is_integer(status) and status in 100..599

  defp undeclared(node) do
    if StepAnalysis.produces_response?(node), do: [:others], else: []
  end

  # A To row that writes the response's status sets one only the run knows.
  defp status_rows(node) do
    settings = Node.settings(node)

    rows =
      case Map.get(settings, "target") do
        %{} = to -> [%{"to" => to} | List.wrap(Map.get(settings, "targets"))]
        _none -> List.wrap(Map.get(settings, "targets"))
      end

    if Enum.any?(rows, &match?(%{"to" => %{"in" => "response_status"}}, &1)),
      do: [:others],
      else: []
  end

  defp plugin(node) do
    case Node.step_kind(node) do
      nil -> nil
      kind -> to_string(kind)
    end
  end

  defp pivot(pipeline) do
    case Flow.pivot_kind(pipeline) do
      kind when kind in [:upstream, :continue] -> kind
      _own -> nil
    end
  end

  # ── errors nothing answers ─────────────────────────────────────────────

  defp errors(pipeline, %{types: types, others: others}, tenant_id) do
    typed = Enum.map(types, &{&1.status, &1.type})
    any_step = Enum.map(Raises.any_step(pipeline), &{default_status(&1), &1})

    unnamed =
      if others == [],
        do: [],
        else: [{"its fail status, else 500 (502 for a plugin's own)", "unnamed types"}]

    body =
      case BodySteps.effect(tenant_id, pipeline) do
        :refuse ->
          [
            {"503 for a request, else 502", "memory_limit"},
            {"413 for a request body, else 502", "body_too_large"}
          ]

        :bypass ->
          [{"503 for a request, else 502", "memory_limit"}]

        nil ->
          []
      end

    (typed ++ any_step ++ unnamed ++ body)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {status, types} -> %{status: status, types: Enum.uniq(types)} end)
    |> Enum.sort_by(&status_order(&1.status))
  end

  defp default_status(type),
    do: type |> Runner.Error.new("") |> ErrorAnswer.default_status() |> Integer.to_string()

  # ── the proxy's own answers ────────────────────────────────────────────

  defp forward_door do
    [
      %{status: "407", reason: "the forward proxy's sign-in fails"},
      %{
        status: "429",
        reason: "the forward client's usage plan is over its rate or quota"
      }
    ]
  end

  defp reverse_door([]), do: []

  defp reverse_door(sites) do
    signing = Enum.reject(sites, &(&1.sign_in == :open))
    planned = Enum.filter(sites, &(&1.default_plan? or &1.anonymous_plan?))

    sign_in =
      if signing == [] do
        []
      else
        names = site_names(signing)

        [
          %{status: "401", reason: "sign-in fails or is missing at #{names}"},
          %{status: "403", reason: "a signed-in client is outside its allowed networks"},
          %{status: "429", reason: "too many failed sign-ins from the client's address"}
        ]
      end

    plans =
      cond do
        planned != [] ->
          [
            %{
              status: "429",
              reason: "the client's usage plan is over its rate or quota (#{site_names(planned)})"
            }
          ]

        signing != [] ->
          [%{status: "429", reason: "a signed-in client's usage plan is over its rate or quota"}]

        true ->
          []
      end

    sign_in ++ plans
  end

  defp site_names(sites) do
    sites |> Enum.map(& &1.name) |> Enum.uniq() |> Enum.join(", ")
  end

  defp access(pipeline) do
    if Access.restricted?(pipeline),
      do: [%{status: "403", reason: "the pipeline's access block refuses the client"}],
      else: []
  end

  # An answer-only site answers 404 when nothing in the matched set does.
  defp answer_only(sites, pipeline) do
    case Enum.reject(sites, & &1.upstream?) do
      [] ->
        []

      answer_only ->
        if pivot(pipeline) == nil and
             Runner.produces_response?(Flow.get(pipeline, :implementation)),
           do: [],
           else: [
             %{
               status: "404",
               reason: "#{site_names(answer_only)} has no upstream and no pipeline answers"
             }
           ]
    end
  end

  defp outage(nil), do: []

  defp outage(tenant_id) do
    case {Settings.get_database_outage_policy(tenant_id),
          Settings.get_spool_full_policy(tenant_id)} do
      {:refuse, _unused} ->
        [%{status: "503", reason: "the database is down and the tenant refuses then"}]

      {:spool, :refuse} ->
        [
          %{
            status: "503",
            reason:
              "the database is down, the disk for recordings is full and the tenant refuses then"
          }
        ]

      _served ->
        []
    end
  end

  # Statuses in number order; a text that starts with none ("upstream …")
  # goes last.
  defp status_order(status) do
    case Integer.parse(status) do
      {number, _rest} -> {0, number, status}
      :error -> {1, 0, status}
    end
  end
end
