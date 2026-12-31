defmodule AlterneraWeb.Components.HttpExchangeComponents do
  @moduledoc """
  Shared components for displaying HTTP exchanges (requests and responses).
  Used by both ProxyMonitorLive and SearchLive to maintain consistency.
  """
  use Phoenix.Component
  import AlterneraWeb.Search.RowOpen, only: [row_open: 1]
  import AlterneraWeb.Components.ItemLink, only: [item_link: 1]
  import AlterneraWeb.Components.Duration, only: [format_us: 1, format_us: 2]
  import AlterneraWeb.Components.OutsideMark, only: [outside_mark: 1]
  use Gettext, backend: AlterneraWeb.Gettext
  use AlterneraWeb, :verified_routes

  require Ash.Query
  require Logger

  alias Alternera.DataMasker
  alias Alternera.Partition.UUIDv7
  alias Alternera.Pipelines.DeletedNames
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Revisions
  alias Alternera.Proxy.CorrelationHeader
  alias Alternera.Proxy.ExchangeMetadata
  alias Alternera.Proxy.SiteCache
  alias Alternera.Proxy.Streaming.Termination
  alias Alternera.Proxy.TraceContext
  alias Alternera.Proxy.TrafficQuery
  alias Alternera.RecordCache
  alias Alternera.Settings
  alias Alternera.Settings.Defaults
  alias Alternera.SystemActor
  alias Alternera.Testing.AssertionHelpers
  alias Alternera.Testing.Test
  alias Alternera.Testing.TestDisplayMasking
  alias Alternera.Testing.TestExecution
  alias Alternera.Testing.TestFromExchange
  alias AlterneraWeb.Components.BlockedAddressNote
  alias AlterneraWeb.Components.DiffComponents
  alias AlterneraWeb.Components.EnvironmentTag
  alias AlterneraWeb.Components.ExchangeChanges
  alias AlterneraWeb.Components.MaskedValue
  alias AlterneraWeb.Components.OutsideMark
  alias AlterneraWeb.Components.RecordedClientFields
  alias AlterneraWeb.Components.TestExecutionComponents
  alias AlterneraWeb.PipelinesLive.FlowComponents
  alias AlterneraWeb.ProxyMonitor.Shared.FormatHelpers
  alias AlterneraWeb.Workbench.FlowCompareItem
  alias AlterneraWeb.Workbench.ReplayItem
  alias Phoenix.HTML.Safe
  alias Phoenix.LiveView.JS
  import AlterneraWeb.Components.Icon, only: [icon: 1]
  import AlterneraWeb.Components.Disclosure, only: [disclosure_chevron: 1]
  import AlterneraWeb.Components.Badge, only: [badge: 1]
  import AlterneraWeb.Components.CopyButton, only: [copy_button: 1]
  import AlterneraWeb.Components.ActionsMenu, only: [actions_menu: 1]
  # Import details view components
  import AlterneraWeb.Components.AlterneraDetailsView
  # Import expandable table component
  import AlterneraWeb.Components.AlterneraExpandableTable
  import AlterneraWeb.Components.RewrittenBodyComponents, only: [exchange_body_versions: 1]

  # Collapsible field groups in expanded exchange details, as rendered by the
  # details_subsection calls in http_exchange_details/1. The colocated <style>
  # block in http_exchange_details/1 below enumerates the same names and must
  # be kept in sync by hand (see `HttpExchangeDetailsGroups`).
  @details_groups AlterneraWeb.Components.HttpExchangeDetailsGroups.all()

  # What an exchange's `pipeline_evaluation_time_us` covers, for the table
  # badge's tooltip and the expanded row's title. `Pipelines.Evaluator`
  # measures it around the request-head pass only; body and response-side steps
  # run later and carry their own `time_us` in the pipeline executions.
  @pipeline_head_time_explanation "Request-head pipeline time: host check, pipeline lookup, " <>
                                    "matching and the request-head steps. Body steps and " <>
                                    "response steps are not included; their times are in " <>
                                    "the pipeline executions (All steps)."

  # What each piece of an exchange's `pipeline_time` metadata covers
  # (`ExchangeMetadata`), for the expanded row's title.
  @pipeline_time_explanation "Where the pipelines' time went. Matching: host check, " <>
                               "pipeline lookup, matching and the cascade's bookkeeping. " <>
                               "Request: the steps on the request head and the request " <>
                               "body phase. Response: the response head and body phases. " <>
                               "A held body's phase counts whole, decoding and encoding " <>
                               "included; each step's own time is in the pipeline " <>
                               "executions. Waiting for a held body is in none of them. " <>
                               "Outbound: the part of request and response the steps " <>
                               "spent waiting on calls outside the proxy (Request " <>
                               "steps), the called services' time. Reductions: the " <>
                               "work every pipeline's steps did (the BEAM's work " <>
                               "counter, a Script's sandbox included), which does not " <>
                               "move with the machine's load; each step's own count is " <>
                               "in the pipeline executions."

  # A member opened in the trace modal shows its Request Summary only; the
  # operator opens the rest group by group.
  @trace_collapsed_groups @details_groups -- ["request"]

  @doc """
  Actions dropdown menu for HTTP exchanges.
  Shows available actions based on context (recording mode, response availability).
  """
  attr :exchange, :map, required: true
  attr :show_ignore_buttons, :boolean, default: false
  attr :show_extract_cert_button, :boolean, default: false
  attr :show_file_storage_buttons, :boolean, default: false
  attr :recording_mode, :atom, default: :record_all
  attr :id_prefix, :string, default: "actions"

  attr :show_replay, :boolean,
    default: true,
    doc: "Offer Replay, which opens the page's replay modal; off inside another modal"

  attr :probes_enabled, :boolean, default: false

  attr :can_create_test, :boolean,
    default: false,
    doc:
      "Whether the viewer may create tests (AlterneraWeb.TestWriteAccess); the Replay, Create Mock, Create Spy, Save as pipeline test and Create Probe items render only when true"

  attr :can_create_pipeline, :boolean,
    default: false,
    doc:
      "Whether the viewer may write pipelines (AlterneraWeb.PipelineWriteAccess); the Create Pipeline and Save as example items render only when true"

  attr :target, :any,
    default: nil,
    doc: "Target for phx-click events (e.g., @myself for LiveComponent)"

  # The URL goes into attributes here without its query string (`display_url/1`,
  # as the visible text): a masked query-param value would otherwise reach the
  # browser in every row's markup. The host and domain events only ever read
  # the host out of the URL (`Settings.extract_host_from_input/1`), and the
  # palette scope is a label.
  def actions_dropdown(assigns) do
    {host, domain} = passthrough_targets(assigns)

    assigns =
      assigns
      |> assign(:passthrough_host, host)
      |> assign(:passthrough_domain, domain)

    ~H"""
    <.actions_menu
      id={"actions_dropdown_#{@id_prefix}_#{@exchange.id}"}
      palette_scope={display_url(@exchange.url)}
      width="w-80"
      fixed
    >
      <%!-- The create items carry no id of their own: this renders inside
              stream rows, where every dynamic is sent again per row. They are
              addressed through the dropdown's id and their phx-click. --%>
      <:group>
        <.item_link
          :if={@show_replay && @can_create_test && replayable_exchange?(@exchange)}
          item={ReplayItem.key_for(%{exchange_id: @exchange.id})}
          class="alternera-menu-item"
        >
          <.icon
            name="hero-arrow-path-rounded-square"
            class="w-4 h-4 mr-2 text-blue-600 dark:text-blue-400"
          />
          <span>Replay</span>
        </.item_link>

        <%!-- A 1xx (a WebSocket handshake's 101) is no answer a mock can
                serve (`TestFromExchange.mockable_status?/1`). --%>
        <button
          :if={@can_create_test && TestFromExchange.mockable_status?(@exchange)}
          type="button"
          phx-click="create_mock"
          phx-value-request_id={@exchange.id}
          phx-target={@target}
          class="alternera-menu-item"
        >
          <.icon name="hero-beaker" class="w-4 h-4 mr-2 text-green-600 dark:text-green-400" />
          <span>Create Mock</span>
        </button>

        <button
          :if={@can_create_test && Map.get(@exchange, :status_code)}
          type="button"
          phx-click="create_assertion"
          phx-value-request_id={@exchange.id}
          phx-target={@target}
          class="alternera-menu-item"
        >
          <.icon
            name="hero-clipboard-document-check"
            class="w-4 h-4 mr-2 text-blue-600 dark:text-blue-400"
          />
          <span>Create Spy</span>
        </button>

        <%!-- A pipeline test belongs to a pipeline the exchange executed
                (spec 067 FR-012): none applied, nothing to test. --%>
        <button
          :if={@can_create_test && Map.get(@exchange, :applied_pipeline_ids) not in [nil, []]}
          type="button"
          phx-click="create_pipeline_test"
          phx-value-request_id={@exchange.id}
          phx-target={@target}
          class="alternera-menu-item"
        >
          <.icon
            name="hero-check-badge"
            class="w-4 h-4 mr-2 text-purple-600 dark:text-purple-400"
          />
          <span>Save as pipeline test</span>
        </button>

        <button
          :if={@can_create_test && @probes_enabled && Map.get(@exchange, :status_code)}
          type="button"
          phx-click="create_probe"
          phx-value-request_id={@exchange.id}
          phx-target={@target}
          class="alternera-menu-item"
        >
          <.icon name="hero-play" class="w-4 h-4 mr-2 text-orange-600 dark:text-orange-400" />
          <span>Create Probe</span>
        </button>

        <%!-- A pipeline acts on the request, so an exchange without a
                response is as good a source as a completed one. --%>
        <button
          :if={@can_create_pipeline && Map.get(@exchange, :url)}
          type="button"
          phx-click="create_pipeline"
          phx-value-request_id={@exchange.id}
          phx-target={@target}
          class="alternera-menu-item"
        >
          <.icon name="hero-share" class="w-4 h-4 mr-2 text-purple-600 dark:text-purple-400" />
          <span>Create Pipeline</span>
        </button>

        <%!-- An example of the API definition operation the request is
                for, opened as a Workbench tab (`SaveAsExample`). --%>
        <button
          :if={@can_create_pipeline && Map.get(@exchange, :url)}
          type="button"
          phx-click="save_as_example"
          phx-value-request_id={@exchange.id}
          phx-target={@target}
          class="alternera-menu-item"
        >
          <.icon name="hero-bookmark" class="w-4 h-4 mr-2 text-purple-600 dark:text-purple-400" />
          <span>Save as example</span>
        </button>

        <%!-- What a pipeline would have done with this request, its backend
                calls answered from the recording (`Workbench.FlowCompareItem`). --%>
        <.item_link
          :if={@can_create_pipeline && FlowCompareItem.offered?(@exchange)}
          item={"flow-compare:#{@exchange.id}"}
          class="alternera-menu-item"
        >
          <.icon name="hero-scale" class="w-4 h-4 mr-2 text-purple-600 dark:text-purple-400" />
          <span>Compare with a pipeline</span>
        </.item_link>
      </:group>

      <%!-- Both modes name the item after what it does to the host,
              passthrough, and show the entry it acts on: "host" and
              "domain" alone left the operator guessing which was which. --%>
      <:group :if={@show_ignore_buttons && @recording_mode == :record_all && @passthrough_host}>
        <button
          type="button"
          phx-click="add_host_to_ignore"
          phx-value-url={display_url(@exchange.url)}
          phx-target={@target}
          class="alternera-menu-item"
          data-confirm={"Pass #{@passthrough_host} through? Its requests will be tunnelled without interception or recording. Other hosts of the same domain are not affected. The entry goes to Passthrough Hosts in the tenant settings."}
        >
          <.icon
            name="hero-eye-slash"
            class="w-4 h-4 mr-2 shrink-0 text-indigo-600 dark:text-indigo-400"
          />
          <span class="min-w-0 break-all">
            Passthrough <span class="font-mono text-xs">{@passthrough_host}</span>
          </span>
        </button>

        <button
          :if={@passthrough_domain}
          type="button"
          phx-click="ignore_domain"
          phx-value-url={display_url(@exchange.url)}
          phx-target={@target}
          class="alternera-menu-item"
          data-confirm={"Pass #{@passthrough_domain} and every host below it through? Their requests will be tunnelled without interception or recording. Passthrough Hosts in the tenant settings gains #{@passthrough_domain} and *.#{@passthrough_domain}."}
        >
          <.icon
            name="hero-globe-alt"
            class="w-4 h-4 mr-2 shrink-0 text-purple-600 dark:text-purple-400"
          />
          <span class="min-w-0 break-all">
            Passthrough <span class="font-mono text-xs">*.{@passthrough_domain}</span>
            <span class="block text-xs text-gray-500 dark:text-gray-400">
              and {@passthrough_domain} itself
            </span>
          </span>
        </button>
      </:group>

      <:group :if={@show_ignore_buttons && @recording_mode == :record_selected && @passthrough_host}>
        <button
          type="button"
          phx-click="stop_recording_host"
          phx-value-url={display_url(@exchange.url)}
          phx-target={@target}
          class="alternera-menu-item"
          data-confirm={"Pass #{@passthrough_host} through? Every Recorded Hosts entry that matches it is removed, a *.domain entry above it included, so its requests will be tunnelled without recording."}
        >
          <.icon name="hero-stop" class="w-4 h-4 mr-2 shrink-0 text-red-600 dark:text-red-400" />
          <span class="min-w-0 break-all">
            Passthrough <span class="font-mono text-xs">{@passthrough_host}</span>
          </span>
        </button>

        <button
          :if={@passthrough_domain}
          type="button"
          phx-click="stop_recording_domain"
          phx-value-url={display_url(@exchange.url)}
          phx-target={@target}
          class="alternera-menu-item"
          data-confirm={"Pass #{@passthrough_domain} and every host below it through? Its Recorded Hosts entries are removed (#{@passthrough_domain}, *.#{@passthrough_domain} and hosts below it), so their requests will be tunnelled without recording."}
        >
          <.icon
            name="hero-stop-circle"
            class="w-4 h-4 mr-2 shrink-0 text-red-600 dark:text-red-400"
          />
          <span class="min-w-0 break-all">
            Passthrough <span class="font-mono text-xs">*.{@passthrough_domain}</span>
            <span class="block text-xs text-gray-500 dark:text-gray-400">
              and {@passthrough_domain} itself
            </span>
          </span>
        </button>
      </:group>

      <%!-- Named after the entries they write, as the passthrough items
              are: "(Host)" and "(Domain)" did not say which host. --%>
      <:group :if={@show_file_storage_buttons && @passthrough_host}>
        <button
          type="button"
          phx-click="add_host_to_file_storage"
          phx-value-url={display_url(@exchange.url)}
          phx-target={@target}
          class="alternera-menu-item"
          data-confirm={"Store large payloads from #{@passthrough_host} in files? Bodies over the size limit from this host only will be saved to files instead of being truncated."}
        >
          <.icon
            name="hero-document-arrow-down"
            class="w-4 h-4 mr-2 shrink-0 text-teal-600 dark:text-teal-400"
          />
          <span class="min-w-0 break-all">
            Store large payloads <span class="font-mono text-xs">{@passthrough_host}</span>
          </span>
        </button>

        <button
          :if={@passthrough_domain}
          type="button"
          phx-click="add_domain_to_file_storage"
          phx-value-url={display_url(@exchange.url)}
          phx-target={@target}
          class="alternera-menu-item"
          data-confirm={"Store large payloads from #{@passthrough_domain} and every host below it in files? Bodies over the size limit will be saved to files instead of being truncated. The file-storage domains gain #{@passthrough_domain} and *.#{@passthrough_domain}."}
        >
          <.icon
            name="hero-document-arrow-down"
            class="w-4 h-4 mr-2 shrink-0 text-cyan-600 dark:text-cyan-400"
          />
          <span class="min-w-0 break-all">
            Store large payloads <span class="font-mono text-xs">*.{@passthrough_domain}</span>
            <span class="block text-xs text-gray-500 dark:text-gray-400">
              and {@passthrough_domain} itself
            </span>
          </span>
        </button>
      </:group>

      <%!-- This group once also offered "Skip SSL for Host"/"Skip SSL for Domain".
        They are gone: skipping TLS verification from an exchange that *succeeded*
        has nothing to remediate, and the SSL errors tab already offers per-host
        skip where a verification actually failed. --%>
      <:group :if={@show_extract_cert_button}>
        <button
          type="button"
          phx-click="extract_cert_from_exchange"
          phx-value-exchange_id={@exchange.id}
          phx-target={@target}
          class="alternera-menu-item"
        >
          <.icon name="hero-shield-check" class="w-4 h-4 mr-2 text-green-600 dark:text-green-400" />
          <span>Extract cert from host</span>
        </button>
      </:group>
    </.actions_menu>
    """
  end

  # The host and the domain the passthrough and file-storage items name,
  # computed as the host-list writers compute them, so the label shows the
  # entry the click writes. The domain items are dropped when they would
  # write nothing beyond the host items (an IP address is its own domain and
  # has no `*.` twin).
  defp passthrough_targets(%{exchange: exchange} = assigns)
       when assigns.show_ignore_buttons or assigns.show_file_storage_buttons do
    host = Settings.extract_host_from_input(display_url(Map.get(exchange, :url)))
    domain = host && Settings.domain_of_host(host)

    if domain && Settings.domain_entries(domain) != [host],
      do: {host, domain},
      else: {host, nil}
  end

  defp passthrough_targets(_assigns), do: {nil, nil}

  @doc """
  Whether Replay is offered for `exchange`: only for HTTP-family exchanges
  (HTTP/1.x and HTTP/2, over http or https). WebSocket upgrades (status
  101) and CONNECT tunnels carry no replayable request/response shape.
  """
  def replayable_exchange?(exchange) do
    method = exchange |> Map.get(:method) |> to_string() |> String.upcase()
    status = Map.get(exchange, :status_code)

    method != "CONNECT" and status != 101
  end

  @doc """
  Renders a table of proxy requests and responses with expandable rows.

  ## Attributes
  - `stream` - The request/response pairs stream
  - `timezone` - Timezone for timestamp formatting
  - `displayed_count` - Number of items displayed
  - `show_ignore_buttons` - Whether to show ignore buttons (monitor only)
  - `id` - Optional table ID
  """
  attr :open_rows?, :boolean,
    default: false,
    doc: "a button per row that opens the exchange as a tab"

  attr :dom_prefix, :string,
    default: "",
    doc: "goes before every DOM id, for a second one on the page"

  attr :stream, :any, required: true
  attr :timezone, :string, default: "UTC"
  attr :displayed_count, :integer, default: 0
  attr :show_ignore_buttons, :boolean, default: false
  attr :show_extract_cert_button, :boolean, default: false
  attr :show_file_storage_buttons, :boolean, default: false
  attr :recording_mode, :atom, default: :record_all
  attr :id, :string, default: "http-exchanges-stream"
  attr :masking_enabled, :boolean, default: true
  attr :mask_headers, :list, default: []
  attr :mask_query_params, :list, default: []

  attr :peek, :map,
    default: nil,
    doc: """
    `t:AlterneraWeb.Components.MaskedValue.peek/0` for a viewer who may
    look at masked values; nil renders no peek button.
    """

  attr :tenant_id, :string, default: nil
  attr :show_test_details, :boolean, default: true
  attr :show_filter_buttons, :boolean, default: true
  attr :return_to, :string, default: nil
  attr :probes_enabled, :boolean, default: false
  attr :can_create_test, :boolean, default: false
  attr :can_create_pipeline, :boolean, default: false

  attr :operator, :boolean,
    default: false,
    doc:
      "The viewer runs the installation (`BlockedAddressNote.operator?/1`): a refused address's note shows the allowlist"

  attr :call_links, :boolean,
    default: false,
    doc:
      "Show the linked-calls links and the trace panel in expanded rows (`called_by_pipeline/1`, `exchange_calls_line/1`, `exchange_trace_panel/1`); the target must handle `show_parent_exchange`."

  attr :sort_field, :atom, default: :id
  attr :sort_direction, :atom, default: :desc
  attr :sort_event, :string, default: nil
  attr :sort_restricted, :boolean, default: false
  attr :unrestricted_sort_fields, :list, default: [:id]

  attr :target, :any,
    default: nil,
    doc: "Target for action events (e.g., @myself for LiveComponent)"

  attr :group_toggle_event, :string, default: nil
  attr :group_toggle_target, :any, default: nil

  attr :expanded_rows, :any,
    default: nil,
    doc: "MapSet of expanded row IDs (if nil, falls back to Map.get(exchange, :expanded))"

  attr :empty_message, :string, default: "No HTTP exchanges found"

  attr :table_layout, :string,
    default: nil,
    doc: "`alternera_expandable_table/1`'s `layout`: the Search page's table layout, as JSON"

  attr :column_widths_event, :string,
    default: nil,
    doc: "`alternera_expandable_table/1`'s `widths_event`"

  attr :extra_columns, :list,
    default: [],
    doc:
      "The Search page's extra columns (`AlterneraWeb.Search.ExtraColumns`), hidden until a table layout shows them"

  def http_exchange_table(assigns) do
    ~H"""
    <.alternera_expandable_table
      id={@dom_prefix <> @id}
      rows={@stream}
      row_id={&get_row_id_for_expand/1}
      empty_message={@empty_message}
      timezone={@timezone}
      sort_field={@sort_field}
      sort_direction={@sort_direction}
      sort_event={@sort_event}
      sort_target={@target}
      sort_restricted={@sort_restricted}
      unrestricted_sort_fields={@unrestricted_sort_fields}
      expanded_ids={@expanded_rows}
      expand_event="toggle_expand"
      expand_target={@target}
      layout={@table_layout}
      widths_event={@column_widths_event}
    >
      <:col
        label="Timestamp"
        class="hidden sm:block w-60"
        type="datetime"
        field={:requested_at}
        sortable
      >
      </:col>
      <:col :let={exchange} label="URL" class="flex-[4] min-w-0" field={:url} sortable>
        <div class="truncate font-mono">
          <%!-- Query string stripped: it is shown (masked) in Query Parameters. --%>
          <%!-- The tooltip is filled in from the element's own text on first
                hover (see the title-from-text listener in app.js). Rendering
                it as a `title` attribute sent the full URL a second time on
                every row the stream inserted, for a tooltip most rows never
                show. --%>
          <span class="cursor-help" data-title-from-text>
            {display_url(exchange.url)}
          </span>
        </div>
      </:col>
      <:col :let={exchange} label="Method" class="hidden md:block w-28" field={:method} sortable>
        <.method_badge method={exchange.method} />
      </:col>
      <:col :let={exchange} label="Status" class="w-[8rem]" field={:status_code} sortable>
        <%!-- Feature 038: the pulsing Pending badge is ONLY for an in-flight
              row (no status AND no termination yet). An aborted row that never
              got a status line is finished — it gets a still amber "No
              response" chip; an aborted row WITH a status keeps its real
              status but the badge turns amber, with the outcome in its title.
              The words live in the expanded row's Termination block. --%>
        <div class="flex flex-wrap items-center gap-1">
          <.status_badge
            :if={exchange.status_code}
            status_code={exchange.status_code}
            outcome={Map.get(exchange, :termination)}
            id={if !completed?(exchange), do: "#{@dom_prefix}status-aborted-#{exchange.id}"}
          />
          <span
            :if={!exchange.status_code && is_nil(Map.get(exchange, :termination))}
            id={"#{@dom_prefix}status-pending-#{exchange.id}"}
            class="alternera-pill alternera-pill-round alternera-pill-yellow animate-pulse"
          >
            Pending
          </span>
          <span
            :if={!exchange.status_code && !completed?(exchange)}
            id={"#{@dom_prefix}status-no-response-#{exchange.id}"}
            title={termination_label(Map.get(exchange, :termination))}
            class="alternera-pill alternera-pill-round alternera-pill-yellow"
          >
            No response
          </span>
        </div>
      </:col>
      <%!-- Only meaningful once the reverse-proxy ingress can run: with the
            installation flag off, every exchange is outbound and this column
            would repeat "OUT" on every row forever. --%>
      <:col
        :let={exchange}
        :if={SiteCache.installation_enabled?()}
        label="Dir"
        class="hidden 2xl:flex w-16"
      >
        <.direction_badge direction={Map.get(exchange, :direction, :forward)} />
      </:col>
      <:col :let={exchange} label="Protocol" class="hidden 2xl:flex w-60">
        <div class="flex items-center gap-1">
          <.protocol_badge protocol={Map.get(exchange, :client_protocol, "HTTP/1.1")} />
          <span
            :if={Map.get(exchange, :upstream_protocol)}
            class="text-xs text-gray-600 dark:text-gray-300"
          >
            →
          </span>
          <.protocol_badge
            :if={Map.get(exchange, :upstream_protocol)}
            protocol={Map.get(exchange, :upstream_protocol)}
          />
        </div>
      </:col>
      <:col
        :let={exchange}
        label="Time"
        class="hidden sm:block w-[6.5rem]"
        field={:response_time_us}
        sortable
      >
        <%!-- Feature 038: an aborted exchange's elapsed time is when it was
              torn down, not how long the upstream took — muted, and titled
              so nobody reads it as a latency sample. --%>
        <span
          :if={Map.has_key?(exchange, :response_time_us) && exchange.response_time_us}
          class={!completed?(exchange) && "text-gray-500 dark:text-gray-400"}
          title={
            !completed?(exchange) &&
              "Not a latency sample — #{termination_label(Map.get(exchange, :termination))}"
          }
        >
          {format_us(exchange.response_time_us)}
        </span>
        <span
          :if={!Map.has_key?(exchange, :response_time_us) && !exchange.status_code}
          id={"#{@dom_prefix}pending-timer-#{exchange.id}"}
          phx-hook="PendingTimer"
          data-requested-at={exchange.requested_at && DateTime.to_iso8601(exchange.requested_at)}
          class="font-mono text-xs text-yellow-600 dark:text-yellow-400 italic"
        >
          ~0s
        </span>
        <span :if={!Map.get(exchange, :response_time_us) && exchange.status_code}>
          -
        </span>
      </:col>
      <:col :let={exchange} label="Size" class="hidden xl:block w-36">
        <.body_sizes exchange={exchange} />
      </:col>
      <:col
        :let={exchange}
        label="Pipelines"
        class="max-xl:hidden flex flex-col items-start justify-center xl:py-1 gap-px w-32"
        field={:pipeline_time_us}
        sortable
      >
        <%!-- Full size for up to two items; with the timing badge and two
              pills all three go compact, to stay within the row.
              Hidden with max-xl: rather than hidden + xl:flex, so a Search
              table layout that shows the column on a narrower window (by
              forcing display: flex) keeps it a column. --%>
        <.pipelines_applied_badge
          dom_prefix={@dom_prefix}
          compact={pipelines_cell_compact?(exchange)}
          pipelines_applied={Map.get(exchange, :pipelines_applied, false)}
          pipeline_mode={Map.get(exchange, :pipeline_evaluation_mode)}
          pipeline_time={Map.get(exchange, :pipeline_evaluation_time_us)}
          pipeline_time_pieces={pipeline_time_pieces(exchange)}
          compiled_pipelines_version={Map.get(exchange, :compiled_pipelines_version)}
          exchange_id={Map.get(exchange, :id)}
          target={@target}
        />
        <.upstream_badge
          :if={pipeline_outcome_pills?(exchange)}
          upstream={Map.get(exchange, :upstream)}
          on_error={Map.get(exchange, :on_error)}
          exchange_id={Map.get(exchange, :id)}
          compact={pipelines_cell_compact?(exchange)}
        />
        <.draft_pill
          dom_prefix={@dom_prefix}
          draft={ExchangeMetadata.get(Map.get(exchange, :metadata), :draft)}
          exchange_id={Map.get(exchange, :id)}
        />
        <.simulated_pill
          dom_prefix={@dom_prefix}
          simulation={ExchangeMetadata.get(Map.get(exchange, :metadata), :simulation)}
          run_id={Map.get(exchange, :simulation_run_id)}
          exchange_id={Map.get(exchange, :id)}
        />
      </:col>
      <:col :let={exchange} label="Test" class="hidden xl:flex w-24">
        <.test_executed_badge
          test_executed={Map.get(exchange, :test_executed, false)}
          test_id={Map.get(exchange, :executed_test_id)}
          test_execution_id={Map.get(exchange, :test_execution_id)}
          exchange_id={Map.get(exchange, :id)}
          tenant_id={@tenant_id}
          test_assertion_failed={Map.get(exchange, :test_assertion_failed, false)}
          test_kind={ExchangeMetadata.get(Map.get(exchange, :metadata), :test_kind)}
          show_details={Map.get(assigns, :show_test_details, true)}
          return_to={@return_to}
        />
      </:col>
      <:col
        :let={row}
        :for={extra <- @extra_columns}
        label={extra.label}
        class={extra.class}
        field={extra.field}
        sortable={extra.sortable}
      >
        <AlterneraWeb.Search.ExtraColumns.cell column={extra} row={row} timezone={@timezone} />
      </:col>
      <:row_action :let={exchange} :if={@open_rows?} wide>
        <.row_open
          item={"exchange:#{exchange.id}"}
          what={"#{exchange.method} #{display_url(exchange.url || "")}"}
        />
      </:row_action>
      <:expanded :let={exchange}>
        <.http_exchange_details
          dom_id_prefix={@dom_prefix}
          exchange={exchange}
          timezone={@timezone}
          show_ignore_buttons={@show_ignore_buttons}
          show_extract_cert_button={@show_extract_cert_button}
          show_file_storage_buttons={@show_file_storage_buttons}
          show_filter_buttons={@show_filter_buttons}
          masking_enabled={@masking_enabled}
          mask_headers={@mask_headers}
          mask_query_params={@mask_query_params}
          peek={@peek}
          tenant_id={@tenant_id}
          return_to={@return_to}
          probes_enabled={@probes_enabled}
          can_create_test={@can_create_test}
          can_create_pipeline={@can_create_pipeline}
          operator={@operator}
          call_links={@call_links}
          target={@target}
          group_toggle_event={@group_toggle_event}
          group_toggle_target={@group_toggle_target}
        />
      </:expanded>
    </.alternera_expandable_table>
    """
  end

  @doc """
  Renders the detailed view of an HTTP exchange (request/response pair).
  """
  attr :exchange, :map, required: true
  attr :timezone, :string, default: "UTC"
  attr :show_ignore_buttons, :boolean, default: false
  attr :show_extract_cert_button, :boolean, default: false
  attr :show_file_storage_buttons, :boolean, default: false
  attr :recording_mode, :atom, default: :record_all
  attr :masking_enabled, :boolean, default: true
  attr :mask_headers, :list, default: []
  attr :mask_query_params, :list, default: []

  attr :peek, :map,
    default: nil,
    doc: """
    `t:AlterneraWeb.Components.MaskedValue.peek/0` for a viewer who may
    look at masked values; nil renders no peek button.
    """

  attr :tenant_id, :string, default: nil
  attr :return_to, :string, default: nil
  attr :show_filter_buttons, :boolean, default: true
  attr :probes_enabled, :boolean, default: false
  attr :can_create_test, :boolean, default: false
  attr :can_create_pipeline, :boolean, default: false

  attr :operator, :boolean,
    default: false,
    doc:
      "The viewer runs the installation (`BlockedAddressNote.operator?/1`): a refused address's note shows the allowlist"

  attr :call_links, :boolean,
    default: false,
    doc:
      "Render `called_by_pipeline/1` and `exchange_calls_line/1`, as `http_exchange_table/1`'s `call_links`"

  attr :target, :any,
    default: nil,
    doc: "Target for action events (e.g., @myself for LiveComponent)"

  attr :group_toggle_event, :string,
    default: nil,
    doc:
      "Server event for group toggles; nil falls back to client-side JS toggling. Server mode requires a [data-collapsed-groups] ancestor outside the stream (see the colocated <style> block in http_exchange_details/1)."

  attr :group_toggle_target, :any, default: nil

  attr :dom_id_prefix, :string,
    default: "",
    doc: """
    Put before every DOM id the details and their parts build from the
    exchange, for a second copy of the same exchange on the page (the
    monitor's trace modal over a table row expanded on that exchange):
    duplicate ids break the hooks (copy buttons, body panes) and the JS
    commands that address them. The default renders the ids as they always
    were.
    """

  attr :collapsed_groups, :list,
    default: [],
    doc: """
    Keys from `details_groups/0` whose group is drawn collapsed, in client
    mode only (`group_toggle_event` nil): each still opens and closes on its
    title. The monitor's trace modal opens a member with only Request
    Summary showing. Server mode follows its `[data-collapsed-groups]`
    ancestor and ignores this.
    """

  attr :page_actions, :boolean,
    default: true,
    doc: """
    Render the controls that act on the page around the details: Replay and
    the Pipelines group's Show and All steps, All steps opening a modal of
    the page's own, and the connection Show links, which switch the monitor
    to its Connections tab. Each applied pipeline's own Show is a plain link
    and stays.
    Off where the details are themselves shown in a modal.
    """

  attr :row_actions, :boolean,
    default: true,
    doc: """
    Render the Response section's Actions menu (create a test or a
    pipeline, replay, ignore, …). Off where the details only show an
    exchange beside something else (the flow view's Request and Response
    ends).
    """

  attr :pipeline_executions_show, :boolean,
    default: false,
    doc: """
    Render the Pipelines group's Show and All steps even with `page_actions` off: in the
    Workbench's trace (`AlterneraWeb.Workbench.TraceItem`) it opens the
    executions as a tab of their own rather than a modal of the page's.
    """

  def http_exchange_details(assigns) do
    # Normalize the exchange data structure
    # It can come in two formats:
    # 1. From LiveView: %{request: %{...}, response: %{...}, exchange: <HttpExchange>}
    # 2. Direct HttpExchange struct with flat fields
    normalized = normalize_exchange_data(assigns.exchange)

    # Check if we have full details loaded
    has_full_details = normalized.has_full_details

    assigns =
      assigns
      |> assign(:has_full_details, has_full_details)
      |> assign(:request, normalized.request)
      |> assign(:response, normalized.response)
      |> assign(:full_exchange, normalized.full_exchange)

    ~H"""
    <style :type={AlterneraWeb.ColocatedCSS} phx-no-format>/* Deliberately NOT in @layer components: these rules must beat the
     * utilities on the elements they hide, and the group names below must
     * stay in step with HttpExchangeDetailsGroups. Macro components forbid
     * interpolation, so the selectors cannot be generated from that list. */
    /* Collapsible detail groups in expanded exchange rows (details_collapsed URL
       param). Visibility is driven by data-collapsed-groups on an ancestor that
       sits OUTSIDE the LiveView stream — stream rows don't re-render on assign
       changes, so classes baked into the row would go stale. The ~= selector
       matches a word in the space-separated group list. */
    [data-collapsed-groups~="request"] [data-details-group-content="request"],
    [data-collapsed-groups~="response"] [data-details-group-content="response"],
    [data-collapsed-groups~="client"] [data-details-group-content="client"],
    [data-collapsed-groups~="transport"] [data-details-group-content="transport"],
    [data-collapsed-groups~="test_execution"] [data-details-group-content="test_execution"],
    [data-collapsed-groups~="req_content"] [data-details-group-content="req_content"],
    [data-collapsed-groups~="timing"] [data-details-group-content="timing"],
    [data-collapsed-groups~="pipelines"] [data-details-group-content="pipelines"],
    [data-collapsed-groups~="called_by"] [data-details-group-content="called_by"],
    [data-collapsed-groups~="resp_content"] [data-details-group-content="resp_content"] {
      display: none;
    }

    [data-collapsed-groups~="request"] [data-details-group-chevron="request"],
    [data-collapsed-groups~="response"] [data-details-group-chevron="response"],
    [data-collapsed-groups~="client"] [data-details-group-chevron="client"],
    [data-collapsed-groups~="transport"] [data-details-group-chevron="transport"],
    [data-collapsed-groups~="test_execution"] [data-details-group-chevron="test_execution"],
    [data-collapsed-groups~="req_content"] [data-details-group-chevron="req_content"],
    [data-collapsed-groups~="timing"] [data-details-group-chevron="timing"],
    [data-collapsed-groups~="pipelines"] [data-details-group-chevron="pipelines"],
    [data-collapsed-groups~="called_by"] [data-details-group-chevron="called_by"],
    [data-collapsed-groups~="resp_content"] [data-details-group-chevron="resp_content"] {
      transform: rotate(-90deg);
    }</style>
    <.details_loading :if={!@has_full_details} />
    <%= if @has_full_details do %>
      <.details_grid>
        <%!-- Request Details --%>
        <.details_section title="Request" id={"#{@dom_id_prefix}req-section-#{@full_exchange.id}"}>
          <.details_subsection
            title="Request Summary"
            id={"#{@dom_id_prefix}req-summary-#{@full_exchange.id}"}
            toggle_event={@group_toggle_event}
            toggle_target={@group_toggle_target}
            group="request"
            collapsed={"request" in @collapsed_groups}
          >
            <.details_field
              label="Exchange ID"
              value={@full_exchange.id}
              id={"#{@dom_id_prefix}copy-exchange-id-#{@full_exchange.id}"}
              copy
              monospace
            />

            <.details_field
              label="URL"
              value={display_url(@request.url)}
              id={"#{@dom_id_prefix}copy-url-#{@request.id}"}
              copy
              monospace
              break_all
              filter_field={if @show_filter_buttons, do: "url"}
              show_filter_buttons={@show_filter_buttons}
            />

            <%!-- Recorded only when a pipeline sent the request elsewhere
                 (`Proxy.ForwardedTarget`); the URL above is the client's. --%>
            <.details_field
              :if={Map.get(@full_exchange, :forwarded_url)}
              label="Forwarded To"
              value={display_url(Map.get(@full_exchange, :forwarded_url))}
              id={"#{@dom_id_prefix}copy-forwarded-url-#{@full_exchange.id}"}
              copy
              monospace
              break_all
            />

            <.details_field
              :if={Map.get(@full_exchange, :forwarded_host)}
              label="Forwarded Host"
              value={Map.get(@full_exchange, :forwarded_host)}
              id={"#{@dom_id_prefix}forwarded-host-#{@full_exchange.id}"}
              monospace
              break_all
            />

            <.details_field
              label="Method"
              value={@request.method}
              filter_field={if @show_filter_buttons, do: "method"}
              show_filter_buttons={@show_filter_buttons}
            >
              <.method_badge method={@request.method} />
            </.details_field>

            <.details_field
              label={"Requested At (#{timezone_abbrev(@timezone)})"}
              value={format_timestamp(@request.requested_at, @timezone)}
              monospace
            />

            <.details_field
              label="Body Size"
              value={
                body_size_value(
                  Map.get(@full_exchange, :request_body_size, 0),
                  Map.get(@full_exchange, :request_is_truncated, false),
                  Map.get(@full_exchange, :request_body_decompressed, false)
                )
              }
            />
          </.details_subsection>

          <.details_subsection
            title="Client"
            id={"#{@dom_id_prefix}req-client-#{@full_exchange.id}"}
            toggle_event={@group_toggle_event}
            toggle_target={@group_toggle_target}
            group="client"
            collapsed={"client" in @collapsed_groups}
          >
            <.details_field
              :if={@request.client_ip}
              label="Client IP"
              value={@request.client_ip}
              filter_field={if @show_filter_buttons, do: "client_ip"}
              show_filter_buttons={@show_filter_buttons}
            />

            <.details_field
              :if={Map.get(@full_exchange, :user_agent)}
              label="User Agent"
              value={Map.get(@full_exchange, :user_agent)}
              break_all
            />

            <.details_field
              :if={
                Map.has_key?(@request, :user) && @request.user &&
                  not match?(%Ash.NotLoaded{}, @request.user)
              }
              label="User"
              value={@request.user.email}
            />

            <.details_field
              :if={Map.get(@full_exchange, :auth_method)}
              label="Auth Method"
              value={Map.get(@full_exchange, :auth_method)}
            />

            <.details_field
              :if={Map.get(@full_exchange, :auth_ip)}
              label="Auth IP"
              value={Map.get(@full_exchange, :auth_ip)}
            />

            <RecordedClientFields.client_fields
              record={@full_exchange}
              id_prefix={"#{@dom_id_prefix}req-client-#{@full_exchange.id}"}
              show_filter_buttons={@show_filter_buttons}
            />

            <%!-- Put on by the detail's loader (`EnvironmentTag.put_environment/2`),
                 only while licensing covers environments. --%>
            <.details_field
              :if={Map.get(@full_exchange, :environment_label)}
              label="Environment"
            >
              <EnvironmentTag.environment_tag
                id={"#{@dom_id_prefix}req-environment-#{@full_exchange.id}"}
                environment={Map.get(@full_exchange, :environment_label)}
                class="text-sm"
              />
            </.details_field>
          </.details_subsection>

          <.details_subsection
            title="Transport"
            id={"#{@dom_id_prefix}req-transport-#{@full_exchange.id}"}
            toggle_event={@group_toggle_event}
            toggle_target={@group_toggle_target}
            group="transport"
            collapsed={"transport" in @collapsed_groups}
          >
            <.protocol_flow exchange={@full_exchange} />

            <.details_field
              :if={Map.get(@full_exchange, :alpn_protocol)}
              label="ALPN Protocol"
              value={
              Map.get(@full_exchange, :alpn_protocol) <>
                if(Map.get(@full_exchange, :protocol_negotiated, false),
                  do: " (negotiated)",
                  else: ""
                )
            }
              monospace
            />

            <.details_field
              :if={Map.get(@full_exchange, :http2_stream_id)}
              label="HTTP/2 Stream"
              value={
              to_string(Map.get(@full_exchange, :http2_stream_id)) <>
                if(Map.get(@full_exchange, :http2_multiplexed, false),
                  do: " (multiplexed)",
                  else: ""
                )
            }
              monospace
            />

            <div
              :if={SiteCache.installation_enabled?()}
              id={"#{@dom_id_prefix}exchange-direction-#{@full_exchange.id}"}
            >
              <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Direction:</span>
              <div class="mt-1 flex items-center gap-2">
                <.direction_badge direction={Map.get(@full_exchange, :direction, :forward)} />
                <span class="text-xs text-gray-500 dark:text-gray-300">
                  {if normalize_direction(Map.get(@full_exchange, :direction, :forward)) == :reverse,
                    do: "Inbound (reverse proxy)",
                    else: "Outbound (forward proxy)"}
                </span>
              </div>
            </div>

            <%!-- What the upstream did, when no pipeline or mock explains it:
                  it answered, it failed, or the proxy refused before the
                  dial. The rest, and On error, is in the Pipelines group,
                  which names the pipeline and the step. --%>
            <div
              :if={transport_upstream_text(@full_exchange)}
              id={"#{@dom_id_prefix}exchange-upstream-#{@full_exchange.id}"}
            >
              <span class="text-sm font-medium text-gray-700 dark:text-gray-300">
                Upstream:
              </span>
              <div class="mt-1 flex flex-wrap items-center gap-2">
                <.upstream_badge
                  :if={upstream_pill?(Map.get(@full_exchange, :upstream))}
                  upstream={Map.get(@full_exchange, :upstream)}
                />
                <span class="text-xs text-gray-500 dark:text-gray-300">
                  {transport_upstream_text(@full_exchange)}
                </span>
              </div>
            </div>

            <%!-- Feature 038: how the exchange ended. Delivered rows say so
                  too — a NULL termination is a row recorded before outcomes
                  were tracked, which is the same statement. --%>
            <div id={"#{@dom_id_prefix}exchange-termination-#{@full_exchange.id}"}>
              <span class="text-sm font-medium text-gray-700 dark:text-gray-300">
                Termination:
              </span>
              <div class="mt-1 flex flex-wrap items-center gap-2">
                <.termination_chip
                  termination={Map.get(@full_exchange, :termination)}
                  show_completed
                />
                <span
                  :if={termination_detail_text(@full_exchange)}
                  class="text-xs text-gray-500 dark:text-gray-300"
                >
                  {termination_detail_text(@full_exchange)}
                </span>
              </div>
              <p
                :if={Map.get(@full_exchange, :response_delivered_bytes)}
                class="mt-1 text-xs text-gray-500 dark:text-gray-300"
              >
                Response delivered / advertised: {delivered_of_advertised(
                  Map.get(@full_exchange, :response_delivered_bytes),
                  Map.get(@full_exchange, :response_advertised_bytes)
                )}
              </p>
            </div>

            <%!-- An address the SSRF guard refused: which host to allow,
                  and how (the allowlist itself for the operator only). --%>
            <BlockedAddressNote.exchange_note
              exchange={@full_exchange}
              operator={@operator}
              id={"#{@dom_id_prefix}blocked-address-note-#{@full_exchange.id}"}
            />

            <.details_field
              :if={Map.get(@full_exchange, :reverse_site_id)}
              label="Reverse Site ID"
              value={Map.get(@full_exchange, :reverse_site_id)}
              id={"#{@dom_id_prefix}copy-reverse-site-id-#{@full_exchange.id}"}
              copy
              monospace
            />

            <.correlation_id_row
              :if={Map.get(@full_exchange, :correlation_id)}
              exchange={@full_exchange}
              masking_enabled={@masking_enabled}
              mask_headers={@mask_headers}
              dom_id_prefix={@dom_id_prefix}
            />

            <.connection_info
              :if={
                Map.get(@full_exchange, :inbound_connection_id) ||
                  Map.get(@full_exchange, :outbound_connection_id)
              }
              inbound_connection_id={Map.get(@full_exchange, :inbound_connection_id)}
              outbound_connection_id={Map.get(@full_exchange, :outbound_connection_id)}
              show_links={@page_actions}
              target={@target}
            />

            <.exchange_trace_panel
              :if={@call_links && trace_panel?(@full_exchange)}
              dom_prefix={@dom_id_prefix}
              exchange={@full_exchange}
              count={@full_exchange.trace_count}
              target={@target}
            />
          </.details_subsection>

          <.test_execution_details
            test_executed={Map.get(@full_exchange, :test_executed, false)}
            test_id={Map.get(@full_exchange, :executed_test_id)}
            test_execution_id={Map.get(@full_exchange, :test_execution_id)}
            exchange_id={Map.get(@full_exchange, :id)}
            tenant_id={@tenant_id}
            peek={@peek}
            return_to={@return_to}
            dom_id_prefix={@dom_id_prefix}
            toggle_event={@group_toggle_event}
            toggle_target={@group_toggle_target}
            collapsed={"test_execution" in @collapsed_groups}
          />

          <.details_subsection
            title="Request Content"
            id={"#{@dom_id_prefix}req-content-#{@full_exchange.id}"}
            toggle_event={@group_toggle_event}
            toggle_target={@group_toggle_target}
            group="req_content"
            collapsed={"req_content" in @collapsed_groups}
          >
            <.details_kv_list
              :if={
                Map.has_key?(@request, :headers) &&
                  not match?(%Ash.NotLoaded{}, @request.headers) &&
                  @request.headers &&
                  map_size(@request.headers) > 0
              }
              items={
                mask_sensitive_data_with_list(
                  @request.headers,
                  @masking_enabled,
                  @mask_headers,
                  :headers
                )
              }
              id={"#{@dom_id_prefix}request-headers-#{@request.id}"}
              label="Headers"
              region_label="Request headers"
              filter_field={if @show_filter_buttons, do: "headers"}
              show_filter_buttons={@show_filter_buttons}
              value_class_fn={&masked_value_class/1}
              peek={@peek}
              peek_ref={@peek && http_peek_ref(@full_exchange, "request_header")}
            />

            <%!-- What a reverse site that states the forwarded headers took out
                  of the client's request before sign-in and the pipelines
                  (`http_exchanges.dropped_request_headers`): not among the
                  headers above, which are the request as forwarded. --%>
            <div
              :if={
                is_map(Map.get(@request, :dropped_headers)) && map_size(@request.dropped_headers) > 0
              }
              id={"#{@dom_id_prefix}request-dropped-headers-note-#{@request.id}"}
            >
              <.details_kv_list
                items={
                  mask_sensitive_data_with_list(
                    @request.dropped_headers,
                    @masking_enabled,
                    @mask_headers,
                    :headers
                  )
                }
                id={"#{@dom_id_prefix}request-dropped-headers-#{@request.id}"}
                label="Headers dropped by the site"
                region_label="Request headers dropped by the site"
                show_filter_buttons={false}
                value_class_fn={&masked_value_class/1}
                peek={@peek}
                peek_ref={@peek && http_peek_ref(@full_exchange, "dropped_request_header")}
              />
              <p class="mt-1 text-xs text-gray-500 dark:text-gray-400">
                The client sent these. The site states the forwarded headers itself, so it
                dropped them before sign-in and the pipelines: no step and no upstream saw them.
              </p>
            </div>

            <.details_kv_list
              :if={
                Map.has_key?(@request, :trailing_headers) &&
                  not match?(%Ash.NotLoaded{}, @request.trailing_headers) &&
                  @request.trailing_headers &&
                  map_size(@request.trailing_headers) > 0
              }
              items={
                mask_sensitive_data_with_list(
                  @request.trailing_headers,
                  @masking_enabled,
                  @mask_headers,
                  :headers
                )
              }
              id={"#{@dom_id_prefix}request-trailing-headers-#{@request.id}"}
              label="Trailing Headers"
              region_label="Request trailing headers"
              show_filter_buttons={false}
              value_class_fn={&masked_value_class/1}
              peek={@peek}
              peek_ref={@peek && http_peek_ref(@full_exchange, "request_trailer")}
            />

            <.details_kv_list
              :if={
                Map.has_key?(@request, :query_params) &&
                  not match?(%Ash.NotLoaded{}, @request.query_params) &&
                  @request.query_params &&
                  map_size(@request.query_params) > 0
              }
              items={
                mask_sensitive_data_with_list(
                  @request.query_params,
                  @masking_enabled,
                  @mask_query_params,
                  :query_params
                )
              }
              id={"#{@dom_id_prefix}query-params-#{@request.id}"}
              label="Query Parameters"
              filter_field={if @show_filter_buttons, do: "query_params"}
              show_filter_buttons={@show_filter_buttons}
              copy_pair_sep="="
              copy_line_sep="&"
              value_class_fn={&masked_value_class/1}
              peek={@peek}
              peek_ref={@peek && http_peek_ref(@full_exchange, "query_param")}
            />

            <%!-- With a body a pipeline rewrote, an "After pipelines" / "Before pipelines"
                  switch; otherwise the plain body. --%>
            <.exchange_body_versions
              exchange={@full_exchange}
              side={:request}
              has_body={has_request_body?(@full_exchange)}
              tenant_id={@tenant_id}
              peek={@peek}
              peek_ref={@peek && http_peek_ref(@full_exchange, "request_body")}
              body_id={prefixed_body_id(@dom_id_prefix, "probe", @full_exchange)}
              id={"#{@dom_id_prefix}request-body-container-#{@request.id}"}
              target={@target}
            />
          </.details_subsection>
        </.details_section>

        <%!-- Response Details --%>
        <.details_section title="Response" id={"#{@dom_id_prefix}resp-section-#{@full_exchange.id}"}>
          <:actions :if={@row_actions}>
            <.actions_dropdown
              exchange={@full_exchange}
              show_ignore_buttons={@show_ignore_buttons}
              show_extract_cert_button={@show_extract_cert_button}
              show_file_storage_buttons={@show_file_storage_buttons}
              recording_mode={@recording_mode}
              probes_enabled={@probes_enabled}
              can_create_test={@can_create_test}
              can_create_pipeline={@can_create_pipeline}
              id_prefix={"#{@dom_id_prefix}detail"}
              show_replay={@page_actions}
              target={@target}
            />
          </:actions>
          <div :if={@response} class="space-y-3">
            <.details_subsection
              title="Response Summary"
              id={"#{@dom_id_prefix}resp-summary-#{@full_exchange.id}"}
              toggle_event={@group_toggle_event}
              toggle_target={@group_toggle_target}
              group="response"
              collapsed={"response" in @collapsed_groups}
            >
              <.details_field
                label="Status"
                value={to_string(@response.status_code)}
                filter_field={if @show_filter_buttons, do: "status_code"}
                show_filter_buttons={@show_filter_buttons}
              >
                <div class="flex flex-wrap items-center gap-2">
                  <.status_badge
                    status_code={@response.status_code}
                    outcome={Map.get(@full_exchange, :termination)}
                  />
                  <%!-- Feature 038: a status the client did not (fully) get
                        says so right here, not only in the Termination block. --%>
                  <span
                    :if={!completed?(@full_exchange)}
                    class="text-xs text-amber-800 dark:text-amber-200"
                  >
                    {termination_label(Map.get(@full_exchange, :termination))} — {termination_detail_text(
                      @full_exchange
                    )}
                  </span>
                </div>
              </.details_field>

              <.details_field
                label={"Responded At (#{timezone_abbrev(@timezone)})"}
                value={format_timestamp(@response.responded_at, @timezone)}
                monospace
              />

              <.details_field
                label="Body Size"
                value={
                  body_size_value(
                    Map.get(@full_exchange, :response_body_size, 0),
                    Map.get(@full_exchange, :response_is_truncated, false),
                    Map.get(@full_exchange, :response_body_decompressed, false)
                  )
                }
              />
            </.details_subsection>

            <.details_subsection
              title="Timing"
              id={"#{@dom_id_prefix}resp-timing-#{@response.id || @request.id}"}
              toggle_event={@group_toggle_event}
              toggle_target={@group_toggle_target}
              group="timing"
              collapsed={"timing" in @collapsed_groups}
            >
              <.details_field
                label="Response Time"
                value={format_us(@response.response_time_us, "")}
              />

              <.details_field
                :if={
                  Map.has_key?(@response, :first_byte_response_time_us) &&
                    @response.first_byte_response_time_us
                }
                label="Time To First Byte"
                value={format_us(@response.first_byte_response_time_us, "")}
              />

              <.details_field
                :if={
                  Map.has_key?(@response, :request_body_received_us) &&
                    @response.request_body_received_us
                }
                label="Request Body Received"
                value={format_us(@response.request_body_received_us, "")}
              />

              <%!-- The request's test decision window: every test lookup
                    made for it, both passes when its body was matched.
                    Formatted as the pipeline request-head time is; how it was
                    answered goes in the title. --%>
              <.details_field
                :if={is_integer(Map.get(@response, :test_matching_time_us))}
                label="Test matching"
              >
                <p
                  class="text-sm text-gray-600 dark:text-gray-300"
                  title={test_matching_mode_title(Map.get(@response, :test_matching_mode))}
                >
                  {format_us(@response.test_matching_time_us)}
                </p>
              </.details_field>

              <%!-- The exchange's recorded facts (ExchangeMetadata), one line
                    per fact that was set. Rows recorded before the column
                    and most exchanges have none, and show no field. --%>
              <.details_field
                :if={metadata_lines(Map.get(@response, :metadata)) != []}
                label="Metadata"
              >
                <div
                  id={"#{@dom_id_prefix}exchange-metadata-#{@response.id || @request.id}"}
                  class="text-sm text-gray-600 dark:text-gray-300"
                >
                  <p :for={line <- metadata_lines(Map.get(@response, :metadata))}>{line}</p>
                </div>
              </.details_field>

              <% draft = ExchangeMetadata.get(Map.get(@response, :metadata), :draft) %>
              <.details_field :if={draft_words(draft)} label="Draft">
                <div
                  id={"#{@dom_id_prefix}exchange-draft-#{@response.id || @request.id}"}
                  class="text-sm text-gray-600 dark:text-gray-300 break-words"
                >
                  <.link
                    :if={draft[:request_id]}
                    navigate={"/requests/#{draft[:request_id]}"}
                    class="text-blue-600 dark:text-blue-400 hover:underline"
                  >
                    {draft_words(draft)}
                  </.link>
                  <span :if={!draft[:request_id]}>{draft_words(draft)}</span>
                </div>
              </.details_field>

              <% simulated =
                simulated_words(
                  ExchangeMetadata.get(Map.get(@response, :metadata), :simulation),
                  Map.get(@full_exchange, :simulation_run_id)
                ) %>
              <.details_field :if={simulated} label="Simulation">
                <div
                  id={"#{@dom_id_prefix}exchange-simulation-#{@response.id || @request.id}"}
                  class="text-sm text-gray-600 dark:text-gray-300 break-words"
                >
                  <% run_id = Map.get(@full_exchange, :simulation_run_id) %>
                  <.link
                    :if={is_binary(run_id)}
                    navigate={simulation_run_path(run_id, @tenant_id)}
                    class="text-blue-600 dark:text-blue-400 hover:underline"
                  >
                    {simulated}
                  </.link>
                  <span :if={!is_binary(run_id)}>{simulated}</span>
                </div>
              </.details_field>

              <.details_field
                :if={
                  Map.has_key?(@response, :retry_count) &&
                    not match?(%Ash.NotLoaded{}, @response.retry_count) &&
                    @response.retry_count > 0
                }
                label="Retries"
                value={to_string(@response.retry_count)}
                id={"#{@dom_id_prefix}copy-retry-count-#{@response.id || @request.id}"}
                copy
              />
            </.details_subsection>

            <%!-- What the pipelines did to this exchange: the pipelines
                  that applied and, under them, the Changes view. Response
                  side, because most of what a pipeline changes is read
                  against what came back. --%>
            <.applied_pipelines
              exchange={@full_exchange}
              tenant_id={@tenant_id}
              return_to={@return_to}
              target={@target}
              dom_id_prefix={@dom_id_prefix}
              page_actions={@page_actions}
              pipeline_executions_show={@pipeline_executions_show}
              toggle_event={@group_toggle_event}
              toggle_target={@group_toggle_target}
              collapsed={"pipelines" in @collapsed_groups}
              call_links={@call_links}
              timezone={@timezone}
            />

            <.called_by_pipeline
              :if={@call_links && Map.get(@full_exchange, :parent_exchange_id)}
              exchange={@full_exchange}
              target={@target}
              dom_id_prefix={@dom_id_prefix}
              toggle_event={@group_toggle_event}
              toggle_target={@group_toggle_target}
              collapsed={"called_by" in @collapsed_groups}
            />

            <.details_subsection
              title="Response Content"
              id={"#{@dom_id_prefix}resp-content-#{@response.id || @request.id}"}
              toggle_event={@group_toggle_event}
              toggle_target={@group_toggle_target}
              group="resp_content"
              collapsed={"resp_content" in @collapsed_groups}
            >
              <.details_kv_list
                :if={
                  Map.has_key?(@response, :headers) &&
                    not match?(%Ash.NotLoaded{}, @response.headers) &&
                    @response.headers &&
                    map_size(@response.headers) > 0
                }
                items={
                  mask_sensitive_data_with_list(
                    @response.headers,
                    @masking_enabled,
                    @mask_headers,
                    :headers
                  )
                }
                id={"#{@dom_id_prefix}response-headers-#{@response.id || @request.id}"}
                label="Headers"
                region_label="Response headers"
                show_filter_buttons={false}
                value_class_fn={&masked_value_class/1}
                peek={@peek}
                peek_ref={@peek && http_peek_ref(@full_exchange, "response_header")}
              />

              <.details_kv_list
                :if={
                  Map.has_key?(@response, :trailing_headers) &&
                    not match?(%Ash.NotLoaded{}, @response.trailing_headers) &&
                    @response.trailing_headers &&
                    map_size(@response.trailing_headers) > 0
                }
                items={
                  mask_sensitive_data_with_list(
                    @response.trailing_headers,
                    @masking_enabled,
                    @mask_headers,
                    :headers
                  )
                }
                id={"#{@dom_id_prefix}response-trailing-headers-#{@response.id || @request.id}"}
                label="Trailing Headers"
                region_label="Response trailing headers"
                show_filter_buttons={false}
                value_class_fn={&masked_value_class/1}
                peek={@peek}
                peek_ref={@peek && http_peek_ref(@full_exchange, "response_trailer")}
              />

              <.exchange_body_versions
                exchange={@full_exchange}
                side={:response}
                has_body={has_response_body?(@full_exchange)}
                tenant_id={@tenant_id}
                peek={@peek}
                peek_ref={@peek && http_peek_ref(@full_exchange, "response_body")}
                body_id={prefixed_body_id(@dom_id_prefix, "response", @full_exchange)}
                id={"#{@dom_id_prefix}response-body-container-#{@response.id || @request.id}"}
                target={@target}
              />
            </.details_subsection>
          </div>

          <%!-- Feature 038: an aborted exchange with no status line is
                finished, not in flight — no spinner, a plain note. --%>
          <.details_loading
            :if={!@response && completed?(@full_exchange)}
            message="Waiting for response..."
          />
          <p
            :if={!@response && !completed?(@full_exchange)}
            class="py-8 text-center text-sm text-gray-500 dark:text-gray-300"
          >
            No response was sent to the client ({termination_label(
              Map.get(@full_exchange, :termination)
            )}).
          </p>

          <%!-- No response: the request side may still have been changed. --%>
          <.applied_pipelines
            :if={!@response}
            exchange={@full_exchange}
            tenant_id={@tenant_id}
            return_to={@return_to}
            target={@target}
            dom_id_prefix={@dom_id_prefix}
            page_actions={@page_actions}
            pipeline_executions_show={@pipeline_executions_show}
            toggle_event={@group_toggle_event}
            toggle_target={@group_toggle_target}
            collapsed={"pipelines" in @collapsed_groups}
            call_links={@call_links}
            timezone={@timezone}
          />

          <.called_by_pipeline
            :if={!@response && @call_links && Map.get(@full_exchange, :parent_exchange_id)}
            exchange={@full_exchange}
            target={@target}
            dom_id_prefix={@dom_id_prefix}
            toggle_event={@group_toggle_event}
            toggle_target={@group_toggle_target}
            collapsed={"called_by" in @collapsed_groups}
          />
        </.details_section>
      </.details_grid>
    <% end %>
    """
  end

  attr :exchange, :map, required: true
  attr :tenant_id, :string, default: nil
  attr :return_to, :string, default: nil
  attr :target, :any, default: nil
  attr :dom_id_prefix, :string, default: ""
  attr :page_actions, :boolean, default: true
  attr :pipeline_executions_show, :boolean, default: false
  attr :toggle_event, :string, default: nil
  attr :toggle_target, :any, default: nil
  attr :collapsed, :boolean, default: false
  attr :call_links, :boolean, default: false
  attr :timezone, :string, default: "UTC"

  # The collapsible Pipelines group of an expanded exchange: the pipelines
  # that applied (mode, request-head time, a Show link to the innermost
  # pipeline's flow on this exchange's execution with an All steps link to
  # the Pipeline Executions modal beside it, the outcome, the calls their
  # Request steps made when `call_links` is set, each pipeline with its id
  # and an Edit link), then what they
  # changed (`ExchangeChanges.changes/1`, with a plain sub-label: the group
  # header already names the section).
  # The changes are computed by the LiveView when it loads the expanded row
  # (`AlterneraWeb.Live.Shared.ExchangePipelineChanges`) and arrive as
  # the row's `:pipeline_changes`; nil draws no Changes panel.
  defp applied_pipelines(assigns) do
    exchange = assigns.exchange

    # Each with the revision it ran at (`Pipelines.Revisions`): the badge
    # beside its name, and what a deleted pipeline's Show draws.
    info =
      exchange
      |> get_applied_pipelines_info(assigns.tenant_id)
      |> Enum.map(fn pipeline_info ->
        Map.put(
          pipeline_info,
          :revision,
          Revisions.of_exchange(exchange, applied_pipeline_id(pipeline_info))
        )
      end)

    assigns =
      assigns
      |> assign(:show?, Map.get(exchange, :pipelines_applied, false) == true and info != [])
      |> assign(:pipelines_info, info)
      |> assign(:flow_pipeline, innermost_pipeline_info(info))
      |> assign(:outcome, pipeline_outcome(exchange, info))
      |> assign(
        :outcome_upstream,
        if(pipeline_upstream?(exchange), do: Map.get(exchange, :upstream))
      )
      |> assign(:on_error, Map.get(exchange, :on_error))
      |> assign(:call_count, Map.get(exchange, :call_count, 0) || 0)
      |> assign(
        :mode,
        loaded_or_nil(exchange, :pipeline_evaluation_mode, &normalize_pipeline_mode/1)
      )
      |> assign(:time, loaded_or_nil(exchange, :pipeline_evaluation_time_us, & &1))
      |> assign(:pieces, pipeline_time_pieces(exchange))
      |> assign(:version, loaded_or_nil(exchange, :compiled_pipelines_version, & &1))
      |> assign(:changes, Map.get(exchange, :pipeline_changes))
      |> assign(
        :skipped_entries,
        Map.get(Map.get(exchange, :pipeline_changes) || %{}, :skipped_entries, 0)
      )

    ~H"""
    <.details_subsection
      :if={@show?}
      title="Pipelines"
      id={"#{@dom_id_prefix}exchange-pipelines-section-#{@exchange.id}"}
      toggle_event={@toggle_event}
      toggle_target={@toggle_target}
      group="pipelines"
      collapsed={@collapsed}
    >
      <div id={"#{@dom_id_prefix}exchange-applied-pipelines-#{@exchange.id}"}>
        <div class="flex flex-wrap items-center gap-x-4 gap-y-1 mb-1">
          <span class="text-sm font-medium text-gray-700 dark:text-gray-300">
            Applied Pipelines:
          </span>
          <div :if={@mode} class="flex items-center gap-3 text-xs">
            <span class={[
              "px-2 py-0.5 rounded-full font-medium",
              @mode == :compiled &&
                "alternera-pill-green",
              @mode == :interpreted &&
                "alternera-pill-blue"
            ]}>
              {@mode |> pipeline_mode_label() |> String.upcase()}
            </span>
            <%!-- Where the pipelines' time went (`pipeline_time` in the
                  row's metadata): matching, the request steps and the
                  response steps, each labelled; the table's Pipelines
                  badge shows their sum. --%>
            <span
              :if={@pieces}
              id={"#{@dom_id_prefix}exchange-pipeline-time-#{@exchange.id}"}
              class="text-gray-500 dark:text-gray-300"
              title={pipeline_time_explanation()}
            >
              {pipeline_time_pieces_text(@pieces, " · ", false)}<.outside_mark
                :if={pipeline_outside_title(@pieces)}
                id={"#{@dom_id_prefix}exchange-pipeline-outside-#{@exchange.id}"}
                title={pipeline_outside_title(@pieces)}
              />
            </span>
            <%!-- A row recorded before `pipeline_time`, or without it:
                  the request-head pass (host check, pipeline lookup,
                  matching and the request-head steps), as the table's
                  badge shows it. Body steps and response-side steps run later
                  and are not in it; their per-step times are in the
                  pipeline executions. Labelled so a few µs here is not
                  read as the cost of the whole pipeline. --%>
            <span
              :if={!@pieces && @time}
              id={"#{@dom_id_prefix}exchange-pipeline-head-time-#{@exchange.id}"}
              class="text-gray-500 dark:text-gray-300"
              title={pipeline_head_time_explanation()}
            >
              {format_us(@time)} request head (matching and head steps)
            </span>
            <span :if={@version} class="text-gray-500 dark:text-gray-300">
              v{@version}
            </span>
          </div>
          <%!-- Show: the innermost pipeline that still exists, on Executions
                with this exchange's execution picked. A click opens a
                Workbench tab (`item_link`). --%>
          <.item_link
            :if={(@page_actions or @pipeline_executions_show) && @flow_pipeline}
            id={"#{@dom_id_prefix}show-pipeline-flow-#{@exchange.id}"}
            item={FlowComponents.workbench_key(@flow_pipeline.id, @exchange.id, tab: :executions)}
            data-no-expand
            class="inline-flex items-center text-xs text-purple-600 hover:text-purple-800 dark:text-purple-400 dark:hover:text-purple-300"
            tenant_id={Map.get(@flow_pipeline, :tenant_id)}
          >
            <.icon name="hero-eye" class="w-3 h-3 mr-0.5" /> Show
          </.item_link>
          <%!-- The cascade with each pipeline's steps and the reasons for
                the skipped ones: All steps beside Show, or Show itself when
                no pipeline of the cascade exists any more. --%>
          <.item_link
            :if={@page_actions or @pipeline_executions_show}
            id={"#{@dom_id_prefix}show-pipeline-executions-#{@exchange.id}"}
            item={"pipeline-executions:#{@exchange.id}"}
            data-no-expand
            class="inline-flex items-center text-xs text-purple-600 hover:text-purple-800 dark:text-purple-400 dark:hover:text-purple-300"
          >
            <.icon :if={!@flow_pipeline} name="hero-eye" class="w-3 h-3 mr-0.5" />
            {steps_link_label(@flow_pipeline)}
          </.item_link>
        </div>
        <%!-- This view lists no steps; All steps opens them, each skipped
              entry with its reason. --%>
        <p
          :if={@skipped_entries > 0}
          id={"#{@dom_id_prefix}exchange-pipelines-skipped-#{@exchange.id}"}
          class="mt-1 text-xs text-amber-700 dark:text-amber-300"
        >
          {@skipped_entries} {if @skipped_entries == 1,
            do: "step entry was not applied",
            else: "step entries were not applied"}. {steps_link_label(@flow_pipeline)} lists each with its reason.
        </p>
        <%!-- What the pipelines did to the upstream and whether On error
              ran, with the pipeline and the step from the executions. --%>
        <div
          :if={@outcome}
          id={"#{@dom_id_prefix}exchange-pipeline-outcome-#{@exchange.id}"}
          class="mt-1 flex flex-wrap items-center gap-2"
        >
          <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Outcome:</span>
          <.upstream_badge
            :if={outcome_pills?(%{upstream: @outcome_upstream, on_error: @on_error})}
            upstream={@outcome_upstream}
            on_error={@on_error}
          />
          <.outcome_sentence
            id={"#{@dom_id_prefix}exchange-pipeline-outcome-text-#{@exchange.id}"}
            segments={@outcome}
          />
        </div>
        <%!-- The calls the pipelines' Request steps made, linked to the
              table filtered to them. --%>
        <.exchange_calls_line
          :if={@call_links && @call_count > 0}
          dom_prefix={@dom_id_prefix}
          exchange_id={@exchange.id}
          call_count={@call_count}
          tenant_id={Map.get(@exchange, :tenant_id) || @tenant_id}
          timezone={@timezone}
        />
        <ul class="mt-1 space-y-2">
          <li
            :for={{pipeline_info, index} <- Enum.with_index(@pipelines_info)}
            id={"#{@dom_id_prefix}exchange-applied-pipeline-#{@exchange.id}-#{index}"}
          >
            <div class="flex items-center gap-2">
              <.icon
                name="hero-cog-8-tooth"
                class="w-3.5 h-3.5 text-gray-600 dark:text-gray-300 flex-shrink-0"
              />
              <span class="text-sm text-gray-700 dark:text-gray-300">
                {pipeline_info.name}
              </span>
              <span
                :if={pipeline_info.revision}
                data-revision-badge
                title="The revision of the pipeline that ran"
                class="alternera-pill alternera-pill-gray font-mono"
              >
                rev {pipeline_info.revision}
              </span>
              <%!-- A pipeline deleted after the exchange: its name comes
                    from its versions, and only Show (from them too, at the
                    revision the exchange recorded) opens anything. --%>
              <span
                :if={Map.get(pipeline_info, :deleted_id)}
                class="px-1.5 py-0.5 rounded text-[10px] font-medium bg-gray-100 text-gray-600 dark:bg-gray-700 dark:text-gray-300"
              >
                deleted
              </span>
            </div>
            <div
              :if={applied_pipeline_id(pipeline_info)}
              class="mt-0.5 ml-5"
            >
              <span class="text-xs font-medium text-gray-600 dark:text-gray-300">
                Pipeline ID:
              </span>
              <div class="mt-0.5 flex items-center gap-2">
                <code class="text-xs text-gray-600 dark:text-gray-300 font-mono">
                  {applied_pipeline_id(pipeline_info)}
                </code>
                <.copy_button
                  id={"#{@dom_id_prefix}copy-pipeline-id-expanded-#{applied_pipeline_id(pipeline_info)}-#{@exchange.id}"}
                  text={applied_pipeline_id(pipeline_info)}
                  title="Copy pipeline ID to clipboard"
                  size={:sm}
                />
                <%!-- A pipeline that still exists: its flow on Executions,
                      previewing this exchange, in a Workbench tab. A deleted one has no such tab to land
                      on: its flow at the revision the exchange recorded,
                      drawn from its versions. Neither: nothing to open. --%>
                <.item_link
                  :if={applied_pipeline_flow(pipeline_info, @exchange)}
                  id={"#{@dom_id_prefix}show-pipeline-#{applied_pipeline_id(pipeline_info)}-#{@exchange.id}"}
                  item={
                    FlowComponents.workbench_key(
                      applied_pipeline_id(pipeline_info),
                      @exchange.id,
                      applied_pipeline_flow(pipeline_info, @exchange)
                    )
                  }
                  tenant_id={applied_pipeline_flow(pipeline_info, @exchange)[:tenant_id]}
                  title={applied_pipeline_show_title(pipeline_info)}
                  class="inline-flex items-center text-xs text-purple-600 hover:text-purple-800 dark:text-purple-400 dark:hover:text-purple-300"
                >
                  <.icon name="hero-eye" class="w-3 h-3 mr-0.5" /> Show
                </.item_link>
              </div>
            </div>
          </li>
        </ul>
      </div>

      <ExchangeChanges.changes
        :if={@changes}
        id={"#{@dom_id_prefix}exchange-pipeline-changes-#{@exchange.id}"}
        changes={@changes}
        stacked
        heading={:plain}
        full_bodies={false}
      />
    </.details_subsection>
    <%!-- Calls recorded, but the row names no applied pipeline (a
          deleted pipeline still lists, under its last name). The Calls
          line still links to them, in a Pipelines group of its own;
          exactly one of the two groups renders, so its ids stay unique. --%>
    <.details_subsection
      :if={!@show? && @call_links && @call_count > 0}
      title="Pipelines"
      id={"#{@dom_id_prefix}exchange-pipelines-section-#{@exchange.id}"}
      toggle_event={@toggle_event}
      toggle_target={@toggle_target}
      group="pipelines"
      collapsed={@collapsed}
    >
      <.exchange_calls_line
        dom_prefix={@dom_id_prefix}
        exchange_id={@exchange.id}
        call_count={@call_count}
        tenant_id={Map.get(@exchange, :tenant_id) || @tenant_id}
        timezone={@timezone}
      />
    </.details_subsection>
    """
  end

  defp loaded_or_nil(exchange, field, fun) do
    case Map.get(exchange, field) do
      %Ash.NotLoaded{} -> nil
      nil -> nil
      value -> fun.(value)
    end
  end

  @doc """
  Renders a method badge with appropriate coloring.
  """
  attr :method, :string, required: true

  def method_badge(assigns) do
    ~H"""
    <style :type={AlterneraWeb.ColocatedCSS} phx-no-format>/* Shared by method_badge/1, protocol_badge/1, direction_badge/1 and
     * status_badge/1; colocated here, on the first of them. */
    @layer components {
      /* Table badges: the method, status, direction and protocol cells, each
       * carrying one short word. They are the hottest markup in the app — a
       * monitor row is streamed twice per exchange and streams turn change
       * tracking off, so the whole cell travels every time — and going through
       * <.badge> cost 1740 of a row's 2602 column bytes. Two thirds of that was
       * not even the colours: it was an empty dynamic for every icon, indicator
       * and dismiss slot none of these four ever use.
       *
       * These rules are exact translations of what Badge emitted for those calls,
       * checked by comparing computed styles in both themes. `[&>.indicator]:`
       * colours are simply gone: a table badge never renders an indicator, so
       * they styled nothing, and they HTML-escape to `[&amp;&gt;.indicator]:`,
       * costing three times their own length.
       *
       * .alternera-tbadge carries the border the outlined variants want; the filled
       * status colours turn it off, which is what border_size/2 did for them. */
      .alternera-tbadge {
        display: inline-flex;
        justify-content: center;
        align-items: center;
        gap: 0.375rem;
        padding: 1px 0.5rem;
        font-size: 12px;
        line-height: 1rem;
        font-weight: 400;
        border-radius: 0.25rem;
        border-width: 1px;
      }

      /* Badge put its content in an inner `leading-5` div. The line box decides
       * the pill's height, so it has to stay 1.25rem and not the 1rem above. */
      .alternera-tbadge-text {
        display: block;
        line-height: 1.25rem;
      }

      /* A 2xx is the overwhelming, uninteresting majority, so it stays outlined
       * and lets the eye land on the codes that need attention. Was
       * Badge's ("outline", "natural"). */
      .alternera-tbadge-natural {
        background-color: transparent;
        color: #4b4b4b;
        border-color: #4b4b4b;
      }
      [data-theme="dark"] .alternera-tbadge-natural {
        color: #dddddd;
        border-color: #dddddd;
      }

      /* Badge's ("default", <colour>): filled, no border. */
      .alternera-tbadge-info,
      .alternera-tbadge-warning,
      .alternera-tbadge-danger,
      .alternera-tbadge-natural-filled {
        border-width: 0;
        color: #ffffff;
      }
      [data-theme="dark"] .alternera-tbadge-info,
      [data-theme="dark"] .alternera-tbadge-warning,
      [data-theme="dark"] .alternera-tbadge-danger,
      [data-theme="dark"] .alternera-tbadge-natural-filled {
        color: #000000;
      }

      .alternera-tbadge-natural-filled {
        background-color: #4b4b4b;
      }
      [data-theme="dark"] .alternera-tbadge-natural-filled {
        background-color: #dddddd;
      }

      .alternera-tbadge-info {
        background-color: #0a76a6;
      }
      [data-theme="dark"] .alternera-tbadge-info {
        background-color: #3eb7ed;
      }

      .alternera-tbadge-warning {
        background-color: #a16207;
      }
      [data-theme="dark"] .alternera-tbadge-warning {
        background-color: #fdc034;
      }

      .alternera-tbadge-danger {
        background-color: #de1135;
      }
      [data-theme="dark"] .alternera-tbadge-danger {
        background-color: #fc7f79;
      }

      /* An aborted exchange keeps its real status code but wears the "client
       * aborted" chip's pale amber. Was the chip's utilities passed through
       * Badge's unknown-variant escape hatch, with border="none". */
      .alternera-tbadge-aborted {
        border-width: 0;
        background-color: var(--color-amber-100);
        color: var(--color-amber-800);
      }
      [data-theme="dark"] .alternera-tbadge-aborted {
        background-color: var(--color-amber-900);
        color: var(--color-amber-200);
      }
    }</style>
    <span role="status" class="alternera-tbadge">
      <span class="alternera-tbadge-text">{@method}</span>
    </span>
    """
  end

  @doc """
  Renders a protocol version badge with appropriate coloring.
  """
  attr :protocol, :string, required: true

  def protocol_badge(assigns) do
    ~H"""
    <span role="status" class="alternera-tbadge font-mono">
      <span class="alternera-tbadge-text">{format_protocol(@protocol)}</span>
    </span>
    """
  end

  @doc """
  Renders a compact traffic-direction indicator (feature 026:
  reverse-proxy support).

  Renders "out" for `:forward` (outbound, explicit-proxy traffic) and "in"
  for `:reverse` (inbound traffic recorded by the reverse-proxy ingress).
  Accepts the atom from Ash reads, the string form from broadcasts, or
  nil/missing (treated as `:forward` — the NOT NULL DB column's default).

  Deliberately text-only: an icon alongside the label overflowed the
  table's narrow direction column (stacking into a two-line pill and
  squeezing the protocol column), and the word alone reads faster in a
  dense table. Colour plus the tooltip carry the rest.
  """
  attr :direction, :any, default: :forward

  def direction_badge(assigns) do
    reverse? = normalize_direction(assigns.direction) == :reverse

    assigns =
      assigns
      |> assign(:reverse?, reverse?)
      |> assign(
        :label,
        if(reverse?, do: "Inbound (reverse proxy)", else: "Outbound (forward proxy)")
      )

    ~H"""
    <span role="status" class="alternera-tbadge whitespace-nowrap" title={@label}>
      <span class="alternera-tbadge-text">
        {if @reverse?, do: "IN", else: "OUT"}
        <span class="sr-only">{@label}</span>
      </span>
    </span>
    """
  end

  defp normalize_direction(:reverse), do: :reverse
  defp normalize_direction("reverse"), do: :reverse
  defp normalize_direction(_), do: :forward

  @doc """
  Renders the small termination chip (feature 038) shown after the status
  badge on an aborted row and inside the detail Termination block:
  `client aborted` (amber), `upstream aborted` (red), `proxy error` (gray).
  Renders nothing for a completed exchange (`nil`).
  """
  attr :termination, :any, required: true
  attr :id, :string, default: nil
  # Render a green "completed" chip too (the expanded row's Termination
  # block); elsewhere a completed exchange wears no chip at all.
  attr :show_completed, :boolean, default: false

  def termination_chip(assigns) do
    assigns = assign(assigns, :termination, normalize_termination(assigns.termination))

    ~H"""
    <span
      :if={@show_completed or !Termination.completed?(@termination)}
      id={@id}
      class={[
        "inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium whitespace-nowrap",
        termination_chip_classes(@termination)
      ]}
    >
      {termination_label(@termination)}
    </span>
    """
  end

  # No termination = the exchange completed.
  defp termination_chip_classes(nil),
    do: "alternera-pill-green"

  defp termination_chip_classes(:client_aborted),
    do: "alternera-pill-amber"

  defp termination_chip_classes(:upstream_aborted),
    do: "alternera-pill-red"

  # A refusal is the proxy working correctly — neutral, not alarming. A proxy
  # error is a fault worth chasing, so it shares the red of an upstream abort.
  defp termination_chip_classes(:proxy_refused),
    do: "alternera-pill-gray"

  defp termination_chip_classes(:proxy_error),
    do: "alternera-pill-red"

  defp termination_chip_classes(_),
    do: "alternera-pill-gray"

  # nil termination = the exchange completed (also every pre-038 row).
  defp completed?(exchange) when is_map(exchange) do
    exchange |> Map.get(:termination) |> normalize_termination() |> Termination.completed?()
  end

  # Ash reads and broadcasts carry atoms; the JSON side of a flat map may
  # carry strings. Unknown strings fall through as-is so they are never
  # mistaken for a completed exchange.
  # A caller with an explicit `select` that predates the field: not loaded is
  # the same as not set.
  defp normalize_termination(%Ash.NotLoaded{}), do: nil
  defp normalize_termination(nil), do: nil
  defp normalize_termination(atom) when is_atom(atom), do: atom

  defp normalize_termination(binary) when is_binary(binary) do
    Enum.find(Termination.terminations(), binary, &(Atom.to_string(&1) == binary))
  end

  @doc ~S(Human label for a termination atom: `:client_aborted` → "client aborted"; nil → "completed".)
  def termination_label(nil), do: "completed"
  def termination_label(termination), do: humanize_atom(termination)

  @doc "Human label for a termination phase: `:awaiting_response_head` → \"awaiting response head\"."
  def termination_phase_label(nil), do: nil
  def termination_phase_label(phase), do: humanize_atom(phase)

  @doc """
  Human label for a termination reason. Underscores become spaces except in the
  `rst_stream` prefix, which names the H2 frame:
  `:rst_stream_cancel` → \"rst_stream cancel\", `:inbound_send_failed` →
  \"inbound send failed\".
  """
  def termination_reason_label(nil), do: nil

  def termination_reason_label(reason) do
    reason
    |> humanize_atom()
    |> String.replace_prefix("rst stream ", "rst_stream ")
  end

  defp humanize_atom(atom) when is_atom(atom), do: atom |> Atom.to_string() |> humanize_atom()
  defp humanize_atom(binary) when is_binary(binary), do: String.replace(binary, "_", " ")

  # "response body · inbound closed" — whichever of phase / reason is set.
  defp termination_detail_text(exchange) do
    case normalize_termination(Map.get(exchange, :termination)) do
      # The chip already reads "completed"; there is nothing to add.
      nil ->
        nil

      _ ->
        [
          termination_phase_label(Map.get(exchange, :termination_phase)),
          termination_reason_label(Map.get(exchange, :termination_reason))
        ]
        |> Enum.reject(&is_nil/1)
        |> Enum.join(" · ")
    end
  end

  # "1.0 KB / 7.6 MB", or "1.0 KB / —" when the response head advertised
  # no length (chunked, length-less, or no head at all).
  defp delivered_of_advertised(delivered, nil), do: "#{FormatHelpers.format_bytes(delivered)} / —"

  defp delivered_of_advertised(delivered, advertised),
    do: "#{FormatHelpers.format_bytes(delivered)} / #{FormatHelpers.format_bytes(advertised)}"

  @doc """
  Renders the protocol flow for an exchange — `Client → Upstream` — derived
  entirely from `client_protocol` (the inbound side) and `upstream_protocol`
  (which holds the upstream protocol). This replaces the old standalone
  "Forwarding Mode" field: the topology *is* the forwarding mode, and showing
  both protocols makes bridges self-evident (the two sides differ).

    * client == upstream  → passthrough (HTTP/1.1 or HTTP/2)
    * client != upstream  → bridge (tagged)
    * no upstream         → "no upstream" (e.g. mock-served or pre-connect error)
    * status_code 101     → WebSocket (upgraded)

  Whether an exchange was mock-served is shown separately by the
  test-execution section (`test_executed` / `executed_test_id`), so it is not
  inferred here — a mock and a real H1→H1 forward can carry identical protocols.
  """
  attr :exchange, :map, required: true

  def protocol_flow(assigns) do
    client = Map.get(assigns.exchange, :client_protocol)
    upstream = Map.get(assigns.exchange, :upstream_protocol)
    websocket? = Map.get(assigns.exchange, :status_code) == 101
    has_upstream? = is_binary(upstream) and upstream != ""

    assigns =
      assigns
      |> assign(:client, client)
      |> assign(:upstream, upstream)
      |> assign(:websocket?, websocket?)
      |> assign(:show_upstream_badge?, not websocket? and has_upstream?)
      |> assign(:show_no_upstream?, not websocket? and not has_upstream?)
      |> assign(
        :bridge?,
        not websocket? and is_binary(client) and has_upstream? and
          protocol_family(client) != protocol_family(upstream)
      )

    ~H"""
    <div :if={@client || @upstream || @websocket?}>
      <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Protocol Flow:</span>
      <div class="mt-1 flex items-center gap-2">
        <div :if={@client} class="flex items-center gap-2">
          <span class="text-xs text-gray-500 dark:text-gray-300">Client →</span>
          <.protocol_badge protocol={@client} />
        </div>
        <span class="text-xs text-gray-600 dark:text-gray-300">→</span>
        <div class="flex items-center gap-2">
          <span class="text-xs text-gray-500 dark:text-gray-300">Upstream</span>
          <.badge :if={@websocket?} variant="solid" class="text-xs">
            WebSocket (upgraded)
          </.badge>
          <.protocol_badge :if={@show_upstream_badge?} protocol={@upstream} />
          <span :if={@show_no_upstream?} class="text-xs text-gray-600 dark:text-gray-300">
            — (no upstream)
          </span>
        </div>
        <.badge :if={@bridge?} variant="solid" class="text-xs">
          bridge
        </.badge>
      </div>
    </div>
    """
  end

  @doc """
  Renders a status code badge with appropriate coloring.
  """
  attr :status_code, :integer, required: true

  # `outcome` (feature 038): a terminated exchange keeps its real status
  # but wears it amber — the client never got (all of) it — with the outcome
  # named in the title.
  attr :outcome, :any, default: nil
  attr :id, :string, default: nil

  def status_badge(assigns) do
    aborted? = not Termination.completed?(normalize_termination(assigns.outcome))

    assigns =
      assigns
      |> assign(:aborted?, aborted?)
      |> assign(
        :title,
        if(aborted?, do: termination_label(assigns.outcome) <> " — did not complete")
      )

    ~H"""
    <span id={@id} title={@title} class="inline-flex">
      <span role="status" class={["alternera-tbadge", status_badge_class(@aborted?, @status_code)]}>
        <span class="alternera-tbadge-text">{format_status_code(@status_code)}</span>
      </span>
    </span>
    """
  end

  # Compare protocol *family*, not the raw string, so a same-family forward
  # isn't mislabelled a bridge. e.g. an h2c (cleartext H2) inbound forwarded to
  # a TLS H2 upstream is `"h2c"` vs `"HTTP/2"` — different strings, same H2
  # family, no H1↔H2 translation. Unknown strings fall back to themselves so a
  # genuine version difference still reads as a bridge.
  defp protocol_family(p) when is_binary(p) do
    cond do
      p in ["HTTP/2", "h2", "h2c"] -> :h2
      p in ["HTTP/1.1", "HTTP/1.0", "http/1.1"] -> :h1
      true -> p
    end
  end

  defp protocol_family(p), do: p

  # Helper functions
  defp format_protocol("HTTP/2"), do: "HTTP/2"
  defp format_protocol("h2"), do: "HTTP/2"
  defp format_protocol("H2"), do: "HTTP/2"
  defp format_protocol("h2c"), do: "HTTP/2"
  defp format_protocol("HTTP/1.1"), do: "HTTP/1.1"
  defp format_protocol("HTTP/1.0"), do: "HTTP/1.0"
  defp format_protocol("1.1"), do: "HTTP/1.1"
  defp format_protocol("1.0"), do: "HTTP/1.0"
  defp format_protocol(nil), do: "HTTP/1.1"
  defp format_protocol(protocol), do: protocol

  # An aborted row keeps the chip's pale amber. A 2xx is the overwhelming
  # majority and the uninteresting case, so it gets NO fill — an outlined badge
  # that reads like the method column, leaving the eye to land on the codes that
  # need attention. Everything else is filled.
  #
  # These name CSS classes rather than Badge variants: see .alternera-tbadge in the
  # colocated <style> block at the top of method_badge/1 for why the markup no
  # longer goes through <.badge>.
  defp status_badge_class(true, _code), do: "alternera-tbadge-aborted"
  defp status_badge_class(false, 0), do: "alternera-tbadge-danger"
  defp status_badge_class(false, code) when code in 200..299, do: "alternera-tbadge-natural"
  defp status_badge_class(false, code) when code in 300..399, do: "alternera-tbadge-info"
  defp status_badge_class(false, code) when code in 400..499, do: "alternera-tbadge-warning"

  defp status_badge_class(false, code) when is_integer(code) and code >= 500,
    do: "alternera-tbadge-danger"

  # No status recorded at all: a filled neutral badge, as Badge's
  # ("default", "natural") pair rendered it.
  defp status_badge_class(false, _code), do: "alternera-tbadge-natural-filled"

  defp format_status_code(0), do: "Failed"
  defp format_status_code(code), do: to_string(code)

  defp timezone_abbrev("UTC"), do: "UTC"

  defp timezone_abbrev(timezone) do
    case DateTime.now(timezone) do
      {:ok, dt} -> Calendar.strftime(dt, "%Z")
      {:error, _} -> timezone
    end
  end

  defp format_timestamp(nil, _timezone), do: "-"

  defp format_timestamp(timestamp, timezone) do
    case DateTime.shift_zone(timestamp, timezone) do
      {:ok, shifted} ->
        format_timestamp_with_usec(shifted)

      {:error, _} ->
        format_timestamp_with_usec(timestamp)
    end
  end

  defp format_timestamp_with_usec(%DateTime{microsecond: {usec, _}} = dt) when usec > 0 do
    Calendar.strftime(dt, "%Y-%m-%d %H:%M:%S") <>
      ".#{String.pad_leading(Integer.to_string(usec), 6, "0")}"
  end

  defp format_timestamp_with_usec(dt) do
    Calendar.strftime(dt, "%Y-%m-%d %H:%M:%S")
  end

  # The Timing section's Metadata lines: one per fact the row's metadata
  # sets, in a fixed order.
  defp metadata_lines(metadata) do
    [
      metadata_pipeline_time_line(complete_pipeline_time(metadata)),
      metadata_secrets_line(ExchangeMetadata.get(metadata, :secrets)),
      metadata_body_line(ExchangeMetadata.get(metadata, :body)),
      metadata_test_kind_line(ExchangeMetadata.get(metadata, :test_kind)),
      metadata_auth_renewal_line(ExchangeMetadata.get(metadata, :auth_renewal))
    ]
    |> Enum.reject(&is_nil/1)
  end

  # The upstream answered an Authorize step's token with a 401
  # (`Proxy.AuthRenewal`).
  defp metadata_auth_renewal_line(:renewed),
    do: "Auth token: renewed after a 401, request sent again"

  defp metadata_auth_renewal_line(:failed),
    do: "Auth token: rejected with a 401 and not renewed"

  defp metadata_auth_renewal_line(:unrenewable),
    do: "Auth token: rejected with a 401; the request could not be sent again, so not renewed"

  defp metadata_auth_renewal_line(_none), do: nil

  defp metadata_secrets_line([]), do: nil

  defp metadata_secrets_line(parts),
    do: "Secrets written to: " <> Enum.map_join(parts, ", ", &secret_part_label/1)

  defp secret_part_label(:url), do: "URL"
  defp secret_part_label(:request_headers), do: "request headers"
  defp secret_part_label(:request_body), do: "request body"
  defp secret_part_label(:response_headers), do: "response headers"
  defp secret_part_label(:response_body), do: "response body"
  defp secret_part_label(:variables), do: "variables"

  defp metadata_body_line([]), do: nil

  defp metadata_body_line(facts),
    do: "Body: " <> Enum.map_join(facts, ", ", &body_fact_label/1)

  defp body_fact_label(:request_held), do: "request held"
  defp body_fact_label(:request_streamed), do: "request streamed"
  defp body_fact_label(:response_held), do: "response held"
  defp body_fact_label(:response_streamed), do: "response streamed"
  defp body_fact_label(:spooled), do: "spooled to disk"

  defp metadata_pipeline_time_line(nil), do: nil

  defp metadata_pipeline_time_line(pieces),
    do: "Pipeline time: " <> pipeline_time_pieces_text(pieces, ", ")

  @doc """
  The row's `pipeline_time` (`ExchangeMetadata`): `%{match:, request:,
  response:}` in µs when a pipeline applied and the row was recorded with
  it, else nil (an older row, or metadata not loaded).
  """
  @spec pipeline_time_pieces(map()) :: %{atom() => non_neg_integer()} | nil
  def pipeline_time_pieces(exchange) when is_map(exchange) do
    case Map.get(exchange, :metadata) do
      %Ash.NotLoaded{} -> nil
      metadata -> complete_pipeline_time(metadata)
    end
  end

  # A `pipeline_time` with all three pieces, or nil.
  defp complete_pipeline_time(metadata) do
    case ExchangeMetadata.get(metadata, :pipeline_time) do
      %{match: match, request: request, response: response} = pieces
      when is_integer(match) and is_integer(request) and is_integer(response) ->
        pieces

      _ ->
        nil
    end
  end

  # The two halves the search sorts and filters on: match, and the
  # request and response phases together (`HttpExchange`'s
  # `pipeline_match_us` and `pipeline_execution_us`).
  defp pipeline_time_split(%{match: match, request: request, response: response}),
    do: %{match: match, execution: request + response}

  @doc """
  The badge's one number from `pipeline_time_pieces/1`: the pipelines' own
  time, without the part the steps spent waiting on calls outside the
  proxy, which is the called services'. `HttpExchange`'s `pipeline_time_us`,
  which the header sorts by, is the same rule in SQL; a live row never
  passes through it, so both exist and a test holds them equal.
  """
  @spec pipeline_time_total(map()) :: non_neg_integer()
  def pipeline_time_total(pieces),
    do: max(pipeline_time_sum(pieces) - outbound_us(pieces), 0)

  defp pipeline_time_sum(%{match: match, request: request, response: response}),
    do: match + request + response

  # `outbound`, 0 when absent (a row recorded before it) or not positive.
  defp outbound_us(pieces) do
    case Map.get(pieces, :outbound) do
      us when is_integer(us) and us > 0 -> us
      _none -> 0
    end
  end

  # `matching 5µs<sep>request 3µs<sep>response 2.89ms`, then
  # `<sep>of which outbound 2.5ms` when the steps waited on calls outside the
  # proxy: a part of request and response, not a fourth piece. Then
  # `<sep>12.3k reductions`, the steps' work count, when the row has it,
  # and, with `noted`, what of the steps' work ran outside the BEAM and is
  # not in that count; without it the caller draws the mark itself.
  defp pipeline_time_pieces_text(pieces, separator, noted \\ true) do
    Enum.map_join(
      [matching: pieces.match, request: pieces.request, response: pieces.response],
      separator,
      fn {label, us} -> "#{label} #{format_us(us)}" end
    ) <>
      outbound_text(Map.get(pieces, :outbound), separator) <>
      reductions_text(Map.get(pieces, :reductions), separator) <>
      if(noted, do: outside_note(pieces), else: "")
  end

  # The steps' work outside the BEAM (`pipeline_time.outside`), which the
  # reductions leave out: the mark's title, nil when there was none.
  defp pipeline_outside_title(pieces) do
    case Map.get(pieces, :outside) do
      [_ | _] = kinds -> OutsideMark.title(:steps, Map.get(pieces, :outside_us), kinds)
      _none -> nil
    end
  end

  defp outside_note(pieces) do
    case Map.get(pieces, :outside) do
      [_ | _] = kinds ->
        " (incomplete: #{format_us(Map.get(pieces, :outside_us) || 0)} ran outside the BEAM, " <>
          "#{Enum.join(kinds, ", ")})"

      _none ->
        ""
    end
  end

  defp reductions_text(n, separator) when is_integer(n) and n > 0,
    do: "#{separator}#{FormatHelpers.format_reductions(n)} reductions"

  defp reductions_text(_n, _separator), do: ""

  defp outbound_text(us, separator) when is_integer(us) and us > 0,
    do: "#{separator}of which outbound #{format_us(us)}"

  defp outbound_text(_us, _separator), do: ""

  # The tooltip's account of the badge's number when it leaves outbound
  # out: ` (38.38ms less 36.96ms outbound)`, so the match and execution
  # after it add up to the first number. Nothing when there was none.
  defp less_outbound_text(pieces) do
    case outbound_us(pieces) do
      0 ->
        ""

      us ->
        " (#{format_us(pipeline_time_sum(pieces))} less " <>
          "#{format_us(us)} outbound)"
    end
  end

  defp metadata_test_kind_line(nil), do: nil
  defp metadata_test_kind_line(kind), do: "Test: #{kind}"

  # The title of the Timing section's Test matching value.
  defp test_matching_mode_title(mode) do
    label =
      case to_string(mode || "") do
        "compiled" -> "compiled"
        "interpreted" -> "interpreted"
        "no_host_tests" -> "no host tests"
        _ -> nil
      end

    if label, do: "Mode: #{label}"
  end

  attr :exchange, :map, required: true

  defp body_sizes(assigns) do
    req_size = Map.get(assigns.exchange, :request_body_size, 0)
    resp_size = Map.get(assigns.exchange, :response_body_size, 0)
    status_code = Map.get(assigns.exchange, :status_code)

    # Feature 038: on an aborted row the response size is "what the client
    # got of what was promised" — delivered / advertised — whenever the
    # recorder counted delivered bytes. Completed rows are unchanged.
    partial_response =
      if completed?(assigns.exchange),
        do: nil,
        else: Map.get(assigns.exchange, :response_delivered_bytes)

    assigns =
      assigns
      |> assign(:req_size, req_size)
      |> assign(:req_truncated, Map.get(assigns.exchange, :request_is_truncated, false))
      |> assign(:req_decompressed, Map.get(assigns.exchange, :request_body_decompressed, false))
      |> assign(:resp_size, resp_size)
      |> assign(:resp_truncated, Map.get(assigns.exchange, :response_is_truncated, false))
      |> assign(
        :resp_decompressed,
        Map.get(assigns.exchange, :response_body_decompressed, false)
      )
      |> assign(:partial_response, partial_response)
      |> assign(:advertised, Map.get(assigns.exchange, :response_advertised_bytes))
      |> assign(
        :has_response,
        partial_response != nil || (status_code != nil && resp_size > 0)
      )

    ~H"""
    <div :if={@req_size == 0 && !@has_response}>-</div>
    <div
      :if={@req_size > 0 || @has_response}
      class="flex items-center gap-x-2 text-xs whitespace-nowrap"
    >
      <span :if={@req_size > 0}>
        <span class="text-gray-400">↑</span>
        {FormatHelpers.format_bytes(@req_size)}<span :if={@req_decompressed == true}> 🗜️</span>
        <span :if={@req_truncated}>
          ✂️
        </span>
      </span>
      <span :if={@has_response && is_nil(@partial_response)}>
        <span class="text-gray-400">↓</span>
        {FormatHelpers.format_bytes(@resp_size)}<span :if={@resp_decompressed == true}> 🗜️</span>
        <span :if={@resp_truncated}>
          ✂️
        </span>
      </span>
      <span
        :if={@partial_response}
        class="text-gray-500 dark:text-gray-400"
        title="Response bytes delivered to the client / bytes advertised by the response head"
      >
        <span class="text-gray-400">↓</span>
        {delivered_of_advertised(@partial_response, @advertised)}
      </span>
    </div>
    """
  end

  defp body_size_value(size, truncated, decompressed) do
    flags =
      Enum.filter(
        [decompressed == true && "stored decompressed", truncated == true && "truncated"],
        & &1
      )

    case flags do
      [] -> FormatHelpers.format_bytes(size)
      flags -> "#{FormatHelpers.format_bytes(size)} (#{Enum.join(flags, ", ")})"
    end
  end

  # The ref of one masked value of an exchange (or of one of its lists of
  # them), which its peek button names. The row and the record are the same.
  # The DOM id of a body pane under `dom_id_prefix`: nil without one, which
  # leaves `body_display/1` its own default (`body-<type>-<record id>`).
  defp prefixed_body_id("", _body_type, _exchange), do: nil

  defp prefixed_body_id(prefix, body_type, exchange),
    do: "#{prefix}body-#{body_type}-#{exchange.id}"

  defp http_peek_ref(exchange, field),
    do: MaskedValue.peek_ref("http", exchange.id, exchange.id, field)

  defp mask_sensitive_data_with_list(data, masking_enabled, mask_list, _type) when is_map(data) do
    # Masking follows the TENANT'S configured mask list only — a key is masked
    # iff the tenant listed it (case-insensitive). The built-in always-on
    # sensitive-key patterns are intentionally NOT applied: a tenant that
    # configures no masking sees its data in the clear (data is stored in full
    # regardless). Matches the replay modal's `masked_key?/3`.
    mask_value = DataMasker.mask_value()

    Enum.reduce(data, %{}, fn {key, value}, acc ->
      key_str = to_string(key)

      masked_value =
        if DataMasker.config_masked_key?(key_str, masking_enabled, mask_list) do
          mask_value
        else
          value
        end

      Map.put(acc, key, masked_value)
    end)
  end

  defp masked_value?(value) do
    value == DataMasker.mask_value()
  end

  @doc """
  CSS classes for a key/value list value: red monospace when it is the mask
  token, so a masked value is recognisable as one; nil otherwise, leaving
  the list's default grey. The `!` lets the red win over that grey. Shared
  with the WebSocket views.
  """
  def masked_value_class(value) do
    if masked_value?(value), do: "font-mono text-red-600! dark:text-red-400!"
  end

  # Helper to check if body fields are loaded (not NotLoaded structs)
  defp has_body_fields_loaded?(exchange) do
    # Check if at least one body field exists and is not NotLoaded
    # Check both request AND response body fields
    (Map.has_key?(exchange, :request_text_body) and
       not match?(%Ash.NotLoaded{}, Map.get(exchange, :request_text_body))) or
      (Map.has_key?(exchange, :request_binary_body) and
         not match?(%Ash.NotLoaded{}, Map.get(exchange, :request_binary_body))) or
      (Map.has_key?(exchange, :response_text_body) and
         not match?(%Ash.NotLoaded{}, Map.get(exchange, :response_text_body))) or
      (Map.has_key?(exchange, :response_binary_body) and
         not match?(%Ash.NotLoaded{}, Map.get(exchange, :response_binary_body)))
  end

  @doc """
  Strips the query string from a URL for display.

  Query parameters are rendered in their own "Query Parameters" section, where
  they go through `mask_sensitive_data_with_list/4` and honour the tenant's
  `mask_query_params` patterns. The URL itself is not masked, so showing the
  raw query string next to it leaks exactly the values the masking config was
  set up to hide (tokens, api keys, …). Strip it here so the masked section is
  the only place query params are shown.

  Everything from the first `?` on is dropped — a bare `?` with no query is
  dropped too, since it carries no information.

      iex> display_url("https://api.example.com/v1/x?token=secret")
      "https://api.example.com/v1/x"
  """
  def display_url(url) when is_binary(url) do
    case :binary.split(url, "?") do
      [base, _query] -> base
      [base] -> base
    end
  end

  def display_url(url), do: url

  # Helper function to normalize exchange data structure
  defp normalize_exchange_data(%{request: request, response: response, exchange: full_exchange}) do
    %{
      request: request,
      response: response,
      full_exchange: full_exchange,
      has_full_details: has_body_fields_loaded?(full_exchange)
    }
  end

  defp normalize_exchange_data(%{method: _, url: _} = full_exchange)
       when is_map_key(full_exchange, :request_text_body) or
              is_map_key(full_exchange, :request_binary_body) do
    %{
      request: build_request_from_full_exchange(full_exchange),
      response: build_response_from_full_exchange(full_exchange),
      full_exchange: full_exchange,
      has_full_details: has_body_fields_loaded?(full_exchange)
    }
  end

  defp normalize_exchange_data(exchange) do
    %{
      request: build_request_from_flat_exchange(exchange),
      response: build_response_from_flat_exchange(exchange),
      full_exchange: exchange,
      has_full_details: has_body_fields_loaded?(exchange)
    }
  end

  defp build_request_from_full_exchange(ex) do
    %{
      id: ex.id,
      method: ex.method,
      url: ex.url,
      requested_at: ex.requested_at,
      client_ip: ex.client_ip,
      user_agent: ex.user_agent,
      headers: ex.request_headers || %{},
      trailing_headers: Map.get(ex, :request_trailing_headers) || %{},
      dropped_headers: Map.get(ex, :dropped_request_headers),
      query_params: ex.query_params || %{},
      body_size: ex.request_body_size || 0,
      storage_type: ex.request_storage_type,
      is_truncated: ex.request_is_truncated || false,
      user: Map.get(ex, :user)
    }
  end

  defp build_response_from_full_exchange(%{status_code: nil}), do: nil

  defp build_response_from_full_exchange(ex) do
    %{
      id: ex.id,
      status_code: ex.status_code,
      response_time_us: ex.response_time_us,
      first_byte_response_time_us: Map.get(ex, :first_byte_response_time_us),
      request_body_received_us: Map.get(ex, :request_body_received_us),
      test_matching_time_us: loaded_or_nil(ex, :test_matching_time_us, & &1),
      test_matching_mode: loaded_or_nil(ex, :test_matching_mode, & &1),
      # The recorded facts the Timing section's Metadata field lists.
      metadata: loaded_or_nil(ex, :metadata, & &1),
      responded_at: ex.responded_at,
      headers: ex.response_headers || %{},
      trailing_headers: Map.get(ex, :response_trailing_headers) || %{},
      body_size: ex.response_body_size || 0,
      storage_type: ex.response_storage_type,
      is_truncated: ex.response_is_truncated || false,
      retry_count: ex.retry_count || 0
    }
  end

  defp build_request_from_flat_exchange(ex) do
    %{
      id: Map.get(ex, :id) || Ecto.UUID.generate(),
      method: Map.get(ex, :method, "GET"),
      url: Map.get(ex, :url, ""),
      requested_at: Map.get(ex, :requested_at),
      client_ip: Map.get(ex, :client_ip),
      user_agent: Map.get(ex, :user_agent),
      headers: Map.get(ex, :request_headers, %{}),
      trailing_headers: Map.get(ex, :request_trailing_headers, %{}),
      dropped_headers: Map.get(ex, :dropped_request_headers),
      query_params: Map.get(ex, :query_params, %{}),
      body_size: Map.get(ex, :request_body_size, 0),
      storage_type: Map.get(ex, :request_storage_type),
      is_truncated: Map.get(ex, :request_is_truncated, false),
      user: Map.get(ex, :user)
    }
  end

  defp build_response_from_flat_exchange(ex) do
    if Map.get(ex, :status_code) do
      %{
        id: Map.get(ex, :id),
        status_code: Map.get(ex, :status_code),
        response_time_us: Map.get(ex, :response_time_us),
        first_byte_response_time_us: Map.get(ex, :first_byte_response_time_us),
        request_body_received_us: Map.get(ex, :request_body_received_us),
        test_matching_time_us: loaded_or_nil(ex, :test_matching_time_us, & &1),
        test_matching_mode: loaded_or_nil(ex, :test_matching_mode, & &1),
        # The recorded facts the Timing section's Metadata field lists.
        metadata: loaded_or_nil(ex, :metadata, & &1),
        responded_at: Map.get(ex, :responded_at),
        headers: Map.get(ex, :response_headers, %{}),
        trailing_headers: Map.get(ex, :response_trailing_headers, %{}),
        body_size: Map.get(ex, :response_body_size, 0),
        storage_type: Map.get(ex, :response_storage_type),
        is_truncated: Map.get(ex, :response_is_truncated, false),
        retry_count: Map.get(ex, :retry_count, 0)
      }
    end
  end

  # Get the row ID for expanding - now just uses id directly.
  # Previously needed row_id fallback when pending/completed had different IDs.
  defp get_row_id_for_expand(%{id: id}), do: id
  defp get_row_id_for_expand(_), do: nil

  defp get_applied_pipeline_ids(%{applied_pipeline_ids: %Ash.NotLoaded{}}), do: []
  defp get_applied_pipeline_ids(%{applied_pipeline_ids: ids}) when is_list(ids), do: ids
  defp get_applied_pipeline_ids(_exchange), do: []

  defp get_applied_pipelines_info(exchange, tenant_id) do
    pipeline_ids = get_applied_pipeline_ids(exchange)
    # Get tenant_id from exchange if not provided
    tenant_id = tenant_id || Map.get(exchange, :tenant_id)
    Enum.map(pipeline_ids, &fetch_pipeline_info(&1, tenant_id))
  end

  defp fetch_pipeline_info(pipeline_id, tenant_id) do
    # Shared TTL cache (tenant-scoped key) to avoid repeated DB queries when
    # rendering exchange details; TTL bounds staleness after a pipeline is renamed.
    cache_key = {:pipeline_info, tenant_id, pipeline_id}

    case RecordCache.get(cache_key) do
      {:ok, pipeline_info} ->
        pipeline_info

      :miss ->
        case Pipeline.get_pipeline(pipeline_id,
               actor: Alternera.SystemActor.new(),
               tenant: tenant_id
             ) do
          {:ok, pipeline} ->
            pipeline_info = %{
              id: pipeline_id,
              name: pipeline.name,
              description: pipeline.description,
              tenant_id: pipeline.tenant_id
            }

            RecordCache.put(cache_key, pipeline_info, Defaults.monitor_record_cache_ttl_ms())

          {:error, error} ->
            # A deleted pipeline keeps the name its versions last recorded;
            # the id is the fallback when none does.
            Logger.warning(
              "Pipeline not found when loading exchange details: pipeline_id=#{pipeline_id}, error=#{inspect(error)}"
            )

            pipeline_info = %{
              id: nil,
              deleted_id: pipeline_id,
              name:
                DeletedNames.last_name(pipeline_id, tenant_id) ||
                  "Pipeline #{String.slice(pipeline_id, 0, 8)}...",
              description: nil
            }

            # A deleted pipeline stays deleted: cache it like a found one, so
            # an open row does not query its versions on every render.
            if not_found?(error),
              do:
                RecordCache.put(cache_key, pipeline_info, Defaults.monitor_record_cache_ttl_ms()),
              else: pipeline_info
        end
    end
  end

  # The innermost pipeline of the cascade that still exists, as
  # `PipelineExecutionComponents.edit_target_execution/1` picks it:
  # `applied_pipeline_ids` is in the order they ran (the engine numbers
  # `pipeline_order` over the same list), so the last is the innermost.
  defp innermost_pipeline_info(pipelines_info),
    do: pipelines_info |> Enum.filter(& &1.id) |> List.last()

  # What opens the Pipeline Executions modal is called.
  defp steps_link_label(nil), do: "Show"
  defp steps_link_label(_flow_pipeline), do: "All steps"

  # The flow options of an applied pipeline's Show, nil when it has none: on
  # Executions for a pipeline that still exists, else at the revision the
  # exchange recorded, read from the versions in the exchange's tenant.
  defp applied_pipeline_flow(%{id: id} = pipeline_info, _exchange) when not is_nil(id),
    do: [tenant_id: Map.get(pipeline_info, :tenant_id), tab: :executions]

  defp applied_pipeline_flow(%{revision: revision}, exchange) when not is_nil(revision),
    do: [revision: revision, tenant_id: Map.get(exchange, :tenant_id)]

  defp applied_pipeline_flow(_pipeline_info, _exchange), do: nil

  defp applied_pipeline_show_title(%{id: id}) when not is_nil(id),
    do: "The pipeline, on this exchange's execution"

  defp applied_pipeline_show_title(%{revision: revision}),
    do: "The pipeline as it ran on this exchange (revision #{revision})"

  # The id an applied pipeline row shows: the live pipeline's, else the
  # deleted one's.
  defp applied_pipeline_id(pipeline_info),
    do: pipeline_info.id || Map.get(pipeline_info, :deleted_id)

  defp not_found?(%Ash.Error.Invalid{errors: errors}),
    do: Enum.any?(errors, &match?(%Ash.Error.Query.NotFound{}, &1))

  defp not_found?(%Ash.Error.Query.NotFound{}), do: true
  defp not_found?(_error), do: false

  # Helper functions to check for body content in HttpExchange
  # Note: We check metadata fields (storage_type and body_size) which are always loaded,
  # instead of the actual body content which may not be loaded in initial queries.
  defp has_request_body?(exchange) when is_map(exchange) do
    storage_type = Map.get(exchange, :request_storage_type)
    body_size = Map.get(exchange, :request_body_size, 0) || 0

    case storage_type do
      type when type in [:inline_text, :inline_binary] ->
        body_size > 0

      :file ->
        is_binary(Map.get(exchange, :request_body_file_path)) and body_size > 0

      _ ->
        false
    end
  end

  @doc "Whether the exchange stored a response body of its own (the one before the pipelines)."
  @spec has_response_body?(map() | nil) :: boolean()
  def has_response_body?(exchange) when is_map(exchange) do
    storage_type = Map.get(exchange, :response_storage_type)
    body_size = Map.get(exchange, :response_body_size, 0) || 0

    case storage_type do
      type when type in [:inline_text, :inline_binary] ->
        body_size > 0

      :file ->
        is_binary(Map.get(exchange, :response_body_file_path)) and body_size > 0

      _ ->
        false
    end
  end

  def has_response_body?(_), do: false

  @doc """
  Renders a badge indicating whether pipelines were applied to the exchange.
  """
  attr :dom_prefix, :string,
    default: "",
    doc: "goes before every DOM id, for a second one on the page"

  attr :pipelines_applied, :boolean, required: true
  attr :pipeline_mode, :atom, default: nil

  attr :pipeline_time, :integer,
    default: nil,
    doc: "the request-head pass (`pipeline_evaluation_time_us`), shown when no pieces are"

  attr :pipeline_time_pieces, :map,
    default: nil,
    doc:
      "`pipeline_time_pieces/1`: when set, the badge shows their sum less outbound and the " <>
        "title names match and execution"

  attr :compiled_pipelines_version, :integer, default: nil
  attr :exchange_id, :string, default: nil
  attr :target, :any, default: nil
  attr :compact, :boolean, default: false, doc: "smaller, beside outcome pills"

  def pipelines_applied_badge(assigns) do
    pieces = assigns.pipeline_time_pieces

    assigns =
      assigns
      |> assign(
        :shown_time,
        if(pieces, do: pipeline_time_total(pieces), else: assigns.pipeline_time)
      )
      |> assign(
        :title,
        pipeline_mode_title(assigns.pipeline_mode, assigns.compiled_pipelines_version, pieces)
      )

    ~H"""
    <%= if @pipelines_applied do %>
      <div class="flex items-center gap-1 text-xs">
        <%!-- Opens what the expanded row's Show does, the innermost pipeline's
             flow on this exchange's execution. A row holds no pipeline: which
             of them still exists takes a read, so the page resolves it on the
             click (`PipelineExecutionsLink.open_flow/4`, which falls back to
             the executions), and the row sends only the exchange's id, no key
             for the Workbench's hook to catch. Being the closest phx-click
             binding, it does not bubble into the row's toggle_expand
             (data-no-expand only guards client-side mode). --%>
        <button
          type="button"
          id={"#{@dom_prefix}pipelines-badge-#{@exchange_id}"}
          phx-click="show_exchange_pipeline"
          phx-value-exchange-id={@exchange_id}
          phx-target={@target}
          data-no-expand="true"
          class={[
            "alternera-pill alternera-pill-round gap-1 transition-colors",
            if(@compact,
              do: "px-1 py-0 text-[10px] leading-tight",
              else: "px-1.5 py-0.5"
            ),
            @pipeline_mode == :compiled &&
              "alternera-pill-green hover:bg-green-200 dark:hover:bg-green-900/50",
            @pipeline_mode == :interpreted &&
              "alternera-pill-blue hover:bg-blue-200 dark:hover:bg-blue-900/50",
            @pipeline_mode == nil &&
              "alternera-pill-gray hover:bg-gray-200 dark:hover:bg-gray-700"
          ]}
          title={@title}
        >
          <.icon name="hero-cog-8-tooth" class="w-3 h-3" />
          <span :if={@shown_time}>{format_us(@shown_time)}</span>
        </button>
      </div>
    <% end %>
    """
  end

  defp pipeline_head_time_explanation, do: @pipeline_head_time_explanation
  defp pipeline_time_explanation, do: @pipeline_time_explanation

  # Tooltip for the table badge. With the row's `pipeline_time` pieces the
  # badge shows their sum less outbound, and the tooltip names match and
  # execution and the execution's phases: `Pipelines 2.9ms: match 5µs,
  # execution 2.89ms (request 3µs, response 2.89ms)`, or with outbound
  # `Pipelines 400µs (2.9ms less 2.5ms outbound): match 5µs, execution
  # 2.89ms (…)`. Without them (a row
  # recorded before the metadata) the badge shows
  # `pipeline_evaluation_time_us`, the request-head pass only — host check,
  # pipeline-list lookup (interpreted only), mode resolution, matching and
  # the steps that run on the request head — and the tooltip says so: body
  # steps and response-side steps are not in it; their `time_us` is in the
  # pipeline executions.
  defp pipeline_mode_title(mode, version, pieces) do
    mode = normalize_pipeline_mode(mode)
    parts = []

    # Handle Ash.NotLoaded and other non-atom values gracefully
    parts =
      case mode do
        mode when is_atom(mode) and not is_nil(mode) ->
          ["Mode: #{pipeline_mode_label(mode)}" | parts]

        _ ->
          parts
      end

    parts = if version, do: ["Version: v#{version}" | parts], else: parts

    time_part =
      if pieces do
        split = pipeline_time_split(pieces)

        "Pipelines #{format_us(pipeline_time_total(pieces))}" <>
          less_outbound_text(pieces) <>
          ": " <>
          "match #{format_us(split.match)}, execution " <>
          "#{format_us(split.execution)} (request " <>
          "#{format_us(pieces.request)}, response " <>
          "#{format_us(pieces.response)})"
      else
        @pipeline_head_time_explanation
      end

    parts = [time_part | parts]

    parts |> Enum.reverse() |> Enum.join(" · ")
  end

  @doc """
  An exchange's `pipeline_evaluation_mode` in one vocabulary. Exchanges
  recorded before pipelines replaced routing rules carry `:no_host_rules`;
  newer ones `:no_host_pipelines`. Both mean that no pipeline names the
  request's host, and both read as `:no_host_pipelines`. A mode that arrives
  as a string (a JSON round trip) becomes its atom when it is a known one.
  """
  @spec normalize_pipeline_mode(term()) :: atom() | nil
  def normalize_pipeline_mode(mode) when mode in [:no_host_rules, "no_host_rules"],
    do: :no_host_pipelines

  def normalize_pipeline_mode(mode)
      when mode in [
             "compiled",
             "interpreted",
             "interpreted_cached",
             "no_host_pipelines",
             "api_access"
           ],
      do: String.to_existing_atom(mode)

  def normalize_pipeline_mode(mode) when is_atom(mode), do: mode
  def normalize_pipeline_mode(_mode), do: nil

  @doc "The label of a pipeline evaluation mode (`normalize_pipeline_mode/1` first)."
  @spec pipeline_mode_label(term()) :: String.t()
  def pipeline_mode_label(mode) do
    case normalize_pipeline_mode(mode) do
      :no_host_pipelines -> "No pipeline for this host"
      :interpreted_cached -> "Interpreted (cached)"
      :api_access -> "Refused by API access"
      nil -> "Unknown"
      other -> other |> to_string() |> String.capitalize()
    end
  end

  @doc """
  The Transport group's sentence on what the upstream did, or nil when a
  pipeline or a mock explains it (the Pipelines and Test Execution groups
  say so): it answered, it failed, or the proxy refused before the dial.
  """
  @spec transport_upstream_text(map()) :: String.t() | nil
  def transport_upstream_text(exchange) do
    case Map.get(exchange, :upstream) do
      "called" ->
        "The upstream answered."

      "failed" ->
        "The upstream failed; Termination says how."

      "not_called" ->
        if refused?(exchange),
          do: "The proxy refused the request before contacting the upstream."

      _other ->
        nil
    end
  end

  defp refused?(exchange),
    do: exchange |> Map.get(:termination) |> normalize_termination() == :proxy_refused

  @doc """
  Whether a pipeline decided what happened to the upstream: it answered on
  the request (or failed it with nothing answering, or a mock answered in
  its place) or replaced the upstream's response. Then the Pipelines group's outcome sentence says so,
  with the Replaced pill for a replaced response.
  """
  @spec pipeline_upstream?(map()) :: boolean()
  def pipeline_upstream?(exchange) do
    case Map.get(exchange, :upstream) do
      "replaced" ->
        true

      # A mock that answered in a pipeline's place (`answered_by: "mock"`)
      # is a test that executed, and still the pipeline's answer it replaced.
      "not_called" ->
        Map.get(exchange, :pipelines_applied, false) == true and
          (not Map.get(exchange, :test_executed, false) or
             Map.get(exchange, :answered_by) == "mock") and not refused?(exchange)

      _other ->
        false
    end
  end

  @doc """
  The Pipelines group's outcome: what a pipeline did to the upstream and
  whether On error ran, naming the pipeline and the step from the
  executions' stop (`:pipeline_stop`, `ExchangePipelineChanges.stop/1`) and
  `pipelines_info` (`%{id, name}`). A list of segments for
  `outcome_sentence/1` to draw (`{:text, s}`, `{:pipeline, name}`,
  `{:step, id}`, `{:failure, label, detail}`), or nil when no pipeline did
  either.
  """
  @spec pipeline_outcome(map(), [map()]) :: [tuple()] | nil
  def pipeline_outcome(exchange, pipelines_info) do
    stop = Map.get(exchange, :pipeline_stop) || %{}
    names = Map.new(pipelines_info, &{to_string(&1.id), &1.name})

    case upstream_outcome(exchange, stop, names) ++ on_error_outcome(exchange, stop, names) do
      [] -> nil
      segments -> segments
    end
  end

  @doc "`pipeline_outcome/2` as plain text."
  @spec pipeline_outcome_text(map(), [map()]) :: String.t() | nil
  def pipeline_outcome_text(exchange, pipelines_info) do
    case pipeline_outcome(exchange, pipelines_info) do
      nil -> nil
      segments -> Enum.map_join(segments, &segment_text/1)
    end
  end

  defp segment_text({:text, text}), do: text
  defp segment_text({:pipeline, name}), do: name
  defp segment_text({:step, id}), do: id
  defp segment_text({:failure, label, nil}), do: label
  defp segment_text({:failure, label, detail}), do: "#{label} (#{detail})"

  attr :id, :string, required: true
  attr :segments, :list, required: true

  # The outcome sentence: pipeline names stand out, step ids are code and
  # the error is a pill, red for an upstream failure. Built as one escaped
  # run of markup, so no template whitespace falls between the segments.
  defp outcome_sentence(assigns) do
    ~H"""
    <span id={@id} class="text-xs text-gray-500 dark:text-gray-300">{outcome_markup(@segments)}</span>
    """
  end

  defp outcome_markup(segments), do: {:safe, Enum.map(segments, &segment_markup/1)}

  defp segment_markup({:text, text}), do: escape(text)

  defp segment_markup({:pipeline, name}),
    do: [~s(<span class="font-medium text-gray-700 dark:text-gray-200">), escape(name), "</span>"]

  defp segment_markup({:step, id}),
    do: [~s(<code class="font-mono text-gray-700 dark:text-gray-200">), escape(id), "</code>"]

  defp segment_markup({:failure, label, detail}) do
    colours =
      if label == "upstream failure",
        do: "alternera-pill-red",
        else: "alternera-pill-amber"

    [
      ~s(<span data-outcome-failure="),
      escape(label),
      ~s(" class="inline-flex items-center px-1.5 py-0.5 rounded-full text-[10px] leading-tight font-medium ),
      colours,
      ~s(">),
      escape(label),
      "</span>",
      if(detail, do: [" (", escape(detail), ")"], else: [])
    ]
  end

  defp escape(value),
    do: value |> to_string() |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()

  defp upstream_outcome(exchange, stop, names) do
    answered = stop_value(stop, :answered_by)

    cond do
      not pipeline_upstream?(exchange) ->
        []

      Map.get(exchange, :upstream) == "replaced" ->
        [{:text, "The upstream answered and "}] ++
          who(answered, names) ++ [{:text, " replaced its response."}]

      # On error's own sentence (`on_error_outcome/3`) says what happened.
      Map.get(exchange, :on_error) in ["answered", "ran"] ->
        []

      Map.get(exchange, :answered_by) == "pipeline" ->
        [{:text, "Answered on the request by "}] ++
          who(answered, names) ++ [{:text, "."}]

      # A mock with `answer_over_pipeline` on answered in a pipeline's place
      # (spec 067 FR-061).
      Map.get(exchange, :answered_by) == "mock" ->
        [{:text, "Answered on the request by a mock, in place of the answer of "}] ++
          who(stop_value(stop, :replaced_answer_of), names) ++ [{:text, "."}]

      # A response cache's hit (spec 062 S3): the stored response, no call.
      Map.get(exchange, :answered_by) == "cache" ->
        [{:text, "Answered from the response cache of "}] ++
          who(answered, names) ++ [{:text, "; the upstream was not called."}]

      true ->
        capitalize_first(failure(stop)) ++
          [{:text, " and nothing answered, so the proxy answered 502."}]
    end
  end

  defp on_error_outcome(exchange, stop, names) do
    handler = pipeline_name(stop_value(stop, :handled_by), names)
    error = error_segments(stop_value(stop, :error), Map.get(exchange, :upstream))

    case Map.get(exchange, :on_error) do
      "answered" ->
        step = stop |> stop_value(:answered_by) |> stop_value(:step_id)

        [{:text, "On error of "}, handler, {:text, " answered "}] ++
          error ++
          if(step, do: [{:text, " with step "}, {:step, step}], else: []) ++ [{:text, "."}]

      "ran" ->
        [{:text, "On error of "}] ++
          handlers_segments(stop, handler, names) ++
          [{:text, " ran on "}] ++
          error ++ [{:text, " and did not answer, so the error stood."}]

      _other ->
        []
    end
  end

  # Every pipeline whose On error ran (`handlers`, in order), joined; the
  # one handler named when the summary does not list them.
  defp handlers_segments(stop, handler, names) do
    case List.wrap(stop_value(stop, :handlers)) do
      [] ->
        [handler]

      handlers ->
        handlers
        |> Enum.map(&pipeline_name(&1, names))
        |> Enum.intersperse({:text, ", "})
    end
  end

  defp who(answered, names) do
    pipeline = pipeline_name(stop_value(answered, :pipeline_id), names)

    case stop_value(answered, :step_id) do
      nil -> [pipeline]
      step -> [{:text, "step "}, {:step, step}, {:text, " of "}, pipeline]
    end
  end

  defp pipeline_name(nil, _names), do: {:text, "a pipeline"}
  defp pipeline_name(id, names), do: {:pipeline, Map.get(names, to_string(id), "pipeline #{id}")}

  defp error_segments(error, upstream) do
    label = if upstream == "failed", do: "upstream failure", else: "error"
    detail = [stop_value(error, :type), stop_value(error, :message)] |> Enum.reject(&is_nil/1)
    detail = if detail == [], do: nil, else: Enum.join(detail, ": ")

    case stop_value(error, :step_id) do
      nil ->
        [{:text, "the "}, {:failure, label, detail}]

      step ->
        [{:text, "the "}, {:failure, label, nil}, {:text, " from step "}, {:step, step}] ++
          detail_text(detail)
    end
  end

  defp detail_text(nil), do: []
  defp detail_text(detail), do: [{:text, " (#{detail})"}]

  defp failure(stop) do
    case stop_value(stop, :error) do
      nil ->
        [{:text, "a step failed"}]

      error ->
        [{:text, "step "}, {:step, stop_value(error, :step_id) || "?"}, {:text, " failed ("}] ++
          [{:text, "#{stop_value(error, :type)})"}]
    end
  end

  # The segments with their first text capitalised, to open a sentence.
  defp capitalize_first([{:text, text} | rest]), do: [{:text, upcase_first(text)} | rest]
  defp capitalize_first(segments), do: segments

  defp upcase_first(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest
  defp upcase_first(text), do: text

  # Summaries come back from jsonb with string keys.
  defp stop_value(nil, _key), do: nil

  defp stop_value(map, key) when is_map(map),
    do: Map.get(map, key) || Map.get(map, to_string(key))

  defp stop_value(_other, _key), do: nil

  @doc """
  Whether an exchange has an outcome pill to show (`upstream_badge/1`):
  an upstream that failed or whose response a pipeline replaced, or an On
  error that ran. An upstream that was not called has no pill: on an
  answer-only site there is no upstream at all, and the Pipelines group's
  outcome sentence says who answered.
  """
  @spec outcome_pills?(map()) :: boolean()
  def outcome_pills?(exchange), do: outcome_pill_count(exchange) > 0

  @doc """
  Whether the monitor's Pipelines cell shows the outcome pills: only when a
  pipeline ran (applied, or its On error ran). A mock answering, or an
  upstream failing with no pipeline involved, leaves the cell blank; the
  Test and Status columns already say so.
  """
  @spec pipeline_outcome_pills?(map()) :: boolean()
  def pipeline_outcome_pills?(exchange) do
    pipeline_ran? =
      Map.get(exchange, :pipelines_applied, false) == true or
        Map.get(exchange, :on_error) in ["answered", "ran"]

    pipeline_ran? and outcome_pills?(exchange)
  end

  @doc """
  Whether the Pipelines cell holds three items or more (the timing badge and
  two pills, the Simulated one counted), when they are drawn compact to fit
  the row.
  """
  @spec pipelines_cell_compact?(map()) :: boolean()
  def pipelines_cell_compact?(exchange),
    do: Map.get(exchange, :pipelines_applied, false) == true and cell_pill_count(exchange) >= 2

  defp cell_pill_count(exchange) do
    fact = ExchangeMetadata.get(Map.get(exchange, :metadata), :simulation)
    simulated? = simulated_words(fact, Map.get(exchange, :simulation_run_id)) != nil
    outcome_pill_count(exchange) + if(simulated?, do: 1, else: 0)
  end

  @doc """
  The pill of a call that ran a request's draft or what is saved rather than
  Live, or whose `Alternera-Draft` header was refused
  (`Proxy.DraftCall.recorded/1`). Nothing for every other exchange. Written
  out, as `upstream_badge/1` is, because it renders in stream rows.
  """
  attr :dom_prefix, :string,
    default: "",
    doc: "goes before every DOM id, for a second one on the page"

  attr :draft, :map, default: nil
  attr :exchange_id, :string, default: nil

  def draft_pill(assigns) do
    ~H"""
    <%= cond do %>
      <% draft_words(@draft) == nil -> %>
      <% draft_refusal(@draft) -> %>
        <span
          id={"#{@dom_prefix}draft-pill-#{@exchange_id}"}
          class="alternera-pill alternera-pill-orange px-1 py-0 text-[10px] leading-tight whitespace-nowrap"
          title={draft_words(@draft)}
        >
          Draft refused
        </span>
      <% true -> %>
        <span
          id={"#{@dom_prefix}draft-pill-#{@exchange_id}"}
          class="alternera-pill alternera-pill-purple px-1 py-0 text-[10px] leading-tight whitespace-nowrap"
          title={"#{draft_words(@draft)} ran, not what is live"}
        >
          {draft_words(@draft)}
        </span>
    <% end %>
    """
  end

  @doc "What `draft` (`Proxy.DraftCall.recorded/1`) says ran, in words; nil when Live did."
  @spec draft_words(map() | nil) :: String.t() | nil
  def draft_words(nil), do: nil

  def draft_words(draft) do
    cond do
      reason = draft_refusal(draft) -> "Alternera-Draft refused: #{reason}"
      draft[:ran] == "saved" -> "Last saved version"
      draft[:ran] == "draft" -> "Draft of #{draft[:reference]}"
      true -> nil
    end
  end

  defp draft_refusal(draft), do: draft[:refused]

  @doc """
  The pill of an exchange of a simulation run: the request the run sent, or a
  call one of its requests led to, which its title says (`simulated_words/2`).
  Nothing for ordinary traffic. Written out, as `draft_pill/1` is.
  """
  attr :dom_prefix, :string,
    default: "",
    doc: "goes before every DOM id, for a second one on the page"

  attr :simulation, :map, default: nil
  attr :run_id, :string, default: nil
  attr :exchange_id, :string, default: nil

  def simulated_pill(assigns) do
    ~H"""
    <span
      :if={simulated_words(@simulation, @run_id)}
      id={"#{@dom_prefix}simulated-pill-#{@exchange_id}"}
      class="alternera-pill alternera-pill-teal px-1 py-0 text-[10px] leading-tight whitespace-nowrap"
      title={simulated_words(@simulation, @run_id)}
    >
      Simulated
    </span>
    """
  end

  @doc """
  How an exchange belongs to a simulation run, in words, from its
  `simulation` fact (`Proxy.Simulated.recorded/1`); nil for ordinary traffic.
  A request still waiting for its answer has only the run's id.
  """
  @spec simulated_words(map() | nil, String.t() | nil) :: String.t() | nil
  def simulated_words(%{sent: true}, _run_id), do: "Sent by a simulation run"

  def simulated_words(%{sent: false}, _run_id),
    do: "A call that a simulation run's request led to"

  def simulated_words(_fact, run_id) when is_binary(run_id), do: "Part of a simulation run"
  # Nil, or not loaded: the Search table's rows leave the column out.
  def simulated_words(_fact, _none), do: nil

  @doc "Whether `upstream_badge/1` draws a pill for this `upstream` value."
  @spec upstream_pill?(term()) :: boolean()
  def upstream_pill?(upstream), do: upstream in ["failed", "replaced"]

  defp outcome_pill_count(exchange) do
    Enum.count(
      [
        upstream_pill?(Map.get(exchange, :upstream)),
        Map.get(exchange, :on_error) in ["answered", "ran"]
      ],
      & &1
    )
  end

  @doc """
  Small badges for what is not the plain case: what happened to the
  upstream (`http_exchanges.upstream`) when it failed or a pipeline
  replaced its response, and whether a pipeline's On error ran
  (`on_error`). Nothing for an upstream that answered or was not called,
  with no On error. In the Pipelines column they sit under
  the timing badge, which goes compact beside them. One span per value with
  its words and colours written out: they render in stream rows, where a
  computed class or an `<.icon>` would be re-sent for every row.
  """
  attr :upstream, :string, default: nil
  attr :on_error, :string, default: nil
  attr :exchange_id, :string, default: nil
  attr :compact, :boolean, default: false, doc: "less vertical padding, beside the timing badge"

  # Stacked. Compact pills get one pixel of vertical padding instead of two.
  # Both wrappers are written out, template statics rather than a computed
  # class: they render in stream rows.
  def upstream_badge(assigns) do
    ~H"""
    <span :if={@compact} class="inline-flex flex-col items-start gap-px [&>*]:py-px">
      <.outcome_pills upstream={@upstream} on_error={@on_error} exchange_id={@exchange_id} />
    </span>
    <span :if={!@compact} class="inline-flex flex-col items-start gap-0.5">
      <.outcome_pills upstream={@upstream} on_error={@on_error} exchange_id={@exchange_id} />
    </span>
    """
  end

  attr :upstream, :string, default: nil
  attr :on_error, :string, default: nil
  attr :exchange_id, :string, default: nil

  defp outcome_pills(assigns) do
    ~H"""
    <span
      :if={@upstream == "failed"}
      id={@exchange_id && "upstream-#{@exchange_id}"}
      data-upstream="failed"
      title="The upstream failed: unreachable, timed out, reset or closed"
      class="alternera-pill alternera-pill-round alternera-pill-red px-1 text-[10px] leading-tight"
    >
      Upstream failed
    </span>
    <span
      :if={@upstream == "replaced"}
      id={@exchange_id && "upstream-#{@exchange_id}"}
      data-upstream="replaced"
      title="The upstream answered and a pipeline replaced its response"
      class="alternera-pill alternera-pill-round alternera-pill-indigo px-1 text-[10px] leading-tight"
    >
      Replaced
    </span>
    <span
      :if={@on_error == "answered"}
      id={@exchange_id && "on-error-#{@exchange_id}"}
      data-on-error="answered"
      title="A pipeline's On error ran and answered the error"
      class="alternera-pill alternera-pill-round alternera-pill-amber px-1 text-[10px] leading-tight"
    >
      On error
    </span>
    <span
      :if={@on_error == "ran"}
      id={@exchange_id && "on-error-#{@exchange_id}"}
      data-on-error="ran"
      title="A pipeline's On error ran and did not answer: the error stood"
      class="alternera-pill alternera-pill-round alternera-pill-amber px-1 text-[10px] leading-tight"
    >
      On error ran
    </span>
    """
  end

  @doc """
  Renders a badge indicating if a test/mock was executed for this exchange.

  Colour carries the outcome:

    * green  — assertions passed, or a mock served with nothing to complain
      about. A row whose execution is not loaded (a fresh row streams in
      before its execution is written) is green too when the exchange does
      not flag a failed assertion, so it does not change colour later.
    * red    — spy assertions failed (the request went upstream and the result
      was wrong)
    * orange — mock SERVED but its request assertions failed. The response the
      client got is still the mock's; the request just didn't look like the one
      the mock was recorded from. Distinct from red on purpose: nothing failed
      to happen, so it must not read like a spy failure.
    * yellow — the execution itself errored
  """
  attr :test_executed, :boolean, required: true
  attr :test_id, :string, default: nil
  attr :test_execution_id, :string, default: nil
  attr :exchange_id, :string, default: nil
  attr :tenant_id, :string, default: nil
  attr :test_assertion_failed, :boolean, default: false

  attr :test_kind, :atom,
    default: nil,
    doc: """
    `:mock` or `:spy`, from the row's metadata (`ExchangeMetadata`), when it
    was recorded with it. It names the badge's kind without loading the test.
    """

  attr :show_details, :boolean, default: true
  attr :return_to, :string, default: nil

  def test_executed_badge(assigns) do
    {test, test_execution} =
      if assigns.show_details && assigns.tenant_id do
        test = load_test(assigns.test_executed, assigns.test_id, assigns.tenant_id)

        # The execution is drawn only beside its test (`if @test` below), so
        # a row that ran no test reads none: this used to cost every row of
        # the table a `test_executions` read per render.
        test_execution =
          if test,
            do:
              load_test_execution(
                assigns.test_execution_id,
                assigns[:exchange_id],
                assigns.tenant_id
              )

        {test, test_execution}
      else
        {nil, nil}
      end

    assigns =
      assigns
      |> assign(:test, test)
      |> assign(:test_execution, test_execution)
      |> assign(:kind, assigns.test_kind || (test && test.type))

    ~H"""
    <%= if @test_executed && @test_id && is_binary(@test_id) do %>
      <%= if @test do %>
        <%!-- Live view with full details --%>
        <%!-- What the badge opens in the Workbench, when it is on: the
             execution, else the test's editor (`AlterneraWeb.Workbench`). --%>
        <% workbench_item =
          if @test_execution,
            do: "test-execution:#{@test_execution.id}",
            else: "test:#{@test_id}" %>
        <%= if @test_execution && @test_execution.execution_result do %>
          <%!-- Test with execution result --%>
          <div class="flex flex-col gap-0.5 text-xs">
            <%!-- A click opens the execution as a Workbench tab
                  (`item_link`). --%>
            <.item_link
              data-no-expand="true"
              item={"test-execution:#{@test_execution.id}"}
              phx-click={%JS{}}
              class={[
                "inline-flex items-center px-2 py-0.5 rounded-full font-medium transition-colors",
                test_result_badge_classes(@kind, @test_execution.execution_result)
              ]}
              title={test_result_badge_title(@kind, @test_execution.execution_result)}
            >
              <.icon
                name={test_result_badge_icon(@kind, @test_execution.execution_result)}
                class="w-3 h-3 mr-1"
              />
              {String.capitalize(to_string(@kind))}
            </.item_link>
          </div>
        <% else %>
          <%!-- Test with assertion failure but no execution loaded --%>
          <%= if @test_assertion_failed do %>
            <div class="flex flex-col gap-0.5 text-xs">
              <.item_link
                data-no-expand="true"
                item={workbench_item}
                phx-click={%JS{}}
                class={[
                  "inline-flex items-center px-2 py-0.5 rounded-full font-medium transition-colors",
                  test_result_badge_classes(@kind, :failure)
                ]}
                title={test_result_badge_title(@kind, :failure)}
              >
                <.icon name={test_result_badge_icon(@kind, :failure)} class="w-3 h-3 mr-1" />
                {String.capitalize(to_string(@kind))}
              </.item_link>
            </div>
          <% else %>
            <%!-- No execution loaded yet: a fresh row usually streams in
                 before its execution is written. The exchange records whether
                 assertions failed, so a row without the flag passed; it gets
                 the same green pill the loaded execution gives it later. --%>
            <div class="flex flex-col gap-0.5 text-xs">
              <.item_link
                data-no-expand="true"
                item={workbench_item}
                phx-click={%JS{}}
                class={[
                  "inline-flex items-center px-2 py-0.5 rounded-full font-medium transition-colors",
                  test_result_badge_classes(@kind, :success)
                ]}
                title={test_result_badge_title(@kind, :success)}
              >
                <.icon name={test_result_badge_icon(@kind, :success)} class="w-3 h-3 mr-1" />
                {String.capitalize(to_string(@kind))}
              </.item_link>
            </div>
          <% end %>
        <% end %>
      <% else %>
        <%!-- Search view - simple indicator without loading details.
             This branch deliberately does not load the test. The row's
             metadata names the kind when the row was recorded with it: a mock
             with failed assertions was still SERVED (orange, the beaker), a
             spy with failed assertions failed (the solid red pill). A row
             recorded without it cannot tell a mock from a spy, so orange says
             "assertions failed" without claiming which — red there would
             report a mock that answered correctly as a failure. --%>
        <div class="flex flex-col gap-0.5 text-xs">
          <span
            id={@exchange_id && "test-badge-#{@exchange_id}"}
            class={[
              "inline-flex items-center px-2 py-0.5 rounded-full font-medium",
              search_test_badge_classes(@test_kind, @test_assertion_failed)
            ]}
            title={search_test_badge_title(@test_kind, @test_assertion_failed)}
          >
            <.icon
              name={search_test_badge_icon(@test_kind, @test_assertion_failed)}
              class="w-3 h-3 mr-1"
            /> {search_test_badge_label(@test_kind)}
          </span>
        </div>
      <% end %>
    <% end %>
    """
  end

  # Rows written before the executor flattened map-shaped failure reasons still
  # carry `%{reason:, expected:, actual:}` in their jsonb — rendering that map
  # in HEEx raises. Reduce it to its message here so old executions stay
  # readable.
  defp assertion_reason_text(reason) when is_binary(reason), do: reason

  defp assertion_reason_text(reason) when is_map(reason) do
    Map.get(reason, "reason") || Map.get(reason, :reason) || inspect(reason)
  end

  defp assertion_reason_text(nil), do: nil
  defp assertion_reason_text(other), do: inspect(other)

  # A mock that SERVED with failing request assertions is not a failure — the
  # client got the mock's response. Orange says "answered, but the request
  # didn't look like the recorded one"; red stays reserved for a spy whose
  # assertions failed on real upstream traffic.
  defp mock_assertions_failed?(:mock, :failure), do: true
  defp mock_assertions_failed?(_type, _result), do: false

  defp test_result_badge_classes(type, result) do
    cond do
      mock_assertions_failed?(type, result) ->
        "alternera-pill-orange" <>
          "hover:bg-orange-200 dark:hover:bg-orange-800"

      result == :success ->
        "alternera-pill-green" <>
          "hover:bg-green-200 dark:hover:bg-green-800"

      # Solid, not pale: a failure must stand apart from the pale success
      # pill by lightness, not only by hue, or red/green colour blindness
      # cannot tell the two apart.
      result == :failure ->
        "bg-red-700 text-white dark:bg-red-400 dark:text-gray-950 " <>
          "hover:bg-red-800 dark:hover:bg-red-300"

      true ->
        "alternera-pill-yellow" <>
          "hover:bg-yellow-200 dark:hover:bg-yellow-800"
    end
  end

  # The beaker is kept for the mock-with-failed-assertions case: the mock DID
  # answer, so an x-circle would misreport it.
  defp test_result_badge_icon(type, result) do
    cond do
      mock_assertions_failed?(type, result) -> "hero-beaker"
      result == :success -> "hero-check-circle"
      result == :failure -> "hero-x-circle"
      true -> "hero-exclamation-circle"
    end
  end

  # The search view's badge, which knows the kind only from the row's
  # metadata. With a kind, a failed assertion reads as the detailed badge's
  # does (orange for a mock, the solid red pill for a spy), without its hover
  # colours: the span is no link. Without one, orange stays neutral.
  defp search_test_badge_classes(kind, true = _failed?) when kind in [:mock, :spy] do
    if mock_assertions_failed?(kind, :failure),
      do: "alternera-pill-orange",
      else: "bg-red-700 text-white dark:bg-red-400 dark:text-gray-950"
  end

  defp search_test_badge_classes(_kind, true = _failed?),
    do: "alternera-pill-orange"

  defp search_test_badge_classes(_kind, _failed?),
    do: "alternera-pill-green"

  defp search_test_badge_icon(kind, true = _failed?) when kind in [:mock, :spy],
    do: test_result_badge_icon(kind, :failure)

  defp search_test_badge_icon(_kind, true = _failed?), do: "hero-exclamation-circle"
  defp search_test_badge_icon(_kind, _failed?), do: "hero-check-circle"

  defp search_test_badge_label(:mock), do: "Mock"
  defp search_test_badge_label(:spy), do: "Spy"
  defp search_test_badge_label(_kind), do: "Test"

  defp search_test_badge_title(:mock, true = _failed?),
    do: "Mock served, but its request assertions failed. Open it in the monitor for details."

  defp search_test_badge_title(:spy, true = _failed?),
    do: "Spy assertions failed. Open it in the monitor for details."

  defp search_test_badge_title(_kind, true = _failed?),
    do: "Test executed - assertions failed. Open it in the monitor for details."

  defp search_test_badge_title(kind, _failed?),
    do: "#{search_test_badge_label(kind)} executed"

  defp test_result_badge_title(type, result) do
    label = String.capitalize(to_string(type))

    if mock_assertions_failed?(type, result) do
      "#{label} served, but its request assertions failed - View execution details"
    else
      "#{label} #{result} - View execution details"
    end
  end

  @doc """
  Renders detailed information about the executed mock/test in the expanded view.
  For assertion tests, shows the assertion results and individual assertion details.
  """
  attr :test_executed, :boolean, required: true
  attr :test_id, :string, default: nil
  attr :test_execution_id, :string, default: nil
  attr :exchange_id, :string, default: nil
  attr :tenant_id, :string, default: nil

  attr :peek, :map,
    default: nil,
    doc: """
    `t:AlterneraWeb.Components.MaskedValue.peek/0` for a viewer who may
    look at masked values. What an assertion expected and observed is
    recorded data, masked like the exchange it belongs to; a result with
    masked parts gets a peek button of its own.
    """

  attr :return_to, :string, default: nil

  attr :dom_id_prefix, :string,
    default: "",
    doc: "Put before every DOM id, as `http_exchange_details/1`'s `dom_id_prefix`"

  attr :toggle_event, :string,
    default: nil,
    doc: "Group toggle event, as `http_exchange_details/1`'s `group_toggle_event`"

  attr :toggle_target, :any, default: nil

  attr :collapsed, :boolean,
    default: false,
    doc: "Draw the group collapsed, as `http_exchange_details/1`'s `collapsed_groups`"

  def test_execution_details(assigns) do
    test = load_test(assigns.test_executed, assigns.test_id, assigns.tenant_id)

    test_execution =
      load_test_execution(assigns.test_execution_id, assigns.exchange_id, assigns.tenant_id)

    assertion_results =
      if test_execution do
        # The results name no header; the test's assertions do.
        TestDisplayMasking.assertion_results(
          %{assertion_results: test_execution.assertion_results, test: test},
          assigns.tenant_id
        )
      end

    assigns =
      assigns
      |> assign(:test, test)
      |> assign(:test_execution, test_execution)
      |> assign(:assertion_results, assertion_results)

    {request_rows, response_rows} =
      assertion_results
      |> assertion_result_rows(test_execution, assigns)
      |> Enum.split_with(fn {result, _ref, _shown} -> request_assertion_result?(result) end)

    assigns =
      assigns
      |> assign(:request_rows, request_rows)
      |> assign(:response_rows, response_rows)

    ~H"""
    <%!-- A collapsible group like the others in the Request column; its
          fields use the same labels as theirs (`details_field/1`). --%>
    <.details_subsection
      :if={@test_executed && @test}
      title="Test Execution"
      id={"#{@dom_id_prefix}exchange-test-section-#{@exchange_id || @test.id}"}
      toggle_event={@toggle_event}
      toggle_target={@toggle_target}
      group="test_execution"
      collapsed={@collapsed}
    >
      <.details_field label="Name" value={@test.name} />
      <.details_field
        :if={@test.description && @test.description != ""}
        label="Description"
        value={@test.description}
      />
      <div class="flex items-start gap-6">
        <.details_field label="Type" value={String.capitalize(to_string(@test.type))} />
        <.details_field label="Priority" value={to_string(@test.priority)} />
      </div>

      <%!-- Assertion Results Section --%>
      <%= if @test_execution && @assertion_results do %>
        <div>
          <div class="flex items-center gap-2 mb-2">
            <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Test Result:</span>
            <span class={[
              "inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium",
              case @test_execution.execution_result do
                :success -> "alternera-pill-blue"
                :failure -> "alternera-pill-red"
                :error -> "alternera-pill-yellow"
                _ -> "alternera-pill-gray"
              end
            ]}>
              <.icon
                name={
                  case @test_execution.execution_result do
                    :success -> "hero-check-circle"
                    :failure -> "hero-x-circle"
                    :error -> "hero-exclamation-circle"
                    _ -> "hero-question-mark-circle"
                  end
                }
                class="w-3 h-3 mr-1"
              />
              {String.capitalize(to_string(@test_execution.execution_result))}
            </span>
          </div>

          <%!-- Individual Assertion Results. A spy's results hold its
                request and its response assertions in one list; each
                result's `assertion_type` says which side it checked, so
                they are drawn as two groups with their own counts. --%>
          <%= if @assertion_results["assertions"] do %>
            <.assertion_result_group
              :if={@request_rows != []}
              id={"#{@dom_id_prefix}exchange-test-request-assertions-#{@exchange_id || @test.id}"}
              label="Request assertions"
              rows={@request_rows}
              peek_target={@peek && @peek.target}
            />
            <.assertion_result_group
              :if={@response_rows != []}
              id={"#{@dom_id_prefix}exchange-test-response-assertions-#{@exchange_id || @test.id}"}
              label="Response assertions"
              rows={@response_rows}
              peek_target={@peek && @peek.target}
            />
          <% end %>

          <%!-- Execution timing. This showed the execution slice alone,
                    labelled "Evaluation time", which hid the cost of matching
                    — and matching can be the larger half. The parts are shown
                    with the total, mirroring the pipeline engine line above. --%>
          <TestExecutionComponents.timing_line execution={@test_execution} />
        </div>
      <% end %>

      <div>
        <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Test ID:</span>
        <div class="mt-1 flex items-center gap-2">
          <code class="text-xs text-gray-600 dark:text-gray-300 font-mono">{@test.id}</code>
          <.copy_button
            id={"#{@dom_id_prefix}copy-test-id-expanded-#{@test.id}"}
            text={@test.id}
            title="Copy test ID to clipboard"
            size={:sm}
          />
          <%!-- A click opens the editor as a Workbench tab
                (`item_link`). --%>
          <.item_link
            id={"#{@dom_id_prefix}edit-test-#{@test.id}"}
            data-return-to-current
            item={"test:#{@test.id}"}
            class="inline-flex items-center text-xs text-purple-600 hover:text-purple-800 dark:text-purple-400 dark:hover:text-purple-300"
          >
            <.icon name="hero-pencil" class="w-3 h-3 mr-0.5" /> Edit
          </.item_link>
        </div>
      </div>
      <%= if @test_execution do %>
        <div>
          <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Execution ID:</span>
          <div class="mt-1 flex items-center gap-2">
            <code class="text-xs text-gray-600 dark:text-gray-300 font-mono">
              {@test_execution.id}
            </code>
            <.copy_button
              id={"#{@dom_id_prefix}copy-execution-id-expanded-#{@test_execution.id}"}
              text={@test_execution.id}
              title="Copy execution ID to clipboard"
              size={:sm}
            />
            <.item_link
              id={"#{@dom_id_prefix}show-test-execution-#{@test_execution.id}"}
              item={"test-execution:#{@test_execution.id}"}
              class="inline-flex items-center text-xs text-purple-600 hover:text-purple-800 dark:text-purple-400 dark:hover:text-purple-300"
            >
              <.icon name="hero-eye" class="w-3 h-3 mr-0.5" /> Show
            </.item_link>
          </div>
        </div>
      <% end %>
    </.details_subsection>
    """
  end

  @doc """
  Renders connection info links in the expanded details view.
  Shows inbound/outbound connection IDs with clickable links to the Connections tab.
  """
  attr :inbound_connection_id, :string, default: nil
  attr :outbound_connection_id, :string, default: nil

  attr :show_links, :boolean,
    default: true,
    doc: "Offer the Show links, which switch the monitor to its Connections tab"

  attr :target, :any, default: nil

  def connection_info(assigns) do
    ~H"""
    <div class="mt-4">
      <h4 class="text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
        Connection
      </h4>
      <div :if={@inbound_connection_id} class="flex items-center gap-2">
        <span class="text-xs text-gray-500 dark:text-gray-300">Inbound:</span>
        <code class="text-xs font-mono text-gray-700 dark:text-gray-300">
          {@inbound_connection_id}
        </code>
        <button
          :if={@show_links}
          type="button"
          data-no-expand
          aria-label="Show inbound connection"
          phx-click="show_connection"
          phx-value-connection-id={@inbound_connection_id}
          phx-value-type="inbound"
          phx-target={@target}
          class="inline-flex items-center px-2 py-0.5 text-xs font-medium text-blue-600 dark:text-blue-400 hover:text-blue-800 dark:hover:text-blue-300 hover:underline"
        >
          Show <.icon name="hero-arrow-right" class="w-3 h-3 ml-0.5" />
        </button>
      </div>
      <div :if={@outbound_connection_id} class="flex items-center gap-2">
        <span class="text-xs text-gray-500 dark:text-gray-300">Outbound:</span>
        <code class="text-xs font-mono text-gray-700 dark:text-gray-300">
          {@outbound_connection_id}
        </code>
        <button
          :if={@show_links}
          type="button"
          data-no-expand
          aria-label="Show outbound connection"
          phx-click="show_connection"
          phx-value-connection-id={@outbound_connection_id}
          phx-value-type="outbound"
          phx-target={@target}
          class="inline-flex items-center px-2 py-0.5 text-xs font-medium text-blue-600 dark:text-blue-400 hover:text-blue-800 dark:hover:text-blue-300 hover:underline"
        >
          Show <.icon name="hero-arrow-right" class="w-3 h-3 ml-0.5" />
        </button>
      </div>
    </div>
    """
  end

  @doc """
  The "Called by pipeline" group of a call a pipeline's Request step made
  (it carries `parent_exchange_id`): one link that opens the exchange whose
  pipeline made it, named by its method and path and the first eight
  characters of its id. The method and path are read when the row is
  expanded (`:parent_call`, `Alternera.Proxy.ExchangeCalls.parent_call/3`);
  without them, a parent retention deleted or one that could not be read,
  the link says "Called by" and the id.
  """
  attr :exchange, :map, required: true
  attr :target, :any, default: nil
  attr :dom_id_prefix, :string, default: ""
  attr :toggle_event, :string, default: nil
  attr :toggle_target, :any, default: nil
  attr :collapsed, :boolean, default: false

  def called_by_pipeline(assigns) do
    assigns =
      assigns
      |> assign(:parent_id, Map.get(assigns.exchange, :parent_exchange_id))
      |> assign(:parent_call, Map.get(assigns.exchange, :parent_call))

    ~H"""
    <.details_subsection
      title="Called by pipeline"
      id={"#{@dom_id_prefix}exchange-called-by-section-#{@exchange.id}"}
      toggle_event={@toggle_event}
      toggle_target={@toggle_target}
      group="called_by"
      collapsed={@collapsed}
    >
      <div id={"#{@dom_id_prefix}exchange-call-links-#{@exchange.id}"} class="flex items-center gap-2">
        <button
          type="button"
          id={"#{@dom_id_prefix}exchange-called-by-#{@exchange.id}"}
          data-no-expand
          title={"Open exchange #{@parent_id}"}
          phx-click="show_parent_exchange"
          phx-value-id={@parent_id}
          phx-target={@target}
          class="inline-flex items-center gap-1 text-xs font-medium text-blue-600 dark:text-blue-400 hover:text-blue-800 dark:hover:text-blue-300 hover:underline text-left break-all"
        >
          <%!-- A literal span rather than <.icon>: this renders inside a
                stream row, where a static class is shared across the diff. --%>
          <span class="hero-arrow-uturn-left w-3 h-3 shrink-0" />
          <span :if={@parent_call}>{@parent_call.method} {@parent_call.path}</span>
          <span :if={!@parent_call}>Called by</span>
          <code class="font-mono">{String.slice(@parent_id, 0, 8)}</code>
        </button>
      </div>
    </.details_subsection>
    """
  end

  @doc """
  The Pipelines group's Calls line: "N calls" on an exchange whose pipeline
  made calls, opening the Monitor's HTTP tab filtered to them in a new
  browser tab (`exchange_calls_path/3`). `call_count` is read when the row is
  expanded (`Alternera.Proxy.ExchangeCalls`), never per table row. A
  plain link and no `item_link`: the page it leaves stays as it
  was, and the Workbench's hook has nothing to catch.
  """
  attr :dom_prefix, :string,
    default: "",
    doc: "goes before every DOM id, for a second one on the page"

  attr :exchange_id, :string, required: true
  attr :call_count, :integer, required: true
  attr :tenant_id, :string, default: nil
  attr :timezone, :string, default: "UTC"

  def exchange_calls_line(assigns) do
    ~H"""
    <div
      id={"#{@dom_prefix}exchange-calls-line-#{@exchange_id}"}
      class="mt-1 flex flex-wrap items-center gap-2"
    >
      <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Calls:</span>
      <a
        id={"#{@dom_prefix}exchange-calls-#{@exchange_id}"}
        href={exchange_calls_path(@exchange_id, @tenant_id, @timezone)}
        target="_blank"
        rel="noopener"
        data-no-expand
        title="Open the calls this exchange's pipeline made in a new browser tab"
        class="inline-flex items-center gap-1 text-xs font-medium text-blue-600 dark:text-blue-400 hover:text-blue-800 dark:hover:text-blue-300 hover:underline"
      >
        <%!-- A literal span rather than <.icon>: this renders inside a
              stream row, where a static class is shared across the diff. --%>
        <span class="hero-arrow-top-right-on-square w-3 h-3" />
        {@call_count} {if @call_count == 1, do: "call", else: "calls"}
      </a>
    </div>
    """
  end

  # The HTTP tab holding an exchange's calls, from the address alone: its
  # filter, its tenant, and a custom range, as the tab's default last hour
  # would miss an older exchange's. A call starts after its parent, so the
  # range opens a minute before the parent's id (rounded down to the minute
  # `datetime-local` holds; the margin is for the clocks of two nodes) and
  # closes a day after it, written in the viewer's timezone, in which the
  # monitor reads it back. The row is a snapshot, so the range does not use
  # the time of the render.
  defp exchange_calls_path(exchange_id, tenant_id, timezone) do
    query =
      [
        {"monitor_tab", "http"},
        {"parent_exchange_id", exchange_id},
        {"tenant_id", tenant_id}
      ] ++ exchange_calls_range(exchange_id, timezone)

    "/monitor?" <> URI.encode_query(Enum.filter(query, fn {_key, value} -> value end))
  end

  @doc """
  The page of a simulation's run, by the run alone, in `tenant_id`: a viewer
  may look at the traffic of another tenant than their own.
  """
  @spec simulation_run_path(String.t(), String.t() | nil) :: String.t()
  def simulation_run_path(run_id, tenant_id) do
    path = "/tests/simulations/find/runs/#{run_id}"
    if tenant_id, do: path <> "?" <> URI.encode_query(tenant_id: tenant_id), else: path
  end

  defp exchange_calls_range(exchange_id, timezone) do
    with {:ok, started} <- UUIDv7.to_datetime(exchange_id),
         {:ok, local} <- DateTime.shift_zone(started, timezone) do
      [
        {"time_range", "custom"},
        {"date_from", calls_range_bound(local, -60)},
        {"date_to", calls_range_bound(local, 86_400)}
      ]
    else
      {:error, reason} ->
        Logger.warning(
          "No time range for the calls of exchange #{exchange_id} in #{timezone}: " <>
            inspect(reason)
        )

        []
    end
  end

  defp calls_range_bound(local, seconds) do
    local
    |> DateTime.to_naive()
    |> NaiveDateTime.add(seconds, :second)
    |> Calendar.strftime("%Y-%m-%dT%H:%M")
  end

  # The value of the tenant's correlation header on the exchange
  # (`Proxy.CorrelationHeader`), masked, and without a copy button, where the
  # viewer sees that header masked.
  attr :exchange, :map, required: true
  attr :masking_enabled, :boolean, required: true
  attr :mask_headers, :list, required: true
  attr :dom_id_prefix, :string, required: true

  defp correlation_id_row(assigns) do
    headers = Map.get(assigns.exchange, :request_headers)

    masked =
      if is_map(headers) and not is_struct(headers),
        do:
          mask_sensitive_data_with_list(
            headers,
            assigns.masking_enabled,
            assigns.mask_headers,
            :headers
          )

    assigns =
      assign(
        assigns,
        :value,
        CorrelationHeader.mask(assigns.exchange.correlation_id, headers, masked)
      )

    ~H"""
    <.details_field
      label="Correlation ID"
      value={@value}
      id={"#{@dom_id_prefix}copy-correlation-id-#{@exchange.id}"}
      copy={not masked_value?(@value)}
      monospace
    />
    """
  end

  # Whether the expanded exchange's trace panel is worth showing: the trace
  # was read (`put_trace/2`) and is either stored on the row or has more
  # members than the row itself. A lone exchange's trace id is its own id.
  defp trace_panel?(%{trace_count: count} = exchange),
    do: is_binary(Map.get(exchange, :trace_id)) or count > 1

  defp trace_panel?(_exchange), do: false

  @doc """
  The trace an expanded exchange belongs to (feature 054): the trace id as
  32 hex with a copy button, how many exchanges it has and, when that is
  more than the exchange itself, a "Show trace" button that opens the
  trace as a Workbench tab (`Workbench.TraceItem`), leaving the table and its
  filters as they were.

  Shown only when the trace says something the exchange's own id does not
  (`trace_panel?/1`): it stores a trace (a client's `traceparent`, its
  caller's), or the trace has other members. An exchange alone in a trace
  of its own id gets no panel.

  Cost: `count` is read when the row is expanded (the HTTP tab's
  `put_trace/2`), never per table row: nothing for a trace of one, one
  indexed count otherwise. The panel itself reads nothing; the members are
  read once, when the tab is opened.
  """
  attr :dom_prefix, :string,
    default: "",
    doc: "goes before every DOM id, for a second one on the page"

  attr :exchange, :map, required: true
  attr :count, :integer, required: true
  attr :target, :any, default: nil

  def exchange_trace_panel(assigns) do
    assigns =
      assigns
      |> assign(:exchange_id, assigns.exchange.id)
      |> assign(:trace_hex, assigns.exchange |> TraceContext.effective() |> TraceContext.to_hex())

    ~H"""
    <div id={"#{@dom_prefix}exchange-trace-#{@exchange_id}"} class="mt-4">
      <h4 class="text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
        Trace
      </h4>
      <div class="flex flex-wrap items-center gap-2">
        <code
          id={"#{@dom_prefix}exchange-trace-id-#{@exchange_id}"}
          class="font-mono text-xs text-gray-700 dark:text-gray-300 break-all"
        >{@trace_hex}</code>
        <.copy_button
          id={"#{@dom_prefix}copy-trace-id-#{@exchange_id}"}
          text={@trace_hex}
          title="Copy the trace id to clipboard"
        />
        <span
          id={"#{@dom_prefix}exchange-trace-count-#{@exchange_id}"}
          class="text-xs text-gray-500 dark:text-gray-400"
        >
          {@count} {if @count == 1, do: "exchange", else: "exchanges"}
        </span>
        <.item_link
          :if={@count > 1}
          id={"#{@dom_prefix}exchange-trace-show-#{@exchange_id}"}
          data-no-expand
          title="Show this trace's exchanges"
          item={"trace:#{@exchange_id}"}
          class="inline-flex items-center gap-1 text-xs font-medium text-blue-600 dark:text-blue-400 hover:text-blue-800 dark:hover:text-blue-300 hover:underline"
        >
          <%!-- A literal span rather than <.icon>: this renders inside a
                stream row, where a static class is shared across the diff. --%>
          <span class="hero-share w-3 h-3" /> Show trace
        </.item_link>
      </div>
    </div>
    """
  end

  @doc """
  The body of a trace's Workbench tab (feature 054, `Workbench.TraceItem`),
  opened from an expanded exchange's trace panel. `modal` is what the tab
  holds, from one members read
  (`ExchangeTrace.members/3`): `trace_hex`, `opened_from` (the exchange it
  was opened from), `count`, and either `status: :ok` with `nodes`
  (`ExchangeTrace.tree/1`), `shown` and `more?`, or `status: :error`.
  Rendering reads nothing.

  Each member is one line, indented by its depth in the tree, with a
  waterfall bar placed on the trace's span (the earliest `requested_at` to
  the latest `requested_at + response_time_us`). Every member but the one
  the modal was opened from has an "Open" button (`show_parent_exchange`);
  a capped trace offers the trace filter (`show_trace`) in the footer. Both
  close the modal; nothing else here changes the table.

  A member's line is a button (`toggle_trace_member`) that opens the
  member's details under it, in the modal, and closes them again; several
  can be open at once. `modal.expanded` holds the open members and
  `modal.details` what the HTTP tab read for each: the exchange, drawn with
  `http_exchange_details/1`, or `:error`, drawn as one line. The details
  are drawn as an expanded table row's are, with `detail_attrs` (the
  table's masking, peek, tenant and permission attrs), and without what
  acts on the table or opens a modal over this one: no filter buttons, no
  call links or trace panel, no Replay, no Pipeline Executions Show, no
  connection Show (`page_actions`); the Workbench's trace puts the
  Pipeline Executions Show back (`pipeline_executions_show` in
  `detail_attrs`), where it opens a tab. Their DOM ids carry the
  `trace-modal-` prefix, so a member also expanded in the table behind the
  modal does not repeat the table's ids. Their groups collapse on the
  client: the server mode keeps the collapsed groups in the URL, which
  would collapse the table's too. A member opens with only Request Summary
  showing (`collapsed_groups`); a group the operator opens stays open
  while the member is, and closing the member drops its details from the
  page, so it opens again with only Request Summary.
  """
  attr :modal, :map, required: true
  attr :timezone, :string, default: "UTC"
  attr :target, :any, default: nil

  attr :detail_attrs, :map,
    default: %{},
    doc: "Attrs for `http_exchange_details/1` of an open member, as the table passes them"

  attr :dom_prefix, :string,
    default: "",
    doc: "Put before every DOM id here (`Workbench.dom_prefix/1`: a trace in another pane)"

  def trace_modal_body(%{modal: %{status: :error}} = assigns) do
    ~H"""
    <.trace_modal_heading modal={@modal} span={nil} timezone={@timezone} dom_prefix={@dom_prefix} />
    <p id={@dom_prefix <> "trace-modal-error"} class="mt-4 text-sm text-red-600 dark:text-red-400">
      Could not read the exchanges of this trace.
    </p>
    """
  end

  def trace_modal_body(assigns) do
    rows = flatten_trace(assigns.modal.nodes, 0)
    span = trace_span(Enum.map(rows, fn {node, _depth} -> node.exchange end))

    assigns =
      assigns
      |> assign(:rows, rows)
      |> assign(:span, span)
      |> assign(:trace_collapsed_groups, @trace_collapsed_groups)

    ~H"""
    <.trace_modal_heading modal={@modal} span={@span} timezone={@timezone} dom_prefix={@dom_prefix} />
    <ul id={@dom_prefix <> "trace-modal-members"} class="mt-4 space-y-1 text-xs">
      <li
        :for={{node, depth} <- @rows}
        id={"#{@dom_prefix}trace-modal-member-#{node.exchange.id}"}
        data-palette-scope={"#{node.exchange.method} #{display_url(node.exchange.url || "")}"}
        data-depth={depth}
        data-current={node.exchange.id == @modal.opened_from}
        data-expanded={trace_member_open?(@modal, node.exchange.id)}
      >
        <p
          :if={node.orphan?}
          id={"#{@dom_prefix}trace-modal-orphan-#{node.exchange.id}"}
          class="italic text-gray-400 dark:text-gray-500"
          style={trace_indent(depth)}
        >
          … older exchange no longer retained
        </p>
        <div class="flex items-center gap-3">
          <button
            type="button"
            id={"#{@dom_prefix}trace-modal-toggle-#{node.exchange.id}"}
            phx-click="toggle_trace_member"
            phx-value-id={node.exchange.id}
            phx-target={@target}
            aria-expanded={to_string(trace_member_open?(@modal, node.exchange.id))}
            aria-controls={"#{@dom_prefix}trace-modal-detail-#{node.exchange.id}"}
            title={
              if(trace_member_open?(@modal, node.exchange.id),
                do: "Hide this exchange's details",
                else: "Show this exchange's details"
              )
            }
            class={[
              "flex flex-1 min-w-0 items-center gap-2 rounded text-left text-gray-700 dark:text-gray-300",
              "cursor-pointer hover:bg-gray-50 dark:hover:bg-gray-700/50",
              "focus:outline-none focus-visible:ring-2 focus-visible:ring-blue-500",
              node.exchange.id == @modal.opened_from &&
                "font-semibold text-gray-900 dark:text-gray-100"
            ]}
            style={trace_indent(depth)}
          >
            <.disclosure_chevron
              open={trace_member_open?(@modal, node.exchange.id)}
              size={:sm}
              class="text-gray-400"
            />
            <.icon
              :if={depth > 0}
              name="hero-arrow-turn-down-right"
              class="w-3 h-3 shrink-0 text-gray-400 dark:text-gray-500"
            />
            <span class="shrink-0 font-mono font-medium">{node.exchange.method}</span>
            <span class="truncate font-mono" data-title-from-text>
              {display_url(node.exchange.url || "")}
            </span>
            <span class="shrink-0 font-mono">{node.exchange.status_code || "-"}</span>
            <span class="shrink-0 font-normal text-gray-500 dark:text-gray-400">
              {format_us(node.exchange.response_time_us)}
            </span>
            <span
              :if={node.exchange.id == @modal.opened_from}
              class="shrink-0 font-normal text-gray-500 dark:text-gray-400"
            >
              (this exchange)
            </span>
          </button>
          <div class="relative h-2.5 w-1/3 shrink-0 rounded-sm bg-gray-100 dark:bg-gray-700/60">
            <div
              id={"#{@dom_prefix}trace-modal-bar-#{node.exchange.id}"}
              class={[
                "absolute inset-y-0 rounded-sm",
                if(node.exchange.id == @modal.opened_from,
                  do: "bg-gray-700 dark:bg-gray-200",
                  else: "bg-gray-400 dark:bg-gray-500"
                )
              ]}
              style={trace_bar_style(node.exchange, @span)}
            />
          </div>
          <div class="w-12 shrink-0 text-right">
            <button
              :if={node.exchange.id != @modal.opened_from}
              type="button"
              id={"#{@dom_prefix}trace-modal-open-#{node.exchange.id}"}
              title={"Open exchange #{node.exchange.id}"}
              phx-click="show_parent_exchange"
              phx-value-id={node.exchange.id}
              phx-target={@target}
              class="text-xs font-medium text-blue-600 dark:text-blue-400 hover:text-blue-800 dark:hover:text-blue-300 hover:underline"
            >
              Open
            </button>
          </div>
        </div>
        <%!-- Under its line and across the modal's width. --%>
        <div
          :if={trace_member_open?(@modal, node.exchange.id)}
          id={"#{@dom_prefix}trace-modal-detail-#{node.exchange.id}"}
          class="mt-2 mb-4 rounded border border-gray-200 dark:border-gray-700 p-3 text-sm"
        >
          <%= case Map.get(@modal.details, node.exchange.id) do %>
            <% %{} = exchange -> %>
              <.http_exchange_details
                exchange={exchange}
                timezone={@timezone}
                target={@target}
                dom_id_prefix={@dom_prefix <> "trace-modal-"}
                collapsed_groups={@trace_collapsed_groups}
                show_filter_buttons={false}
                call_links={false}
                page_actions={false}
                {@detail_attrs}
              />
            <% _failed -> %>
              <p
                id={"#{@dom_prefix}trace-modal-detail-error-#{node.exchange.id}"}
                class="text-xs text-red-600 dark:text-red-400"
              >
                Could not read this exchange.
              </p>
          <% end %>
        </div>
      </li>
    </ul>
    <p
      :if={@modal.more?}
      id={@dom_prefix <> "trace-modal-more"}
      class="mt-4 text-xs text-gray-500 dark:text-gray-400"
    >
      Showing the first {@modal.shown} of {@modal.count}
    </p>
    """
  end

  attr :modal, :map, required: true
  attr :span, :any, required: true, doc: "the trace's extent, nil when unknown"
  attr :timezone, :string, required: true
  attr :dom_prefix, :string, default: ""

  defp trace_modal_heading(assigns) do
    ~H"""
    <div class="flex flex-wrap items-center gap-2 text-xs">
      <code
        id={@dom_prefix <> "trace-modal-trace-id"}
        class="font-mono text-gray-700 dark:text-gray-300 break-all"
      >
        {@modal.trace_hex}
      </code>
      <.copy_button
        id={@dom_prefix <> "trace-modal-copy"}
        text={@modal.trace_hex}
        title="Copy the trace id to clipboard"
      />
      <span id={@dom_prefix <> "trace-modal-count"} class="text-gray-500 dark:text-gray-400">
        {@modal.count} {if @modal.count == 1, do: "exchange", else: "exchanges"}
      </span>
    </div>
    <p
      :if={@span}
      id={@dom_prefix <> "trace-modal-span"}
      class="mt-1 text-xs text-gray-500 dark:text-gray-400"
    >
      <span>{datetime_cell_text(@span.from, @timezone)}</span>
      – <span>{datetime_cell_text(@span.to, @timezone)}</span>
      <span>({format_us(@span.us)})</span>
    </p>
    <p
      :if={Map.get(@modal, :correlation_id)}
      id={@dom_prefix <> "trace-modal-correlation"}
      class="mt-1 text-xs text-gray-500 dark:text-gray-400"
    >
      Includes the exchanges with the same correlation ID.
    </p>
    """
  end

  # The tree as one list in display order, each node with its depth, so the
  # bars line up in one column however deep a member sits.
  defp flatten_trace(nodes, depth) do
    Enum.flat_map(nodes, fn node ->
      [{node, depth} | flatten_trace(node.children, depth + 1)]
    end)
  end

  defp trace_member_open?(modal, id), do: MapSet.member?(modal.expanded, id)

  defp trace_indent(0), do: nil
  defp trace_indent(depth), do: "padding-left: #{depth * 1.25}rem"

  # The trace's extent: the earliest start to the latest end of its members
  # (a member still pending ends where it started). Nil when none has a time.
  defp trace_span(exchanges) do
    case Enum.filter(exchanges, &match?(%DateTime{}, Map.get(&1, :requested_at))) do
      [] ->
        nil

      timed ->
        from = timed |> Enum.map(& &1.requested_at) |> Enum.min(DateTime)
        to = timed |> Enum.map(&trace_member_end/1) |> Enum.max(DateTime)
        %{from: from, to: to, us: DateTime.diff(to, from, :microsecond)}
    end
  end

  defp trace_member_end(exchange) do
    DateTime.add(exchange.requested_at, trace_member_duration(exchange), :microsecond)
  end

  defp trace_member_duration(exchange) do
    case Map.get(exchange, :response_time_us) do
      us when is_integer(us) and us > 0 -> us
      _none -> 0
    end
  end

  # The narrowest bar drawn, in percent: a 0 ms call stays visible.
  @trace_bar_min_width 0.75

  # A member's bar on the trace's span, as inline percentages: left is
  # (start - trace start) / span, width duration / span, clamped to 0-100 %.
  defp trace_bar_style(exchange, span) do
    {left, width} = trace_bar_geometry(exchange, span)
    "left: #{percent(left)}%; width: #{percent(width)}%"
  end

  defp trace_bar_geometry(%{requested_at: %DateTime{} = at} = exchange, %{us: us} = span)
       when us > 0 do
    offset = DateTime.diff(at, span.from, :microsecond) / us * 100
    width = trace_member_duration(exchange) / us * 100
    width = clamp(max(width, @trace_bar_min_width), 0.0, 100.0)
    {clamp(offset, 0.0, 100.0 - width), width}
  end

  defp trace_bar_geometry(_exchange, _span), do: {0.0, @trace_bar_min_width}

  defp clamp(value, low, high), do: value |> max(low) |> min(high)

  defp percent(value), do: :erlang.float_to_binary(value * 1.0, decimals: 2)

  defp format_assertion_value(value) when is_map(value) or is_list(value) do
    case Jason.encode(value, pretty: true) do
      {:ok, json} -> json
      _ -> inspect(value, pretty: true)
    end
  end

  defp format_assertion_value(value) when is_binary(value) do
    # Try to parse as JSON and pretty-print
    case Jason.decode(value) do
      {:ok, decoded} ->
        case Jason.encode(decoded, pretty: true) do
          {:ok, json} -> json
          _ -> value
        end

      _ ->
        value
    end
  end

  defp format_assertion_value(value), do: inspect(value, pretty: true)

  defp build_assertion_diff(expected, actual) do
    expected_str = format_assertion_value(expected)
    actual_str = format_assertion_value(actual)

    expected_lines = String.split(expected_str, "\n")
    actual_lines = String.split(actual_str, "\n")

    diff = List.myers_difference(expected_lines, actual_lines)

    Enum.flat_map(diff, fn
      {:eq, lines} -> Enum.map(lines, &{:unchanged, "  #{&1}"})
      {:del, lines} -> Enum.map(lines, &{:removed, "- #{&1}"})
      {:ins, lines} -> Enum.map(lines, &{:added, "+ #{&1}"})
    end)
  end

  # One side's assertion results (request or response) with that side's
  # passed and failed counts. Grouped assertions count toward them, so they
  # are drawn here too.
  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :rows, :list, required: true
  attr :peek_target, :any, default: nil

  defp assertion_result_group(assigns) do
    passed = Enum.count(assigns.rows, fn {result, _ref, _shown} -> result["passed"] == true end)

    assigns =
      assigns
      |> assign(:passed_count, passed)
      |> assign(:failed_count, length(assigns.rows) - passed)

    ~H"""
    <div id={@id} class="mt-2 space-y-2">
      <div class="flex items-center justify-between mb-1">
        <span class="text-sm font-medium text-gray-700 dark:text-gray-300">
          {@label}:
        </span>
        <span id={"#{@id}-counts"} class="text-xs text-gray-500 dark:text-gray-300">
          {@passed_count} passed, {@failed_count} failed
        </span>
      </div>
      <%= for {result, peek_ref, peek_shown} <- @rows do %>
        <div class={[
          "p-2 rounded border border-l-4 text-xs bg-white dark:bg-gray-900/60",
          "border-gray-200 dark:border-gray-700",
          if(result["passed"], do: "border-l-blue-500", else: "border-l-red-500")
        ]}>
          <div class="flex items-start justify-between">
            <div class="flex-1">
              <div class="flex items-center gap-1 mb-1">
                <.icon
                  name={if result["passed"], do: "hero-check-circle", else: "hero-x-circle"}
                  class={[
                    "w-3 h-3",
                    if(result["passed"],
                      do: "text-blue-600 dark:text-blue-400",
                      else: "text-red-600 dark:text-red-400"
                    )
                  ]}
                />
                <span class="font-medium text-gray-700 dark:text-gray-300">
                  {result["assertion_type"] || "Assertion"}
                </span>
                <MaskedValue.peek_button
                  :if={peek_ref}
                  ref={peek_ref}
                  shown={peek_shown}
                  target={@peek_target}
                />
              </div>
              <%!-- Named for the `peek_value` event when the
                       result has masked values: the page swaps what
                       is in it for the stored form and back. --%>
              <div data-peek-value={peek_ref}>
                <.assertion_result_values result={result} />
              </div>
            </div>
          </div>
        </div>
      <% end %>
    </div>
    """
  end

  # A request-side assertion (`request_method`, `request_header`,
  # `request_query`, `request_body`); everything else checked the response.
  defp request_assertion_result?(%{"assertion_type" => "request_" <> _}), do: true
  defp request_assertion_result?(_result), do: false

  defp assertion_diff_class(type), do: ["block", DiffComponents.line_class(type, false)]

  @doc """
  What an assertion result says it expected and observed: its description,
  the reason it failed and the diff of the two values. The part of a result
  a peek changes (`assertion_result_html/1`).
  """
  attr :result, :map, required: true

  def assertion_result_values(assigns) do
    ~H"""
    <%= if @result["description"] do %>
      <p class="text-gray-600 dark:text-gray-300 ml-4 mb-1">
        {@result["description"]}
      </p>
    <% end %>
    <%= if not @result["passed"] && @result["reason"] do %>
      <div class="ml-4 mt-1 p-1.5 rounded border border-l-4 border-gray-200 dark:border-gray-700 border-l-red-500 bg-white dark:bg-gray-900/60">
        <span class="text-gray-700 dark:text-gray-300 font-mono text-xs">
          {assertion_reason_text(@result["reason"])}
        </span>
      </div>
    <% end %>
    <%= if @result["expected"] || @result["actual"] do %>
      <div class="ml-4 mt-1">
        <div class="max-h-64 overflow-auto bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-700 rounded">
          <pre class="p-3 text-xs font-mono whitespace-pre-wrap break-words"><code><%= for {type, line} <- build_assertion_diff(@result["expected"], @result["actual"]) do %><span class={assertion_diff_class(type)}>{line}</span><% end %></code></pre>
        </div>
      </div>
    <% end %>
    """
  end

  @doc """
  `assertion_result_values/1` of `result` as HTML, for the `peek_value`
  event that changes a result in place.
  """
  @spec assertion_result_html(map()) :: String.t()
  def assertion_result_html(result) do
    %{__changed__: nil, result: result}
    |> assertion_result_values()
    |> Safe.to_iodata()
    |> IO.iodata_to_binary()
  end

  @doc """
  Assertion result `index` of the execution recorded for `exchange` as the
  panel draws it for a viewer who is not looking at it: masked by the
  tenant's settings. `{:ok, result}` or `{:error, reason}`.
  """
  @spec masked_assertion_result(map(), non_neg_integer(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def masked_assertion_result(exchange, index, tenant_id) do
    execution =
      load_test_execution(
        Map.get(exchange, :test_execution_id),
        Map.get(exchange, :id),
        tenant_id
      )

    test =
      load_test(
        Map.get(exchange, :test_executed) == true,
        Map.get(exchange, :executed_test_id),
        tenant_id
      )

    results =
      if execution do
        %{assertion_results: execution.assertion_results, test: test}
        |> TestDisplayMasking.assertion_results(tenant_id)
        |> AssertionHelpers.flatten_assertion_results()
      else
        []
      end

    case Enum.at(results, index) do
      %{} = result -> {:ok, result}
      _none -> {:error, {:no_such_assertion_result, index}}
    end
  end

  # `{result, peek_ref, peek_shown?}` per assertion result, in the order
  # they are drawn. For a viewer who may look at masked values, a result
  # whose masked form differs from the stored one gets a ref (and with it a
  # peek button); the stored form is drawn only once the page holds it for
  # that ref. Everyone else gets the masked results and no refs.
  defp assertion_result_rows(nil, _execution, _assigns), do: []

  defp assertion_result_rows(masked, execution, %{peek: %{} = peek} = assigns) do
    stored = AssertionHelpers.flatten_assertion_results(execution.assertion_results)

    masked
    |> AssertionHelpers.flatten_assertion_results()
    |> Enum.with_index()
    |> Enum.map(fn {result, index} ->
      id = assigns.exchange_id
      ref = MaskedValue.peek_ref("http", id, id, "assertion", index)

      if result == Enum.at(stored, index) do
        {result, nil, false}
      else
        case MaskedValue.peeked(peek, ref) do
          {:ok, %{} = shown} -> {shown, ref, true}
          _not_peeked -> {result, ref, false}
        end
      end
    end)
  end

  defp assertion_result_rows(masked, _execution, _assigns) do
    masked
    |> AssertionHelpers.flatten_assertion_results()
    |> Enum.map(&{&1, nil, false})
  end

  @doc """
  The stored form of assertion result `index` (its place among the results
  the Test Executed panel draws) of the test execution recorded for
  `exchange`, for a peek: `{:ok, result}` or `{:error, reason}`.
  """
  @spec stored_assertion_result(map(), non_neg_integer(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def stored_assertion_result(exchange, index, tenant_id) do
    execution =
      load_test_execution(
        Map.get(exchange, :test_execution_id),
        Map.get(exchange, :id),
        tenant_id
      )

    results =
      AssertionHelpers.flatten_assertion_results(
        (execution && execution.assertion_results) || %{}
      )

    case Enum.at(results, index) do
      %{} = result -> {:ok, result}
      _none -> {:error, {:no_such_assertion_result, index}}
    end
  end

  defp load_test(_test_executed = true, test_id, tenant_id)
       when is_binary(test_id) and is_binary(tenant_id) do
    case Ash.get(Test, test_id,
           actor: SystemActor.new(),
           tenant: tenant_id,
           domain: Alternera.Testing
         ) do
      {:ok, test} ->
        test

      {:error, error} ->
        Logger.warning(
          "Test not found when loading exchange details: test_id=#{test_id}, error=#{inspect(error)}"
        )

        nil
    end
  end

  defp load_test(_test_executed, _test_id, _tenant_id), do: nil

  # Tries execution_id first (fast path). Falls back to exchange_id lookup if the
  # execution record is missing (e.g. stale ID or tenant mismatch). The fallback
  # fires a second DB query per row, so execution_id should always be populated
  # correctly in the exchange record to avoid extra queries.
  defp load_test_execution(execution_id, exchange_id, tenant_id) when is_binary(tenant_id) do
    by_id = load_test_execution_by_id(execution_id, tenant_id)
    by_id || load_test_execution_by_exchange(exchange_id, tenant_id)
  end

  defp load_test_execution(_execution_id, _exchange_id, _tenant_id), do: nil

  defp load_test_execution_by_id(execution_id, tenant_id) when is_binary(execution_id) do
    case Ash.get(TestExecution, execution_id,
           actor: SystemActor.new(),
           tenant: tenant_id,
           domain: Alternera.Testing
         ) do
      {:ok, execution} ->
        execution

      {:error, error} ->
        Logger.warning(
          "TestExecution not found when loading exchange details: test_execution_id=#{execution_id}, error=#{inspect(error)}"
        )

        nil
    end
  end

  defp load_test_execution_by_id(_execution_id, _tenant_id), do: nil

  defp load_test_execution_by_exchange(exchange_id, tenant_id) when is_binary(exchange_id) do
    # `test_executions` is partitioned: a filter on `http_exchange_id` alone
    # cannot prune and is refused by `RequireTimeRange`. An execution is
    # written at or after the exchange it records, so the exchange's own id is
    # the floor.
    case TestExecution
         |> Ash.Query.filter(id >= ^TrafficQuery.id_floor_for(exchange_id))
         |> Ash.Query.filter(http_exchange_id: exchange_id)
         |> Ash.Query.limit(1)
         |> Ash.read_one(
           actor: SystemActor.new(),
           tenant: tenant_id,
           domain: Alternera.Testing
         ) do
      {:ok, nil} ->
        nil

      {:ok, execution} ->
        execution

      {:error, error} ->
        Logger.warning(
          "[HttpExchangeComponents] load_test_execution_by_exchange failed for exchange #{exchange_id}: #{inspect(error)}"
        )

        nil
    end
  end

  defp load_test_execution_by_exchange(_exchange_id, _tenant_id), do: nil
end
