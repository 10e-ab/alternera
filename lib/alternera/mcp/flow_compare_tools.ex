defmodule Alternera.Mcp.FlowCompareTools do
  @moduledoc """
  `compare_traffic_with_pipeline`: recorded requests another system handled,
  run through a pipeline, and what the two did differently
  (`Testing.FlowComparison`), as the Workbench's comparison tabs show it.

  The backends' answers come from the recording, so nothing is sent, and
  nothing is stored. Values are masked for the caller as recorded traffic is,
  a long one is cut, and a list says how many rows it left out.
  """

  use Ash.Resource,
    domain: Alternera.Mcp,
    authorizers: [Ash.Policy.Authorizer],
    fragments: [Alternera.Mcp.ApiRoutes]

  alias Alternera.Accounts.Tenant
  alias Alternera.MaskingAccess
  alias Alternera.Mcp.ErrorLog
  alias Alternera.Pipelines.Explore
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Preview
  alias Alternera.Testing.FlowBatch
  alias Alternera.Testing.FlowComparison

  @max_requests 100
  @value_max 300
  @diff_max 1_000
  @examples 5
  # Rows of one list; the most common differences come first.
  @max_rows 50

  json_api do
    type "flow-comparison"

    routes do
      base "/tenants/:tenant_id"
      route :post, "/pipelines/compare-traffic", :compare_traffic_with_pipeline
    end
  end

  actions do
    action :compare_traffic_with_pipeline, :map do
      description """
      Run recorded requests through a pipeline with the backends' recorded
      answers, and list what it does differently. Sends and saves nothing.
      """

      argument :exchange_id, :string do
        description "A recorded request to the old system"
        allow_nil? false
      end

      argument :pipeline, :string do
        description "The new pipeline (name or id), enabled or not"
        allow_nil? false
      end

      argument :requests, :integer do
        description "1 (default): this request, call by call. More: the newest N to the same host that match the pipeline, differences counted"
        default 1
        constraints min: 1, max: @max_requests
      end

      run fn input, context -> comparison(input.arguments, context) end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # It runs a pipeline, as the Workbench's tabs do for the same roles.
    policy action(:compare_traffic_with_pipeline) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer]}
    end
  end

  defp comparison(%{exchange_id: exchange_id, pipeline: name, requests: requests}, context) do
    # A model may write out an argument it leaves alone.
    count = requests || 1
    actor = Map.get(context, :actor)

    with {:ok, tenant} <- tenant(context, actor),
         {:ok, exchange} <- exchange(String.trim(exchange_id), actor, tenant.id),
         {:ok, pipelines} <- pipelines(actor, tenant.id),
         {:ok, pipeline} <- Explore.find_pipeline(pipelines, name) do
      opts = [actor: actor, tenant: tenant, scope: MaskingAccess.scope(actor, tenant.id)]
      base = %{pipeline: pipeline.name, pipeline_id: to_string(pipeline.id)}

      result =
        if count == 1,
          do: FlowComparison.one(exchange, pipeline, pipelines, opts),
          else: FlowComparison.many(exchange, pipeline, pipelines, [{:limit, count} | opts])

      case result do
        {:ok, %{calls: _calls} = view} -> {:ok, Map.merge(base, one(view, exchange_id))}
        {:ok, summary} -> {:ok, Map.merge(base, many(summary))}
        {:error, reason} -> {:error, FlowComparison.refusal(reason)}
      end
    end
  end

  defp tenant(%{tenant: id}, actor) when is_binary(id) do
    with {:error, error} <- Ash.get(Tenant, id, actor: actor) do
      ErrorLog.log("read the tenant to compare traffic", error)
      {:error, "The tenant could not be read"}
    end
  end

  defp tenant(_context, _actor), do: {:error, "This tool needs a tenant"}

  defp exchange(id, actor, tenant_id) do
    with {:ok, _uuid} <- Ecto.UUID.cast(id),
         {:ok, %{direction: :reverse} = exchange} <-
           Preview.load_exchange(id, actor, tenant_id) do
      {:ok, exchange}
    else
      :gone -> {:error, "Exchange #{id} is not stored"}
      {:ok, _sent} -> {:error, "Exchange #{id} is not a request that came in to a reverse site"}
      :error -> {:error, "Exchange #{inspect(id)} could not be read"}
    end
  end

  defp pipelines(actor, tenant_id) do
    with {:error, error} <- Ash.read(Pipeline, actor: actor, tenant: tenant_id) do
      ErrorLog.log("read the pipelines to compare traffic", error)
      {:error, "The pipelines could not be read"}
    end
  end

  # -- One request -------------------------------------------------------------

  defp one(view, exchange_id) do
    %{
      exchange_id: exchange_id,
      # As it counts among many.
      result: FlowBatch.outcome(%{diff: view, not_replayable: view.not_replayable}),
      answer: [],
      calls: [],
      ignored: view.ignored
    }
    |> put_rows(:answer, differing_first(view.answer), &row/1)
    |> put_rows(:calls, view.calls, &call/1)
    |> put_some(:order, view.order && Map.take(view.order, [:old, :new]))
    |> put_some(:failed_steps, Enum.map(view.failures, &step/1))
    |> put_some(:not_replayable_steps, Enum.map(view.not_replayable, &step/1))
  end

  defp call(call) do
    %{method: call.method, url: call.url, outcome: call.outcome}
    |> put_some(:made_by, call.made_by && call.made_by.name)
    |> put_some(:recorded_status, call.old && call.old.status)
    |> put_rows(:differences, differing_first(call.details), &row/1)
  end

  defp row(row) do
    %{part: row.part, outcome: row.outcome}
    |> put_some(:name, row[:name])
    |> put_some(:old, cut(row.old))
    |> put_some(:new, cut(row.new))
    # A body that is not JSON has only its changed lines.
    |> put_some(:diff, cut(row[:diff], @diff_max))
    |> put_some(:note, row[:note])
  end

  defp step(%{step: step} = at),
    do: %{step: step.name, step_id: step.step_id} |> put_some(:message, cut(at.message))

  # -- Many --------------------------------------------------------------------

  defp many(summary) do
    not_compared =
      summary.requests
      |> Enum.filter(&(&1.outcome == :not_compared and &1.reason != nil))
      |> Enum.group_by(&FlowComparison.refusal(&1.reason), & &1.id)
      |> Enum.map(fn {reason, ids} -> counted(%{reason: reason}, ids) end)
      |> Enum.sort_by(& &1.requests, :desc)

    %{
      requests: summary.total,
      outcomes: summary.counts,
      findings: [],
      ignored: summary.ignored,
      scanned: summary.scanned
    }
    |> put_rows(:findings, summary.findings, &finding/1)
    |> put_rows(:not_compared, not_compared, & &1)
    |> put_some(:note, note(summary))
  end

  # No findings among no requests must not read as "no differences".
  defp note(%{total: 0} = summary) do
    "Nothing was compared: none of the #{summary.scanned} newest requests to this host " <>
      "matches the pipeline's conditions"
  end

  defp note(%{more?: true}), do: "Older requests were not looked through"
  defp note(_summary), do: nil

  defp finding(finding) do
    finding
    |> row()
    |> Map.put(:where, where(finding.where))
    |> counted(finding.ids)
  end

  defp where(:answer), do: "answer to the client"
  defp where(:order), do: "order of the calls"
  defp where(:step), do: "step"
  defp where(endpoint), do: to_string(endpoint)

  defp counted(map, ids),
    do: Map.merge(map, %{requests: length(ids), exchange_ids: Enum.take(ids, @examples)})

  defp cut(value, max \\ @value_max)

  defp cut(value, max) when is_binary(value) and byte_size(value) > max,
    do: String.slice(value, 0, max) <> "…"

  defp cut(value, _max), do: value

  # What is ignored or the same goes last, where a long list is cut.
  defp differing_first(rows), do: Enum.sort_by(rows, &(&1.outcome in [:ignored, :same]))

  defp put_rows(map, key, rows, fun) do
    {shown, left_out} = Enum.split(rows, @max_rows)

    map
    |> put_some(key, Enum.map(shown, fun))
    |> put_some(:"#{key}_left_out", left_out != [] && length(left_out))
  end

  defp put_some(map, _key, value) when value in [nil, false, []], do: map
  defp put_some(map, key, value), do: Map.put(map, key, value)
end
