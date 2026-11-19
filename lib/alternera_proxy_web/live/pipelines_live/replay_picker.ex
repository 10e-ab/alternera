defmodule AlterneraProxyWeb.PipelinesLive.ReplayPicker do
  @moduledoc """
  What the pipelines list's send icon offers: the connected exchange and the
  pipeline's newest recorded executions, read when the icon is clicked, never
  per row.

  ## The query

  As `FlowExecutions`'s: `pipeline_executions` is partitioned by tenant and by
  week on its UUIDv7 `id` and `pipeline_id` has no index, so the walk of the
  primary key is held to the last day (`LastMatch`'s "The query") and the read
  to 5 seconds. A failed read is logged and said in the popover.

  Paths only: an execution's stored URL is not masked for the viewer, and the
  query is what masking would hide. An exchange no longer stored is left out,
  as the flow offers no replay of one, but for the connected one while the
  pipeline keeps its copy: that row goes from the copy (`:copy` on it), and
  says so. **New request** is always there, on `:request`
  (`PipelinesLive.ReplayRequest`).

  **Examples** lists the API examples of the operations the pipeline
  implements or wraps (`ApiDefinitions.PipelineStatus.of/3`,
  `ApiExamples.Listing.for_status/3`), the first five by definition name,
  operation and key, with how many more the API view has; a pick opens
  the example's Try through this pipeline (`:example`).
  """

  use AlterneraProxyWeb, :html

  require Ash.Query
  require Logger

  alias AlterneraProxy.Partition.UUIDv7
  alias AlterneraProxy.Pipelines.ApiDefinitions.PipelineStatus
  alias AlterneraProxy.Pipelines.ApiExamples.Listing
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.PipelineExecution
  alias AlterneraProxy.Pipelines.Private
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Proxy.TrafficQuery
  alias AlterneraProxyWeb.PipelinesLive.FlowComponents
  alias AlterneraProxyWeb.PipelinesLive.FlowExecutions
  alias AlterneraProxyWeb.PipelinesLive.LastMatch
  alias AlterneraProxyWeb.PipelinesLive.PreviewSetup
  alias AlterneraProxyWeb.PipelinesLive.ReplayRequest

  @newest 5
  @examples 5
  @window_seconds 86_400
  @read_ms 5_000

  @type t :: %{
          pipeline: %{id: String.t(), name: String.t(), revision: pos_integer() | nil},
          connected: map() | nil,
          rows: [FlowExecutions.row()],
          request: ReplayRequest.t(),
          examples: [%{id: String.t(), key: String.t(), operation: String.t(), summary: term()}],
          more_examples: non_neg_integer(),
          error: String.t() | nil
        }

  @doc """
  The offer for pipeline `id`, read as `user` in `tenant_id`. `{:refused,
  reason}` (for the log) for a pipeline not readable there, or a private one,
  which no request reaches.
  """
  @spec read(String.t(), term(), String.t()) :: {:ok, t()} | {:refused, String.t()}
  def read(id, user, tenant_id) do
    case Ash.get(Pipeline, id, actor: user, tenant: tenant_id) do
      {:ok, pipeline} ->
        if Private.private?(pipeline),
          do: {:refused, "pipeline #{id} is private"},
          else: {:ok, offer(pipeline, user, tenant_id)}

      {:error, error} ->
        {:refused, "pipeline #{inspect(id)} not read: #{inspect(error)}"}
    end
  end

  @doc "What a pick of the exchange `id` opens the dialog on (`ReplayHost`'s ask)."
  @spec source(t(), String.t()) :: map()
  def source(%{connected: %{exchange_id: id, copy: %{} = copy}}, id), do: %{copy: copy}
  def source(_picker, id), do: %{exchange_id: id}

  @doc "Whether the offer holds the example `id`: what comes from the browser is not trusted."
  @spec example_offered?(t(), term()) :: boolean()
  def example_offered?(%{examples: examples}, id),
    do: is_binary(id) and Enum.any?(examples, &(&1.id == id))

  def example_offered?(_picker, _id), do: false

  @doc "Whether the offer holds the exchange `id`: what comes from the browser is not trusted."
  @spec offered?(t(), term()) :: boolean()
  def offered?(%{connected: connected, rows: rows}, id) do
    is_binary(id) and
      ((connected != nil and connected.exchange_id == id) or
         Enum.any?(rows, &(&1.exchange_id == id)))
  end

  defp offer(pipeline, user, tenant_id) do
    id = to_string(pipeline.id)
    summary = %{id: id, name: pipeline.name, revision: pipeline.revision}
    connected = connected(pipeline, user, tenant_id)
    request = ReplayRequest.new(pipeline, tenant_id)
    {examples, more} = examples(pipeline, user, tenant_id)
    base = %{examples: examples, more_examples: more}

    case newest(id, user, tenant_id) do
      {:ok, executions} ->
        rows =
          executions
          |> FlowExecutions.rows(id, tenant_id, user)
          |> Enum.filter(&(is_binary(&1.exchange_id) and &1.status != :gone))

        Map.merge(base, %{
          pipeline: summary,
          connected: connected,
          rows: rows,
          request: request,
          error: nil
        })

      {:error, error} ->
        Logger.error(
          "Pipelines list: the executions of pipeline #{id} not read: #{inspect(error)}"
        )

        Map.merge(base, %{
          pipeline: summary,
          connected: connected,
          rows: [],
          request: request,
          error: "The requests could not be read."
        })
    end
  end

  # The first @examples examples of the operations it implements or wraps,
  # by definition name, operation and key, and how many more there are.
  defp examples(pipeline, user, tenant_id) do
    entries = PipelineStatus.of(pipeline, tenant_id, user)
    names = Map.new(entries, &{to_string(&1.id), &1.name})

    all =
      entries
      |> Listing.for_status(user, tenant_id)
      |> Enum.sort_by(fn {{id, operation}, _examples} -> {names[id], id, operation} end)
      |> Enum.flat_map(&elem(&1, 1))
      |> Enum.map(fn example ->
        %{
          id: to_string(example.id),
          key: example.key,
          operation: example.operation,
          summary: (example.body || %{})["summary"]
        }
      end)

    {Enum.take(all, @examples), max(length(all) - @examples, 0)}
  end

  defp newest(pipeline_id, user, tenant_id) do
    floor = UUIDv7.from_datetime(DateTime.add(UUIDv7.now(), -@window_seconds, :second))

    # The requests it matched: one where it was only called is its caller's
    # to replay (`PipelineExecution.called?/1`).
    PipelineExecution
    |> Ash.Query.filter(pipeline_id == ^pipeline_id and id >= ^floor and not called)
    |> Ash.Query.sort(id: :desc)
    |> Ash.Query.limit(@newest)
    |> Ash.Query.select([
      :id,
      :exchange_id,
      :inserted_at,
      :method,
      :original_url,
      :pipeline_revision,
      :execution_time_us,
      :success,
      :error_message
    ])
    |> Ash.read(actor: user, tenant: tenant_id, timeout: @read_ms)
  end

  defp connected(%{source_exchange_id: nil}, _user, _tenant_id), do: nil

  defp connected(%{source_exchange_id: id} = pipeline, user, tenant_id) do
    HttpExchange
    |> Ash.Query.filter(id == ^id and id >= ^TrafficQuery.id_floor_for(id))
    |> Ash.Query.select([:id, :method, :url, :status_code])
    |> Ash.read_one(actor: user, tenant: tenant_id, timeout: @read_ms)
    |> case do
      {:ok, nil} ->
        connected_copy(pipeline, id, user, tenant_id)

      {:ok, exchange} ->
        connected_row(exchange)

      {:error, error} ->
        Logger.error("Pipelines list: connected exchange #{id} not read: #{inspect(error)}")
        nil
    end
  end

  defp connected_copy(pipeline, id, user, tenant_id) do
    pipeline_id = to_string(pipeline.id)

    case PreviewSetup.linked_copy(pipeline_id, id, user, tenant_id) do
      {{:ok, copy}, _at} ->
        copy
        |> connected_row()
        |> Map.put(:copy, %{
          pipeline_id: pipeline_id,
          exchange_id: id,
          direction: ReplayRequest.direction(pipeline, tenant_id)
        })

      {:gone, nil} ->
        nil
    end
  end

  defp connected_row(exchange) do
    %{
      exchange_id: exchange.id,
      at: FlowExecutions.exchange_time(exchange.id),
      method: exchange.method,
      path: exchange.url && (URI.parse(exchange.url).path || "/"),
      status: Map.get(exchange, :status_code),
      copy: nil
    }
  end

  attr :picker, :map, required: true
  attr :current_user, :any, required: true

  @doc "The popover under the send icon of a tree row, on a `relative` wrapper."
  def popover(assigns) do
    ~H"""
    <.popover_panel
      id="replay-picker"
      on_close="replay_picker_close"
      class="w-96 max-w-[90vw] overflow-hidden text-left"
    >
      <h3 class="px-3 py-2 text-sm font-semibold text-gray-900 dark:text-white">Send a request</h3>
      <.list picker={@picker} current_user={@current_user} />
    </.popover_panel>
    """
  end

  attr :picker, :map, required: true
  attr :current_user, :any, required: true

  @doc "The offer: picks and the way to all executions."
  def list(assigns) do
    ~H"""
    <div
      id="replay-picker-list"
      class="divide-y divide-gray-200 dark:divide-gray-700 border-t border-gray-200 dark:border-gray-700"
    >
      <p
        :if={@picker.error}
        id="replay-picker-error"
        class="px-3 py-2 text-xs text-red-600 dark:text-red-400"
      >
        {@picker.error}
      </p>
      <p
        :if={is_nil(@picker.error) and is_nil(@picker.connected) and @picker.rows == []}
        id="replay-picker-empty"
        class="px-3 py-2 text-xs text-gray-500 dark:text-gray-300"
      >
        No recorded requests yet.
      </p>
      <button
        :if={@picker.connected}
        type="button"
        id="replay-picker-connected"
        phx-click="replay_picker_pick"
        phx-value-exchange={@picker.connected.exchange_id}
        class="block w-full px-3 py-2 text-left hover:bg-gray-50 dark:hover:bg-gray-700/50"
      >
        <span class="flex items-center gap-1.5">
          <.alternera_badge color="sky">Connected</.alternera_badge>
          <span class="truncate font-mono text-xs text-gray-900 dark:text-white">
            {@picker.connected.method} {@picker.connected.path}
          </span>
        </span>
        <span class="block text-xs text-gray-500 dark:text-gray-300">
          {join([
            time(@picker.connected.at, @current_user),
            status_text(@picker.connected.status),
            @picker.connected.copy && "from the stored copy"
          ])}
        </span>
      </button>
      <button
        :for={row <- @picker.rows}
        type="button"
        id={"replay-picker-row-#{row.id}"}
        phx-click="replay_picker_pick"
        phx-value-exchange={row.exchange_id}
        class="block w-full px-3 py-2 text-left hover:bg-gray-50 dark:hover:bg-gray-700/50"
      >
        <span class="block truncate font-mono text-xs text-gray-900 dark:text-white">
          {row.method} {row.path}
        </span>
        <span class="flex items-center gap-1.5 text-xs text-gray-500 dark:text-gray-300">
          {time(row.at, @current_user)}
          <.alternera_badge color={if row.success? == false, do: "orange", else: "sky"}>
            {outcome(row)}
          </.alternera_badge>
        </span>
      </button>
      <div :if={@picker.examples != []} id="replay-picker-examples" class="py-1">
        <p class="px-3 pt-1 text-xs font-medium text-gray-700 dark:text-gray-200">Examples</p>
        <button
          :for={example <- @picker.examples}
          type="button"
          id={"replay-picker-example-#{example.id}"}
          phx-click="replay_picker_example"
          phx-value-example={example.id}
          class="block w-full px-3 py-1.5 text-left hover:bg-gray-50 dark:hover:bg-gray-700/50"
        >
          <span class="block truncate font-mono text-xs text-gray-900 dark:text-white">
            {example.operation} · {example.key}
          </span>
          <span
            :if={is_binary(example.summary)}
            class="block truncate text-xs text-gray-500 dark:text-gray-300"
          >
            {example.summary}
          </span>
        </button>
        <.link
          :if={@picker.more_examples > 0}
          id="replay-picker-examples-more"
          navigate={~p"/pipelines?#{[pipelines_tab: "apis"]}"}
          class="block px-3 py-1 text-xs text-blue-600 dark:text-blue-400 hover:underline"
        >
          {@picker.more_examples} more in the API view
        </.link>
      </div>
      <div class="flex items-center justify-between gap-2 px-3 py-2">
        <.alternera_button
          id="replay-picker-new"
          size="xs"
          variant="secondary"
          phx-click="replay_picker_new"
        >
          New request
        </.alternera_button>
        <.link
          id="replay-picker-all"
          navigate={FlowComponents.flow_path(@picker.pipeline.id, nil, tab: :executions)}
          data-workbench-open={
            FlowComponents.workbench_key(@picker.pipeline.id, nil, tab: :executions)
          }
          class="text-xs text-blue-600 dark:text-blue-400 hover:underline"
        >
          All executions
        </.link>
      </div>
    </div>
    """
  end

  defp time(nil, _user), do: nil
  defp time(at, user), do: LastMatch.absolute_time(at, user)

  defp join(parts), do: parts |> Enum.reject(&is_nil/1) |> Enum.join(" · ")

  defp status_text(status) when is_integer(status), do: "#{status}"
  defp status_text(_status), do: nil

  defp outcome(row) do
    word =
      case row.success? do
        false -> "failed"
        _ok -> "ok"
      end

    join_words(row.status, word)
  end

  defp join_words(status, word) when is_integer(status), do: "#{status} #{word}"
  defp join_words(_status, word), do: word
end
