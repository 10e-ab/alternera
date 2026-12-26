defmodule AlterneraWeb.PipelinesLive.ReplayPicker do
  @moduledoc """
  What the pipelines list's send icon and the flow's **Send request** offer:
  the connected exchange and the pipeline's newest recorded executions, read
  when the button is clicked, never per row.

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
  `ApiExamples.Listing.for_status/3`), the first twenty by definition name and
  operation, then in the listing's order (the order set by hand,
  `ApiExample.position`, then key), with how many more the API view has (a
  link to the APIs tab with the first example's definition opened); a pick
  opens the example's Try through this pipeline (`:example`).

  `list/1` draws the two as tabs, **Recent** and **Examples**, switched in
  the browser.

  ## Two hosts

  The pipelines list keeps the offer in an assign, the flow in its state
  (`FlowExecutions.replay/3`); both hand a pick to `ask/5`, which checks it
  against the offer, reads the role again and builds the host's ask
  (`PipelinesLive.ReplayHost`). The flow draws it with an `id` of its own (a
  Workbench tab may be open over the list) and a `target` (the tab's
  component).
  """

  use AlterneraWeb, :html

  require Ash.Query
  require Logger

  alias Alternera.Partition.UUIDv7
  alias Alternera.Pipelines.ApiDefinitions.PipelineStatus
  alias Alternera.Pipelines.ApiExamples.Listing
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PipelineExecution
  alias Alternera.Pipelines.Private
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Proxy.TrafficQuery
  alias AlterneraWeb.PipelinesLive.FlowComponents
  alias AlterneraWeb.PipelinesLive.FlowExecutions
  alias AlterneraWeb.PipelinesLive.LastMatch
  alias AlterneraWeb.PipelinesLive.PreviewSetup
  alias AlterneraWeb.PipelinesLive.ReplayRequest
  alias AlterneraWeb.TestWriteAccess

  @newest 5
  @examples 20
  @window_seconds 86_400
  @read_ms 5_000

  @type t :: %{
          pipeline: %{id: String.t(), name: String.t(), revision: pos_integer() | nil},
          connected: map() | nil,
          rows: [FlowExecutions.row()],
          request: ReplayRequest.t(),
          examples: [
            %{
              id: String.t(),
              definition_id: String.t(),
              key: String.t(),
              operation: String.t(),
              summary: term()
            }
          ],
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

  @type pick :: {:exchange, term()} | {:example, term()} | :new

  @doc """
  The ask (`ReplayHost.ask/4`) of a pick in the offer `picker`, nil with none
  open: `:ignored` (logged) for a pick the offer does not hold, `{:refused,
  message}` (logged) for a member who may not replay. `opts`: `:who`, the
  host in the log, and `:draft?`, whether a draft of the pipeline is open.
  """
  @spec ask(t() | nil, pick(), term(), String.t(), keyword()) ::
          {:ok, map()} | {:refused, String.t()} | :ignored
  def ask(picker, pick, user, tenant_id, opts) do
    who = Keyword.fetch!(opts, :who)

    case picked(picker, pick) do
      {:ok, source, action} ->
        case TestWriteAccess.check(user, tenant_id) do
          :granted ->
            {:ok,
             Map.merge(source, %{
               pipeline: picker.pipeline,
               draft?: Keyword.get(opts, :draft?, false)
             })}

          access ->
            TestWriteAccess.log_refusal(who, user, tenant_id, access)
            {:refused, TestWriteAccess.refusal_message(access, action)}
        end

      :ignored ->
        Logger.warning("#{who}: ignored the pick #{inspect(pick)}, which the offer does not hold")
        :ignored
    end
  end

  defp picked(nil, _pick), do: :ignored

  defp picked(picker, {:exchange, id}) do
    if offered?(picker, id),
      do: {:ok, source(picker, id), "replay a request"},
      else: :ignored
  end

  defp picked(picker, {:example, id}) do
    if example_offered?(picker, id),
      do: {:ok, %{example: %{example_id: id}}, "try an example"},
      else: :ignored
  end

  defp picked(picker, :new), do: {:ok, %{request: picker.request}, "replay a request"}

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
  # by definition name and operation, each operation's in the listing's
  # order (position, then key), and how many more there are.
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
          definition_id: to_string(example.api_definition_id),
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
  attr :id, :string, default: "replay-picker", doc: "its DOM id, and the prefix of its parts'"
  attr :target, :any, default: nil, doc: "the `phx-target` of its events; nil is the LiveView"

  @doc "The popover under the send button, on a `relative` wrapper."
  def popover(assigns) do
    ~H"""
    <.popover_panel
      id={@id}
      on_close={
        if(@target,
          do: JS.push("replay_picker_close", target: @target),
          else: "replay_picker_close"
        )
      }
      class="w-96 max-w-[90vw] overflow-hidden text-left"
    >
      <h3 class="px-3 py-2 text-sm font-semibold text-gray-900 dark:text-white">Send a request</h3>
      <.list picker={@picker} current_user={@current_user} id={@id} target={@target} />
    </.popover_panel>
    """
  end

  attr :picker, :map, required: true
  attr :current_user, :any, required: true
  attr :id, :string, default: "replay-picker", doc: "the prefix of its parts' DOM ids"
  attr :target, :any, default: nil, doc: "the `phx-target` of its events; nil is the LiveView"

  @doc """
  The offer: two tabs, **Recent** (the connected exchange and the newest
  executions) and **Examples**, over the way to a new request and to all
  executions. Recent shows first, Examples when nothing is recorded and the
  pipeline has examples.

  The tabs switch in the browser (`select_tab/2`), with no event and no
  state in the hosts: LiveView keeps what a `JS` command set on an element
  across patches, so a re-render leaves the chosen tab. Both panels are in
  the DOM, the other one `hidden`.
  """
  def list(assigns) do
    assigns =
      assigns
      |> assign(:shown, first_tab(assigns.picker))
      |> assign(
        :recent_count,
        length(assigns.picker.rows) + if(assigns.picker.connected, do: 1, else: 0)
      )
      |> assign(
        :example_count,
        length(assigns.picker.examples) + assigns.picker.more_examples
      )

    ~H"""
    <div id={"#{@id}-list"} class="border-t border-gray-200 dark:border-gray-700">
      <div
        id={"#{@id}-tabs"}
        role="tablist"
        aria-label="Requests to send"
        class="flex items-center gap-x-0.5 border-b border-gray-200 dark:border-gray-700 px-1"
      >
        <button
          :for={
            {tab, label, count} <- [
              {:recent, "Recent", @recent_count},
              {:examples, "Examples", @example_count}
            ]
          }
          type="button"
          id={"#{@id}-tab-#{tab}"}
          role="tab"
          aria-selected={to_string(@shown == tab)}
          aria-controls={panel_id(@id, tab)}
          phx-click={select_tab(@id, tab)}
          class={[
            "alternera-tab alternera-tab-sm -mb-px px-3 py-1.5",
            @shown == tab && "alternera-tab-active"
          ]}
        >
          {counted(label, count)}
        </button>
      </div>
      <div
        id={"#{@id}-recent"}
        role="tabpanel"
        aria-labelledby={"#{@id}-tab-recent"}
        class={[
          "divide-y divide-gray-200 dark:divide-gray-700",
          @shown != :recent && "hidden"
        ]}
      >
        <p
          :if={@picker.error}
          id={"#{@id}-error"}
          class="px-3 py-2 text-xs text-red-600 dark:text-red-400"
        >
          {@picker.error}
        </p>
        <p
          :if={is_nil(@picker.error) and is_nil(@picker.connected) and @picker.rows == []}
          id={"#{@id}-empty"}
          class="px-3 py-2 text-xs text-gray-500 dark:text-gray-300"
        >
          No recorded requests yet.
        </p>
        <button
          :if={@picker.connected}
          type="button"
          id={"#{@id}-connected"}
          phx-click="replay_picker_pick"
          phx-target={@target}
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
          id={"#{@id}-row-#{row.id}"}
          phx-click="replay_picker_pick"
          phx-target={@target}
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
      </div>
      <div
        id={"#{@id}-examples"}
        role="tabpanel"
        aria-labelledby={"#{@id}-tab-examples"}
        class={["max-h-72 overflow-y-auto py-1", @shown != :examples && "hidden"]}
      >
        <p
          :if={@picker.examples == []}
          id={"#{@id}-examples-empty"}
          class="px-3 py-1 text-xs text-gray-500 dark:text-gray-300"
        >
          This pipeline has no examples.
        </p>
        <button
          :for={example <- @picker.examples}
          type="button"
          id={"#{@id}-example-#{example.id}"}
          phx-click="replay_picker_example"
          phx-target={@target}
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
          id={"#{@id}-examples-more"}
          navigate={
            ~p"/pipelines?#{[pipelines_tab: "apis", api_definition: hd(@picker.examples).definition_id]}"
          }
          class="block px-3 py-1 text-xs text-blue-600 dark:text-blue-400 hover:underline"
        >
          {@picker.more_examples} more in the API view
        </.link>
      </div>
      <div class={[
        "flex items-center justify-between gap-2 px-3 py-2",
        "border-t border-gray-200 dark:border-gray-700"
      ]}>
        <.alternera_button
          id={"#{@id}-new"}
          size="xs"
          variant="secondary"
          phx-click="replay_picker_new"
          phx-target={@target}
        >
          New request
        </.alternera_button>
        <.link
          id={"#{@id}-all"}
          navigate={FlowComponents.flow_path(@picker.pipeline.id, nil, executions(@picker))}
          data-workbench-open={
            FlowComponents.workbench_key(@picker.pipeline.id, nil, executions(@picker))
          }
          class="text-xs text-blue-600 dark:text-blue-400 hover:underline"
        >
          All executions
        </.link>
      </div>
    </div>
    """
  end

  defp executions(%{pipeline: %{request_draft: %{id: id}}}),
    do: [tab: :executions, request_draft: id]

  defp executions(_picker), do: [tab: :executions]

  @doc """
  The tab the chooser opens on: `:examples` when nothing is recorded (no
  connected exchange, no rows, no failed read to say) and there are
  examples, else `:recent`.
  """
  @spec first_tab(t()) :: :recent | :examples
  def first_tab(%{connected: nil, rows: [], error: nil, examples: [_ | _]}), do: :examples
  def first_tab(_picker), do: :recent

  # Shows `tab`'s panel and marks its tab, in the chooser `id` alone: two
  # choosers can be on a page (a Workbench flow tab over the list).
  defp select_tab(id, tab) do
    other = if tab == :recent, do: :examples, else: :recent

    JS.remove_class("hidden", to: "##{panel_id(id, tab)}")
    |> JS.add_class("hidden", to: "##{panel_id(id, other)}")
    |> JS.add_class("alternera-tab-active", to: "##{id}-tab-#{tab}")
    |> JS.remove_class("alternera-tab-active", to: "##{id}-tab-#{other}")
    |> JS.set_attribute({"aria-selected", "true"}, to: "##{id}-tab-#{tab}")
    |> JS.set_attribute({"aria-selected", "false"}, to: "##{id}-tab-#{other}")
  end

  defp panel_id(id, tab), do: "#{id}-#{tab}"

  defp counted(label, 0), do: label
  defp counted(label, count), do: "#{label} #{count}"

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
