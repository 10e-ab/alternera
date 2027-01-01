defmodule AlterneraWeb.TenantShowLive do
  @moduledoc """
  LiveView for displaying and editing a single tenant's details and settings.

  The page is one of nine groups (`TenantShow.Groups`) with its sections
  stacked. `?tenants_tab=` names a section: it opens that section's group and
  brings the section into view (`sections:show`, the `PageSections` hook).
  Only the settings form and the section named are drawn at first; each other
  one is a placeholder until it comes near the window and the hook asks for it
  (`load_section`), so a group does not wait for every list in it.

  A group's settings are one edit-in-place form (`TenantShow.SettingsTab`);
  while it holds unsaved changes, picking another group asks first. Going to
  another section of the same group does not: the form stays.
  """

  use AlterneraWeb, :live_view

  import AlterneraWeb.Components.SideNav, only: [side_nav: 1]
  import AlterneraWeb.Components.StatLine, only: [stat_line: 1]
  require Logger
  alias Alternera.Accounts.{Client, Tenant, TenantRole, UserTenantMembership}
  alias Alternera.Assistant.Availability
  alias Alternera.Assistant.ConversationServer
  alias Alternera.Partition.Manager, as: PartitionManager
  alias Alternera.Partition.RowCounts
  alias AlterneraWeb.Settings.Shared.TimezoneHelpers

  alias Alternera.Settings.Defaults
  alias Alternera.SSL.TenantCertificate

  alias Alternera.Testing.Test
  alias Alternera.Workers.DataCleanupWorker

  # Tab components
  alias AlterneraWeb.TenantShow.{
    AccessCertificatesTab,
    ApiTab,
    AssistantSection,
    AuthorizationTab,
    CertificatesTab,
    ClientCertificatesTab,
    ClientForm,
    ClientsTab,
    EnvironmentsTab,
    FeaturesTab,
    GitConnectionSection,
    Groups,
    KeyExchangeTab,
    MembersTab,
    NotificationsTab,
    ReverseSiteForm,
    ReverseSitesTab,
    ServerCertificatesTab,
    SettingsFind,
    SettingsIndex,
    SettingsTab,
    SigningKeysTab,
    SimulatorTab,
    SslVerificationTab,
    StorageTab,
    TokenEndpointSection,
    TrustedIssuersTab,
    UsagePlansTab,
    VariablesTab
  }

  alias AlterneraWeb.Components.LicenseCard
  alias AlterneraWeb.Live.Hooks.VisibilityHook
  alias AlterneraWeb.Live.Shared.AdminReturn
  alias AlterneraWeb.Live.Shared.ViewerModalParam
  alias AlterneraWeb.OfflineGuard
  import AlterneraWeb.NotificationHelpers
  require Ash.Query

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

  # The certificate tabs' viewer modals' URL parameters (spec 066):
  # `certificate` and `ca_certificate`, each the certificate the modal shows,
  # as `AlterneraWeb.ViewerModals.params_for_route(TenantShowLive, :show)`
  # lists them (pinned in `ViewerModalsTest`). Written out rather than read
  # from it: the guard in `handle_info/2` needs them at compile time, and
  # ViewerModals names the LiveViews, which reach the proxy core, so reading
  # it here recompiled this page on every core edit.
  @viewer_params ~w(certificate ca_certificate)

  # The section that opens each one's modal.
  @viewer_sections %{"certificate" => "certificates", "ca_certificate" => "ssl_verification"}

  # Memory check interval (5 seconds)
  @memory_check_interval 30_000
  @read_again_ms 5_000

  # The navigation's labels, for the question asked before leaving a settings
  # page with unsaved changes. The navigation itself is in the template.
  @tab_labels %{
    "overview" => "Overview",
    "features" => "Features",
    "members" => "Members",
    "api" => "Member API keys",
    "history" => "History",
    "settings" => "Settings",
    "privacy" => "Privacy",
    "rate_limits" => "Rate limits",
    "clients" => "Clients",
    "reverse_sites" => "Sites",
    "tokens" => "Tokens",
    "usage_plans" => "Usage plans",
    "certificates" => "Domain certificates",
    "client_certificates" => "Upstream identity",
    "ssl_verification" => "Verification",
    "key_exchange" => "Key exchange",
    "automock" => "Auto-mock and staleness",
    "simulator" => "Simulator",
    "environments" => "Environments",
    "git_repository" => "Git repository",
    "variables" => "Variables",
    "authorization" => "Authorization",
    "plugins" => "Plugins",
    "storage" => "Storage",
    "performance" => "Performance",
    "notifications" => "Notifications",
    "assistant" => "Assistant settings",
    "assistant_conventions" => "Conventions",
    "assistant_context" => "Context",
    "assistant_recipes" => "Recipes",
    "display" => "Display"
  }

  @default_tab "overview"
  # `recipe_from` (a pipeline's id, from the pipelines list's Save as
  # recipe) opens the Recipes page's editor filled from that pipeline.
  @assistant_params ["assistant_fill", "group", "recipe_from"]

  # The Assistant group's entries: Settings (`assistant`), Conventions,
  # Context and Recipes. They exist while the installation is licensed for
  # the assistant (`Availability.licensed?/0`), as `tab_modes/1` reports.

  # The old sub-tab bar's `?tenants_tab=assistant&assistant_tab=<id>`, and
  # the entry each opens now.
  @legacy_assistant_tabs %{
    "conventions" => "assistant_conventions",
    "context" => "assistant_context",
    "recipes" => "assistant_recipes"
  }

  @doc """
  What the assistant sidebar is told here (spec 057, FR-014): the tenant
  this page administers, which may not be the one the tab works in, and its
  tab. Read by `AlterneraWeb.Live.Hooks.AssistantHook.page_context/1` at
  send time.
  """
  def assistant_page_context(assigns) do
    tenant_id =
      case assigns[:tenant] do
        %{id: id} -> id
        _ -> nil
      end

    [page: :tenant_admin, tenant_id: tenant_id, tab: assigns[:active_tab]]
  end

  @impl true
  def mount(%{"id" => tenant_id} = params, _session, socket) do
    current_user = socket.assigns.current_user
    current_uri = build_tenant_uri(tenant_id, params)

    # Check if user is a super admin (PRO only) or tenant admin for this specific tenant
    if current_user.is_super_admin and
         Alternera.Licensing.feature_enabled?(:super_admin_bypass) do
      mount_tenant_page(tenant_id, current_user, socket, true, current_uri, params)
    else
      mount_as_tenant_admin(tenant_id, current_user, socket, current_uri, params)
    end
  end

  # A failed membership read is not a permissions decision. Telling the user
  # they lack access when the question was never answered sends them chasing
  # an access-control problem that does not exist, so the two are kept apart.
  #
  # Answered from the memberships `LiveUserAuth` read for this mount (every
  # enabled one, whichever tenant the tab is in), not a read of its own.
  defp mount_as_tenant_admin(tenant_id, current_user, socket, current_uri, params) do
    case TenantRole.tenant_admin(current_user, tenant_id, socket.assigns[:mount_memberships]) do
      {:ok, true} ->
        mount_tenant_page(tenant_id, current_user, socket, false, current_uri, params)

      {:ok, false} ->
        socket =
          socket
          |> notify_error("You don't have permission to access this tenant page")
          |> redirect(to: ~p"/")

        {:ok, socket}

      {:error, _error} ->
        socket =
          socket
          |> notify_error(
            "Could not verify your access to this tenant right now. Please try again."
          )
          |> redirect(to: ~p"/")

        {:ok, socket}
    end
  end

  defp mount_tenant_page(tenant_id, current_user, socket, is_super_admin, current_uri, params) do
    case load_tenant(tenant_id, current_user) do
      {:ok, tenant} ->
        mount_tenant_success(socket, tenant, current_user, is_super_admin, current_uri, params)

      {:error, error} ->
        mount_tenant_error(socket, tenant_id, error, is_super_admin)
    end
  end

  defp mount_tenant_success(socket, tenant, current_user, is_super_admin, current_uri, params) do
    {show_extract_form, extract_form_data} = extract_mount_cert_form_state(params)
    active_tab = params["tenants_tab"] || @default_tab

    # A reconnect: the browser has the page, scrolled and perhaps edited.
    rejoined? = connected?(socket) and (get_connect_params(socket)["_mounts"] || 0) > 0

    # Attach visibility hook for hibernation support
    socket =
      if connected?(socket) do
        # "Run Cleanup Now" answers when the job has finished, not when it
        # was queued.
        Phoenix.PubSub.subscribe(
          Alternera.PubSub,
          DataCleanupWorker.manual_cleanup_topic(tenant.id)
        )

        # A client edited in the Workbench (`Workbench.ClientItem`),
        # a LiveView of its own, refreshes the Clients tab.
        Phoenix.PubSub.subscribe(Alternera.PubSub, ClientForm.topic(tenant.id))
        # And a reverse site edited there (`Workbench.ReverseSiteItem`) the
        # Sites page.
        Phoenix.PubSub.subscribe(Alternera.PubSub, ReverseSiteForm.topic(tenant.id))

        socket
        |> VisibilityHook.attach(restart_timer: {:update_memory, @memory_check_interval})
        |> then(fn s ->
          if Application.get_env(:alternera, :show_navbar_memory, false) do
            Process.send_after(self(), :update_memory, @memory_check_interval)
          end

          s
        end)
      else
        socket
        |> assign(:tab_hidden, false)
        |> assign(:woke_from_hibernation, false)
      end

    socket =
      socket
      |> assign(:memory_usage, format_memory(get_memory()))
      |> assign(:rejoined?, rejoined?)
      |> assign_base_tenant_state(tenant, current_user, is_super_admin, current_uri, active_tab)
      |> assign_modal_states()
      |> assign_cert_form_states(show_extract_form, extract_form_data)
      # Initialize empty data assigns (will be populated by async load)
      |> assign_initial_data_states()
      # Load data asynchronously to improve mount performance
      |> load_tenant_data_async(tenant, active_tab)

    {:ok, socket}
  end

  defp mount_tenant_error(socket, tenant_id, error, is_super_admin) do
    Logger.error("Failed to load tenant #{tenant_id}: #{inspect(error)}")
    redirect_path = if is_super_admin, do: ~p"/admin", else: ~p"/"

    socket =
      socket
      |> notify_error("Tenant not found")
      |> redirect(to: redirect_path)

    {:ok, socket}
  end

  defp extract_mount_cert_form_state(params) do
    case {params["extract_host"], params["extract_port"]} do
      {host, port} when is_binary(host) and is_binary(port) ->
        {true, %{"host" => host, "port" => port}}

      {host, nil} when is_binary(host) ->
        {true, %{"host" => host, "port" => "443"}}

      _ ->
        {false, %{}}
    end
  end

  # Authoritative (DB, not the async settings cache) so the "no active CA"
  # banner flips the instant a cert is activated/deactivated on the Certs tab.
  defp tenant_has_active_ca?(tenant_id) do
    case TenantCertificate.get_active_for_tenant(%{tenant_id: tenant_id},
           actor: Alternera.SystemActor.new(),
           tenant: tenant_id,
           not_found_error?: false
         ) do
      {:ok, cert} when not is_nil(cert) -> true
      _ -> false
    end
  end

  defp assign_base_tenant_state(
         socket,
         tenant,
         current_user,
         is_super_admin,
         current_uri,
         active_tab
       ) do
    # Mount only, so from the mount's memberships.
    is_tenant_admin =
      TenantRole.tenant_admin?(current_user, tenant.id, socket.assigns[:mount_memberships])

    socket
    |> assign(:page_title, "Tenant: #{tenant.name}")
    |> assign(:assistant_fill, nil)
    |> assign(:recipe_from, nil)
    |> assign(:settings_scroll, nil)
    # Unsaved changes on the open settings page (`{:edited, fields}` from
    # SettingsTab), the entry picked while there were some, and its label,
    # which the page's bar asks about.
    |> assign(:settings_dirty, 0)
    |> assign(:settings_edited, MapSet.new())
    |> assign(:pending_tab, nil)
    |> assign(:leave_to, nil)
    # Find a setting (`SettingsFind`): what is typed, what it found, the pick
    # to bring into view once its page is open, and which of the open page's
    # settings show.
    |> assign(:find_query, "")
    |> assign(:find_groups, [])
    |> assign(:find_total, 0)
    |> assign(:pending_setting, nil)
    |> assign(:settings_show, :all)
    # The open group's sections drawn so far, and the section last brought
    # into view.
    |> assign(:loaded_sections, MapSet.new())
    |> assign(:shown_section, nil)
    |> assign(:current_scope, current_user)
    |> assign(:current_user, current_user)
    |> assign(:current_uri, current_uri)
    |> assign(:query_string, get_query_string(current_uri))
    |> assign(:tenant, tenant)
    |> assign(:tenant_has_active_ca, tenant_has_active_ca?(tenant.id))
    |> assign(:is_super_admin, is_super_admin)
    # Retention policies, manual cleanup and partition drop/truncate are all
    # scoped to this one tenant, so a tenant admin may run them on their own
    # data. They used to be gated on :is_super_admin, which is PRO-only — so on
    # a Free installation they were hidden from everyone, including the person
    # who owns the install. mount/3 already rejects anyone who is neither a
    # super admin nor a tenant admin here, but this is computed rather than
    # hardcoded true so it stays correct if those mount rules change.
    #
    # Membership-only (no super-admin bypass), read once here: the template
    # used to re-query it on every render of the authorization tab.
    |> assign(:is_tenant_admin, is_tenant_admin)
    |> assign(:can_manage_tenant_data, is_super_admin or is_tenant_admin)
    # The licence is installation state, not tenant state: a tenant-admin
    # membership must not be able to switch every other tenant to Free mode.
    |> assign(:can_manage_license, Alternera.Licensing.manageable_by?(current_user))
    # Without the bypass the sidebar's Admin link leads here, not to /admin,
    # so this page links to the one Admin tab such a super admin may open (C6).
    |> assign(
      :system_settings_link?,
      AlterneraWeb.AdminLive.system_only_offered?(current_user)
    )
    |> assign(:active_tab, active_tab)
    # Placeholder: handle_params/3 always runs before the first render and
    # computes the real modes.
    |> assign(
      :tab_modes,
      %{assistant: :hidden, rate_limits: :hidden, environments: :hidden, releases: :hidden}
    )
    |> assign(:editing_section, nil)
    |> assign(:form_data, %{})
    |> assign(:error, nil)
    |> assign(:timezone, TimezoneHelpers.user_timezone(current_user))
    |> assign(:defaults, Defaults.all())
    # The installation's licence card sits at the top of the Configuration
    # tab: on a Free install this page is the only one its admin can reach.
    |> LicenseCard.assign_license_card()
  end

  defp assign_modal_states(socket) do
    socket
    |> assign(:editing_member_id, nil)
    |> assign(:editing_member_role, nil)
    |> assign(:show_add_member_modal, false)
    |> assign(:add_member_form, %{"email" => "", "role" => "log_viewer"})
    |> assign(:add_member_error, nil)
    |> assign(:show_create_client_modal, false)
    |> assign(:create_client_form, %{
      "display_name" => "",
      "method_password" => "true",
      "method_ip" => "false",
      "method_client_cert" => "false",
      "auth_match" => "any"
    })
    |> assign(:create_client_error, nil)
    |> assign(:new_client, nil)
    |> assign(:show_proxy_password, false)
    |> assign(:managing_ip_user, nil)
    |> assign(:managing_ip_addresses, [])
    |> assign(:editing_client_id, nil)
    |> assign(:show_proxy_ip_modal, false)
    |> assign(:selected_client, nil)
    |> assign(:proxy_ip_addresses, [])
    |> assign(:add_ip_form, %{"ip_address" => "", "description" => ""})
    |> assign(:add_ip_error, nil)
    |> assign(:show_delete_exchanges_modal, false)
    |> assign(:exchanges_count, 0)
    |> assign(:data_stats, nil)
    |> assign(:storage_stats, %{file_count: 0, total_size_bytes: 0, total_size_mb: 0})
    |> assign(:show_cleanup_confirmation, false)
    # Environment modal state
    |> assign(:show_environment_modal, false)
    |> assign(:editing_environment, nil)
    |> assign(:environment_form, %{"name" => "", "description" => "", "color" => "#6B7280"})
    |> assign(:environment_form_error, nil)
    # Variable modal state
    |> assign(:show_variable_modal, false)
    |> assign(:editing_variable, nil)
    |> assign(:variable_form, %{
      "key" => "",
      "value" => "",
      "description" => "",
      "is_secret" => "false",
      "is_global" => "false",
      "environment_id" => nil
    })
    |> assign(:variable_form_error, nil)
  end

  defp assign_cert_form_states(socket, show_extract_form, extract_form_data) do
    socket
    |> assign(:certificates, [])
    |> assign(:has_certificates, false)
    |> assign(:show_generate_cert_form, false)
    |> assign(:show_upload_cert_form, false)
    |> assign(:selected_certificate, nil)
    |> assign(:ca_certificates, [])
    |> assign(:show_ca_cert_modal, false)
    |> assign(:selected_ca_cert, nil)
    |> assign(:show_extract_cert_form, show_extract_form)
    |> assign(:extract_form_data, extract_form_data)
    |> assign(:extracted_cert_info, nil)
    |> assign(:show_extracted_cert_review, false)
  end

  # Initialize data assigns with empty/loading states for async loading
  defp assign_initial_data_states(socket) do
    socket
    |> assign(:members, [])
    |> assign(:stats, %{member_count: 0, client_count: 0, exchange_count: 0, mock_count: 0})
    |> assign(:pending_loads, 0)
    |> assign(:default_partition_rows, nil)
    |> assign(:interval_transition, nil)
  end

  # Load tenant data asynchronously to improve mount performance
  defp load_tenant_data_async(socket, tenant, active_tab) do
    # Only trigger async load when connected (not during static render)
    if connected?(socket) do
      send(self(), {:load_tenant_data, tenant, active_tab})
    end

    socket
    |> maybe_load_storage_stats(active_tab)
  end

  # The way back to the list of tenants, for whoever has one.
  defp tenants_list(super_admin?, query_string) do
    if super_admin? and Alternera.Licensing.feature_enabled?(:multi_tenant),
      do: {"Tenants", AdminReturn.list_path("tenants", query_string)}
  end

  # Fetch functions that return data without socket (for async loading)
  defp fetch_tenant_users(tenant, current_user) do
    query =
      UserTenantMembership
      |> Ash.Query.filter(tenant_id == ^tenant.id)
      |> Ash.Query.select([:id, :tenant_id, :user_id, :role, :disabled, :joined_at])
      |> Ash.Query.load(user: Ash.Query.select(Alternera.Accounts.User, [:id, :email, :name]))

    case Ash.read(query, actor: current_user) do
      {:ok, results} ->
        Enum.map(results, fn member -> Map.put_new(member, :disabled, false) end)

      {:error, error} ->
        Logger.error("Failed to load tenant users: #{inspect(error)}")
        unless_lost(error, [])
    end
  end

  # Async data stats loading for storage tab - uses Partition.RowCounts + disk sizes
  defp load_data_stats_async(tenant, _current_user, analyze?) do
    alias Alternera.Partition.Naming

    short_id = Naming.short_tenant_id(tenant.id)

    # Map from table type atom to {prefix, retention_value}, by the number
    # the cleanup worker applies.
    retention = &Tenant.effective_retention(tenant, &1)

    table_configs = [
      {:http_exchanges, Naming.table_prefix(:http_exchanges),
       retention.(:http_exchanges_retention)},
      {:websocket_sessions, Naming.table_prefix(:websocket_sessions),
       retention.(:websocket_sessions_retention)},
      {:websocket_messages, Naming.table_prefix(:websocket_messages),
       retention.(:websocket_sessions_retention)},
      {:pipeline_executions, Naming.table_prefix(:pipeline_executions),
       retention.(:pipeline_executions_retention)},
      {:passthrough_stats, Naming.table_prefix(:passthrough_stats),
       retention.(:passthrough_stats_retention)},
      {:certificate_errors, Naming.table_prefix(:certificate_errors),
       retention.(:certificate_errors_retention)},
      {:performance_metrics, Naming.table_prefix(:performance_metrics),
       retention.(:performance_metrics_retention)},
      {:test_executions, Naming.table_prefix(:test_executions),
       retention.(:test_executions_retention)},
      {:pipeline_test_runs, Naming.table_prefix(:pipeline_test_runs),
       retention.(:test_executions_retention)},
      {:pipeline_test_results, Naming.table_prefix(:pipeline_test_results),
       retention.(:test_executions_retention)},
      {:inbound_connections, Naming.table_prefix(:inbound_connections),
       retention.(:inbound_connections_retention)},
      {:outbound_connections, Naming.table_prefix(:outbound_connections),
       retention.(:outbound_connections_retention)}
    ]

    # Single query: get estimated row counts + disk sizes for ALL tenant partitions
    pattern = "%_tenant_#{short_id}%"

    # After bulk deletes, run ANALYZE so a fallback on pg_class.reltuples
    # reflects the actual row count
    if analyze? do
      analyze_tenant_partitions(pattern)
    end

    partition_data =
      case RowCounts.partitions(pattern) do
        {:ok, rows} ->
          rows

        {:error, error} ->
          Logger.warning("Failed to query pg_class for storage stats: #{inspect(error)}")
          []
      end

    # Group partition data by table type prefix
    table_configs
    |> Enum.reduce(%{}, fn {key, prefix, retention_value}, acc ->
      tenant_prefix = "#{prefix}_tenant_#{short_id}"

      # Collect per-partition details and totals in one pass
      {total_rows, total_bytes, partitions} =
        Enum.reduce(partition_data, {0, 0, []}, fn [relname, rows, bytes],
                                                   {r_acc, b_acc, parts} ->
          if String.starts_with?(relname, tenant_prefix) do
            part = %{name: relname, rows: rows, bytes: bytes}
            {r_acc + rows, b_acc + bytes, [part | parts]}
          else
            {r_acc, b_acc, parts}
          end
        end)

      # Sort partitions by name (newest first via reverse)
      partitions = Enum.sort_by(partitions, & &1.name, :desc)

      entry = %{
        total: total_rows,
        total_bytes: total_bytes,
        partitions: partitions
      }

      entry =
        if retention_value,
          do: Map.put(entry, :retention, retention_value),
          else: entry

      Map.put(acc, key, entry)
    end)
  rescue
    error ->
      Logger.error("Failed to load data stats async: #{inspect(error)}")
      %{}
  end

  defp analyze_tenant_partitions(pattern) do
    sql = """
    SELECT format('ANALYZE %I', c.relname)
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE c.relname LIKE $1 AND c.relkind = 'r' AND n.nspname = 'public'
    """

    case Alternera.Repo.query(sql, [pattern]) do
      {:ok, %{rows: rows}} ->
        Enum.each(rows, fn [stmt] ->
          Alternera.Repo.query(stmt, [])
        end)

      {:error, error} ->
        Logger.warning("Failed to ANALYZE tenant partitions: #{inspect(error)}")
    end
  end

  defp fetch_tenant_stats(tenant, current_user) do
    # Small tables — exact counts are fast
    mock_count =
      try do
        Test
        |> Ash.Query.new()
        |> Ash.count!(actor: current_user, tenant: tenant.id)
      rescue
        error ->
          Logger.error("Failed to count for the tenant's cards: #{Exception.message(error)}")
          unless_lost(error, 0)
      end

    client_count =
      try do
        Client
        |> Ash.Query.filter(tenant_id == ^tenant.id)
        |> Ash.count!(actor: current_user, tenant: tenant.id)
      rescue
        error ->
          Logger.error("Failed to count for the tenant's cards: #{Exception.message(error)}")
          unless_lost(error, 0)
      end

    # The figure the Storage tab shows (`RowCounts`), so the card and the tab
    # agree; the tab re-syncs the card whenever it loads.
    %{
      member_count: 0,
      client_count: client_count,
      exchange_count: estimated_exchange_count(tenant),
      mock_count: mock_count
    }
  end

  # The task fails when the database is gone, and its handler has it done again.
  defp unless_lost(error, otherwise) do
    if OfflineGuard.lost?(error),
      do: raise(DBConnection.ConnectionError, OfflineGuard.nothing_read()),
      else: otherwise
  end

  defp estimated_exchange_count(tenant) do
    alias Alternera.Partition.Naming

    pattern =
      "#{Naming.table_prefix(:http_exchanges)}_tenant_#{Naming.short_tenant_id(tenant.id)}%"

    case RowCounts.total(pattern) do
      {:ok, count} ->
        count

      {:error, error} ->
        Logger.warning("Failed to estimate exchange count for stat card: #{inspect(error)}")
        unless_lost(error, 0)
    end
  end

  @impl true
  def handle_params(params, uri, socket) do
    # The assistant's two parameters (spec 058) act once, on the connected
    # render, and then leave the URL: a reload must not fill a form again or
    # jump to a card again. The first, disconnected render leaves them be:
    # taking the proposal there would spend it on a page that is thrown away,
    # and a patch there becomes an HTTP redirect.
    {assistant_params, params} =
      if connected?(socket),
        do: Map.split(params, @assistant_params),
        else: {%{}, Map.drop(params, @assistant_params)}

    active_tab = params["tenants_tab"] || socket.assigns.active_tab || @default_tab
    %{active_tab: from_tab, pending_setting: picked} = socket.assigns
    {show_extract_form, extract_form_data} = extract_cert_form_state(params, socket)

    tab_modes = tab_modes(socket.assigns[:tenant])
    {active_tab, params, fallback?} = resolve_active_tab(tab_modes, active_tab, params)

    # Rebuild rather than taking the raw browser URI, exactly as mount does:
    # `current_uri` is what the sidebar carries to other pages, and it has to
    # keep this tenant's AdminReturn stamp. Same for `query_string`, which
    # otherwise stayed frozen at its mount-time value across tab switches.
    current_uri =
      case socket.assigns[:tenant] do
        %{id: tenant_id} -> build_tenant_uri(tenant_id, params)
        _ -> uri
      end

    socket =
      socket
      |> assign(:active_tab, active_tab)
      |> clear_pending_tab()
      |> assign(:tab_modes, tab_modes)
      |> assign(:current_uri, current_uri)
      |> assign(:query_string, get_query_string(current_uri))
      |> assign(:show_extract_cert_form, show_extract_form)
      |> assign(:extract_form_data, extract_form_data)
      # Passed to the certificate tabs, which open their modal from it.
      |> assign(:viewer_params, Map.take(params, @viewer_params))
      |> maybe_load_storage_stats(active_tab)
      |> LicenseCard.refresh_license_status()
      |> take_assistant_fill(assistant_params["assistant_fill"])
      |> scroll_to_group(assistant_params["group"])
      |> follow_resolved_page(active_tab, params)
      |> forget_dirty_on_new_page(from_tab)
      |> take_recipe_from(assistant_params["recipe_from"])
      |> close_find()
      |> show_all_on_new_page(from_tab)
      |> load_open_section(from_tab)
      |> bring_into_view(picked, assistant_params)

    socket =
      if fallback? or assistant_params != %{},
        do: push_patch(socket, to: socket.assigns.current_uri, replace: true),
        else: socket

    {:noreply, socket}
  end

  # A form reports its unsaved count while it is mounted, and reports nothing
  # when it unmounts. Another group (reached by Back, a patch link or a
  # redirect, not the side navigation, which asks first) starts with nothing
  # unsaved, or the navigation's leave question would hold every click while
  # no bar shows it; its own form reports what it has after this.
  defp forget_dirty_on_new_page(socket, from_tab) do
    if same_group?(socket, from_tab),
      do: socket,
      else: socket |> assign(:settings_dirty, 0) |> assign(:settings_edited, MapSet.new())
  end

  defp show_all_on_new_page(socket, from_tab) do
    if socket.assigns.active_tab == from_tab,
      do: socket,
      else: assign(socket, :settings_show, :all)
  end

  defp active_group(%{assigns: assigns}),
    do: Groups.group_of(assigns.active_tab, assigns.tab_modes)

  defp same_group?(socket, tab),
    do: active_group(socket) == Groups.group_of(tab, socket.assigns.tab_modes)

  # After a reconnect every section of the group is drawn at once: LiveView
  # gives back what was typed in a form only if the form is in the first
  # render, and which sections were open is not known. The page stays where
  # it was scrolled to.
  defp load_open_section(%{assigns: %{rejoined?: true}} = socket, _from_tab) do
    group = active_group(socket)
    %{active_tab: tab, tab_modes: tab_modes} = socket.assigns

    socket
    |> assign(:rejoined?, false)
    |> assign(:active_group, group)
    |> assign(:shown_section, tab)
    |> assign(:loaded_sections, MapSet.new([tab | Groups.shown(group, tab_modes)]))
  end

  # Another group starts with only the section it was opened at, and the one
  # whose certificate the address opens.
  defp load_open_section(socket, from_tab) do
    loaded = if same_group?(socket, from_tab), do: socket.assigns.loaded_sections, else: []

    viewed =
      for {param, _id} <- socket.assigns.viewer_params, do: Map.fetch!(@viewer_sections, param)

    loaded = viewed ++ Enum.to_list(loaded)

    socket
    |> assign(:active_group, active_group(socket))
    |> assign(
      :loaded_sections,
      MapSet.new([socket.assigns.active_tab | loaded])
    )
  end

  # The setting picked in Find a setting, once its page is the open one; or
  # the section the address names, when it is another than last time. A
  # `?group=` card and an assistant's proposal bring their own card into view.
  defp bring_into_view(
         %{assigns: %{active_tab: tab}} = socket,
         %{tab: tab, card: card} = entry,
         _
       )
       when is_binary(card),
       do: socket |> assign(:shown_section, tab) |> reveal_setting(entry)

  defp bring_into_view(%{assigns: %{active_tab: tab, shown_section: tab}} = socket, _, _),
    do: socket

  defp bring_into_view(socket, _picked, assistant_params) do
    %{active_tab: tab, shown_section: before} = socket.assigns
    own_card? = Enum.any?(["group", "assistant_fill"], &is_map_key(assistant_params, &1))
    socket = assign(socket, :shown_section, tab)

    # A first visit to a group's first section is at the top already.
    if own_card? or (before == nil and tab == first_section(socket)),
      do: socket,
      else: show_section(socket, tab)
  end

  defp first_section(socket) do
    socket
    |> active_group()
    |> Groups.shown(socket.assigns.tab_modes)
    |> List.first()
  end

  defp show_section(socket, tab), do: push_event(socket, "sections:show", %{section: tab})

  defp reveal_setting(socket, entry),
    do: push_event(socket, "settings:reveal", %{field: entry.reveal, card: entry.card})

  # Empties the box and brings the page back.
  defp close_find(%{assigns: %{find_query: ""}} = socket), do: socket

  defp close_find(socket) do
    socket
    |> assign(:find_query, "")
    |> assign(:find_groups, [])
    |> push_event("settings:find_clear", %{})
  end

  # The settings are read again for each search: a save or a licence change
  # under an open page is in the next one.
  defp find_settings(socket, query) do
    %{tenant: tenant, tab_modes: tab_modes} = socket.assigns

    if String.trim(query) == "" do
      socket |> assign(:find_query, "") |> assign(:find_groups, [])
    else
      entries = SettingsIndex.entries(tenant, tab_modes)

      socket
      |> assign(:find_query, query)
      |> assign(:find_total, length(entries))
      |> assign(:find_groups, SettingsIndex.search(entries, query, tab_modes))
    end
  end

  # Another group's setting with unsaved changes in this one asks first, in
  # the page's own bar, as the navigation does.
  defp open_setting(socket, entry) do
    socket = close_find(socket)

    cond do
      entry.tab == socket.assigns.active_tab ->
        socket = assign(socket, :settings_show, :all)

        {:noreply,
         if(entry.card, do: reveal_setting(socket, entry), else: show_section(socket, entry.tab))}

      socket.assigns.settings_dirty > 0 and not same_group?(socket, entry.tab) ->
        {:noreply, socket |> ask_to_leave(entry.tab) |> assign(:pending_setting, entry)}

      true ->
        socket |> assign(:pending_setting, entry) |> patch_to_tab(entry.tab)
    end
  end

  defp ask_to_leave(socket, tab) do
    socket
    |> assign(:pending_tab, tab)
    |> assign(:pending_setting, nil)
    |> assign(:leave_to, Map.get(@tab_labels, tab, "another page"))
  end

  # The groups whose settings can be shown in part; General's form is the
  # tenant's name and slug.
  @filtered_groups ~w(proxy testing operations)

  # A proposal or `?group=` can open another page than the URL names
  # (`?tenants_tab=settings&group=monitor` belongs on Display). The URL the
  # patch below replaces this one with must name that page, or the next
  # `handle_params` would go back to the one the link named.
  defp follow_resolved_page(socket, active_tab, params) do
    case socket.assigns do
      %{active_tab: ^active_tab} ->
        socket

      %{active_tab: page, tenant: %{id: tenant_id}} ->
        current_uri = build_tenant_uri(tenant_id, Map.put(params, "tenants_tab", page))

        socket
        |> assign(:current_uri, current_uri)
        |> assign(:query_string, get_query_string(current_uri))
        |> maybe_load_storage_stats(page)

      _ ->
        socket
    end
  end

  # A proposal's link (spec 058, R4): the conversation's server hands the
  # proposal to its user, once, for this tenant; the settings tab opens the
  # form and fills it. Anything else is a notice and nothing more.
  defp take_assistant_fill(socket, nil), do: socket

  defp take_assistant_fill(socket, param) do
    %{current_user: user} = socket.assigns
    tenant = socket.assigns[:tenant] || %{id: nil}

    with %{id: tenant_id} when is_binary(tenant_id) <- tenant,
         {:ok, {conversation_id, proposal_id}} <- ConversationServer.parse_fill_param(param),
         {:ok, proposal} <-
           ConversationServer.take_proposal(conversation_id, proposal_id, user.id, tenant_id) do
      socket
      |> assign(:active_tab, SettingsTab.page_of(to_string(proposal.section)) || "settings")
      |> assign(:assistant_fill, Map.put(proposal, :ref, System.unique_integer([:positive])))
    else
      error ->
        # The parameter comes from the URL: logged short.
        Logger.warning(
          "Assistant form proposal #{String.slice(inspect(param), 0, 100)} " <>
            "not opened for user #{user.id} " <>
            "in tenant #{tenant.id}: #{inspect(error)}"
        )

        notify_error(
          socket,
          "This change from the assistant is no longer available. Ask the assistant to prepare it again."
        )
    end
  end

  # `?recipe_from=<pipeline id>`: the Recipes page opens its editor
  # filled from the pipeline, once per link (`ref`); the page reads the
  # pipeline, as the current user, and refuses what it may not.
  defp take_recipe_from(socket, nil), do: socket

  defp take_recipe_from(%{assigns: %{tab_modes: %{assistant: :hidden}}} = socket, pipeline_id) do
    Logger.warning(
      "Save as recipe from pipeline #{String.slice(inspect(pipeline_id), 0, 100)} ignored: " <>
        "the assistant is not licensed"
    )

    socket
  end

  defp take_recipe_from(socket, pipeline_id) do
    socket
    |> assign(:active_tab, "assistant_recipes")
    |> assign(:recipe_from, %{
      pipeline_id: pipeline_id,
      ref: System.unique_integer([:positive])
    })
  end

  # `?group=<section>`: bring a settings card into view.
  defp scroll_to_group(socket, nil), do: socket

  defp scroll_to_group(socket, group) do
    if group in SettingsTab.sections() do
      socket
      |> assign(:active_tab, SettingsTab.page_of(group))
      |> assign(:settings_scroll, {group, System.unique_integer([:positive])})
    else
      Logger.warning("Tenant page ignored an unknown settings group #{inspect(group)}")
      socket
    end
  end

  # A hidden entry's id in the URL (a bookmark, a stale link, a licence that
  # lapsed under an open page) lands on the default entry instead of an empty
  # page. The ids of the old tab bar are the ids of the entries that took
  # their place (Configuration's `settings` is the Settings page), so an old
  # link opens where its content now is.
  #
  # The old Assistant sub-tab bar's `assistant_tab` opens the entry that took
  # the sub-tab's place, and leaves the URL.
  defp resolve_active_tab(tab_modes, active_tab, params) do
    {legacy, params} = Map.pop(params, "assistant_tab")

    active_tab =
      if active_tab == "assistant",
        do: Map.get(@legacy_assistant_tabs, legacy, active_tab),
        else: active_tab

    cond do
      tab_hidden?(tab_modes, active_tab) ->
        {@default_tab, Map.put(params, "tenants_tab", @default_tab), true}

      legacy != nil ->
        {active_tab, Map.put(params, "tenants_tab", active_tab), true}

      true ->
        {active_tab, params, false}
    end
  end

  # `:licensed` or `:hidden` for the Assistant entry, for what the
  # environments licence and the Releases feature show, and for Rate limits,
  # which also shows while a lapsed tenant still stores limits. Recomputed on
  # every navigation: the licence can change under an open page.
  defp tab_modes(tenant) do
    rate_limits? = match?(%Tenant{}, tenant) and SettingsTab.rate_limits_shown?(tenant)

    environments =
      if Alternera.Licensing.feature_enabled?(:environments), do: :licensed, else: :hidden

    %{
      assistant: if(Availability.licensed?(), do: :licensed, else: :hidden),
      rate_limits: if(rate_limits?, do: :licensed, else: :hidden),
      environments: environments,
      simulator: if("simulator" in features_off(tenant), do: :hidden, else: :licensed),
      # The Git repository carries releases between environments.
      releases: if("releases" in features_off(tenant), do: :hidden, else: environments)
    }
  end

  defp features_off(%{features_off: off}) when is_list(off), do: off
  defp features_off(_tenant), do: []

  # An id that is no section at all is not hidden: the page says it is unknown.
  defp tab_hidden?(tab_modes, active_tab),
    do: Groups.group_of(active_tab, tab_modes) != nil and not Groups.shown?(active_tab, tab_modes)

  defp extract_cert_form_state(params, socket) do
    case {params["extract_host"], params["extract_port"]} do
      {host, port} when is_binary(host) and is_binary(port) ->
        {true, %{"host" => host, "port" => port}}

      {host, nil} when is_binary(host) ->
        {true, %{"host" => host, "port" => "443"}}

      _ ->
        {socket.assigns[:show_extract_cert_form] || false,
         socket.assigns[:extract_form_data] || %{}}
    end
  end

  # Storage stats are loaded by the StorageTab component itself asynchronously
  # to avoid blocking the page load. The component uses Task.async_stream for
  # parallel counting. Do NOT load them here synchronously.
  defp maybe_load_storage_stats(socket, _active_tab), do: socket

  # Async data loading handler - fires off non-blocking tasks for members and stats
  @impl true
  # A certificate tab's viewer modal (spec 066, `ViewerModalParam`). Opening
  # adds a history entry, so Back closes the modal; closing one the URL
  # opened, or a refused value, replaces the entry.
  def handle_info({:viewer_modal, param, outcome}, socket) when param in @viewer_params do
    params =
      case URI.parse(socket.assigns.current_uri) do
        %URI{query: nil} -> %{}
        %URI{query: query} -> URI.decode_query(query)
      end

    current_uri =
      build_tenant_uri(
        socket.assigns.tenant.id,
        ViewerModalParam.next_params(params, param, outcome)
      )

    if current_uri == socket.assigns.current_uri do
      {:noreply, socket}
    else
      {:noreply,
       socket
       |> assign(:current_uri, current_uri)
       |> push_patch(to: current_uri, replace: ViewerModalParam.replace?(outcome))}
    end
  end

  def handle_info({:load_tenant_data, tenant, _active_tab}, socket) do
    OfflineGuard.needs_database!()
    current_user = socket.assigns.current_user

    # Only fetch data the parent template actually uses: members + stats
    {:noreply,
     socket
     |> assign(:pending_loads, 2)
     |> start_async(:members, fn -> fetch_tenant_users(tenant, current_user) end)
     |> start_async(:stats, fn -> fetch_tenant_stats(tenant, current_user) end)}
  end

  # Component notification handlers
  def handle_info({:members_tab_notify, msg}, socket) do
    handle_component_notification(socket, msg)
  end

  def handle_info({:clients_tab_notify, msg}, socket) do
    # Mirror of the certificates -> users refresh below: creating or editing a
    # client can bind or release access certificates, which the sibling
    # section renders.
    case msg do
      {:success, _} ->
        send_update(AccessCertificatesTab,
          id: "access-certificates-tab",
          reload_certificates: true
        )

      _ ->
        :ok
    end

    handle_component_notification(socket, msg)
  end

  # A reverse site changed in the Workbench: an open Sites page reads its
  # list again (another page reads it when it next mounts).
  def handle_info({:reverse_sites_changed, _tenant_id}, socket) do
    if "reverse_sites" in socket.assigns.loaded_sections,
      do: send_update(ReverseSitesTab, id: "reverse-sites-tab", reload_sites: true)

    {:noreply, socket}
  end

  # A client changed in the Workbench: its row, and the certificates it
  # may have bound or released, are read again.
  def handle_info({:clients_changed, _tenant_id}, socket) do
    send_update(ClientsTab, id: "clients-tab", reload_clients: true)
    send_update(AccessCertificatesTab, id: "access-certificates-tab", reload_certificates: true)
    {:noreply, socket}
  end

  def handle_info({:api_tab_notify, msg}, socket) do
    handle_component_notification(socket, msg)
  end

  def handle_info({:certificates_tab_notify, msg}, socket) do
    # A cert was activated/deactivated/deleted — recompute the active-CA state
    # (authoritative DB read) so the "no active CA" banner appears/disappears.
    socket =
      assign(socket, :tenant_has_active_ca, tenant_has_active_ca?(socket.assigns.tenant.id))

    handle_component_notification(socket, msg)
  end

  # The open settings page's count of unsaved changes: picking another entry
  # asks first while it is above zero.
  def handle_info({:settings_tab_notify, {:edited, fields}}, socket) do
    count = MapSet.size(fields)
    socket = socket |> assign(:settings_dirty, count) |> assign(:settings_edited, fields)
    {:noreply, if(count == 0, do: clear_pending_tab(socket), else: socket)}
  end

  def handle_info({:settings_tab_notify, {:dirty, count}}, socket) do
    socket = assign(socket, :settings_dirty, count)
    {:noreply, if(count == 0, do: clear_pending_tab(socket), else: socket)}
  end

  # The key exchange policy form counts its unsaved changes like the
  # settings pages, so the side navigation asks before it is left.
  def handle_info({:key_exchange_tab_notify, {:dirty, count}}, socket) do
    socket = assign(socket, :settings_dirty, count)
    {:noreply, if(count == 0, do: clear_pending_tab(socket), else: socket)}
  end

  def handle_info({:key_exchange_tab_notify, msg}, socket) do
    handle_component_notification(socket, msg)
  end

  # A tenant saved here can change which entries exist (a rate-limit reset,
  # Releases switched).
  def handle_info({tab, {:tenant_updated, tenant}}, socket)
      when tab in [:settings_tab_notify, :features_tab_notify] do
    {:noreply, assign_changed_tenant(socket, tenant)}
  end

  def handle_info({:features_tab_notify, msg}, socket) do
    handle_component_notification(socket, msg)
  end

  def handle_info({:settings_tab_notify, msg}, socket) do
    handle_component_notification(socket, msg)
  end

  def handle_info({:conventions_section_notify, msg}, socket) do
    reload_context_report(socket, msg)
    handle_component_notification(socket, msg)
  end

  def handle_info({:context_section_notify, msg}, socket) do
    handle_component_notification(socket, msg)
  end

  def handle_info({:recipes_section_notify, msg}, socket) do
    reload_context_report(socket, msg)
    handle_component_notification(socket, msg)
  end

  # The Recipes page's history offers no Restore (a restore would skip
  # the check every save of a recipe's texts runs); a forged event lands here.
  def handle_info({:version_restore_refused, _resource_id}, socket) do
    {:noreply, put_flash(socket, :error, "A recipe's version is not restored; edit and save it")}
  end

  def handle_info({:version_restored, _resource_id}, socket) do
    %{tenant: %{id: tenant_id}, current_user: user} = socket.assigns

    # The settings form above the history shows the restored values.
    socket =
      case load_tenant(tenant_id, user) do
        {:ok, tenant} ->
          assign_changed_tenant(socket, tenant)

        {:error, error} ->
          Logger.error("Tenant #{tenant_id} not read after a restore: #{inspect(error)}")
          socket
      end

    {:noreply, put_flash(socket, :info, "Version restored successfully")}
  end

  def handle_info({:version_restore_failed, _resource_id}, socket) do
    {:noreply, put_flash(socket, :error, "Failed to restore version")}
  end

  def handle_info({:ssl_verification_tab_notify, msg}, socket) do
    handle_component_notification(socket, msg)
  end

  def handle_info({:variables_tab_notify, msg}, socket) do
    handle_component_notification(socket, msg)
  end

  def handle_info({:environments_tab_notify, msg}, socket) do
    # Variables has a column for each environment, on the same page while
    # Releases is off.
    if match?({:success, _}, msg) and "variables" in socket.assigns.loaded_sections,
      do: send_update(VariablesTab, id: "variables-tab", reload_environments: true)

    handle_component_notification(socket, msg)
  end

  def handle_info({:authorization_tab_notify, msg}, socket) do
    handle_component_notification(socket, msg)
  end

  def handle_info({:reverse_sites_tab_notify, msg}, socket) do
    handle_component_notification(socket, msg)
  end

  def handle_info({:server_certificates_tab_notify, msg}, socket) do
    # Both components render on the reverse_sites tab. Every success from the
    # certificates section is a list mutation (upload/generate/delete), so
    # refresh the sibling site form's certificate dropdown.
    case msg do
      {:success, _} ->
        send_update(ReverseSitesTab, id: "reverse-sites-tab", reload_certificates: true)

      _ ->
        :ok
    end

    handle_component_notification(socket, msg)
  end

  def handle_info({:trusted_issuers_tab_notify, msg}, socket) do
    handle_component_notification(socket, msg)
  end

  def handle_info({:usage_plans_tab_notify, msg}, socket) do
    # The issuer form of the sibling section offers the plans; the Workbench's
    # client and site forms read them each time they open.
    if match?({:success, _}, msg) and "tokens" in socket.assigns.loaded_sections,
      do: send_update(TrustedIssuersTab, id: "trusted-issuers-tab", reload_usage_plans: true)

    handle_component_notification(socket, msg)
  end

  def handle_info({:simulator_tab_notify, msg}, socket) do
    handle_component_notification(socket, msg)
  end

  def handle_info({:signing_keys_tab_notify, msg}, socket) do
    handle_component_notification(socket, msg)
  end

  def handle_info({:token_endpoint_section_notify, msg}, socket) do
    handle_component_notification(socket, msg)
  end

  def handle_info({:client_certificates_tab_notify, msg}, socket) do
    handle_component_notification(socket, msg)
  end

  def handle_info({:access_certificates_tab_notify, msg}, socket) do
    # Both components render on the proxy tab. Every success from the access
    # certificates section is a registration mutation (register/generate/
    # delete/activate/deactivate), so refresh the sibling user rows' cert-count
    # indicators and no-cert warnings.
    case msg do
      {:success, _} ->
        send_update(ClientsTab, id: "clients-tab", reload_clients: true)

      _ ->
        :ok
    end

    handle_component_notification(socket, msg)
  end

  def handle_info({:storage_tab_notify, msg}, socket) do
    handle_component_notification(socket, msg)
  end

  # Async storage tab data loading - runs count queries in parallel
  def handle_info({:load_storage_tab_data, tenant_id}, socket) do
    load_storage_tab_data(socket, tenant_id, analyze: false)
  end

  def handle_info({:load_storage_tab_data, tenant_id, opts}, socket) do
    load_storage_tab_data(socket, tenant_id, opts)
  end

  def handle_info({:storage_tab_data_loaded, tenant_id, stats, default_rows, transition}, socket) do
    # Verify we're still on the same tenant before updating
    if socket.assigns.tenant.id == tenant_id do
      # Sync exchange_count in stat card from storage tab data
      # so both always show the same number
      exchange_count =
        case Map.get(stats, :http_exchanges) do
          %{total: total} when is_integer(total) -> total
          _ -> socket.assigns.stats.exchange_count
        end

      {:noreply,
       socket
       |> assign(:data_stats, stats)
       |> assign(:default_partition_rows, default_rows)
       |> assign(:interval_transition, transition)
       |> assign(:stats, %{socket.assigns.stats | exchange_count: exchange_count})}
    else
      {:noreply, socket}
    end
  end

  # A manual cleanup of this tenant finished: say what it removed and reload
  # the storage figures it changed.
  def handle_info({:manual_cleanup_finished, tenant_id, result}, socket) do
    if socket.assigns.tenant.id == tenant_id do
      send(self(), {:load_storage_tab_data, tenant_id})

      case StorageTab.cleanup_result_message(result) do
        {:success, message} -> {:noreply, notify_success(socket, message)}
        {:warning, message} -> {:noreply, notify_warning(socket, message)}
        {:error, message} -> {:noreply, notify_error(socket, message)}
      end
    else
      {:noreply, socket}
    end
  end

  # Memory monitoring - don't reschedule if tab is hidden (allows hibernation)
  @impl true
  def handle_info(:update_memory, socket) do
    unless socket.assigns.tab_hidden do
      Process.send_after(self(), :update_memory, @memory_check_interval)
    end

    {:noreply, assign(socket, :memory_usage, format_memory(get_memory()))}
  end

  # Catch-all for unexpected messages - helps diagnose wake-up issues
  def handle_info(unexpected_msg, socket) do
    Logger.error(
      "[TenantShowLive] Received unexpected message: #{inspect(unexpected_msg, limit: 200)}"
    )

    {:noreply, socket}
  end

  defp load_storage_tab_data(socket, tenant_id, opts) do
    AlterneraWeb.OfflineGuard.needs_database!()

    if socket.assigns.tenant.id == tenant_id do
      liveview_pid = self()
      tenant = socket.assigns.tenant
      current_user = socket.assigns.current_user
      analyze? = Keyword.get(opts, :analyze, false)

      Task.start(fn ->
        stats = load_data_stats_async(tenant, current_user, analyze?)
        default_rows = PartitionManager.count_default_partition_rows(tenant_id)

        transition =
          PartitionManager.pending_interval_transition(
            tenant.id,
            tenant.partition_interval || :week
          )

        send(liveview_pid, {:storage_tab_data_loaded, tenant_id, stats, default_rows, transition})
      end)
    end

    {:noreply, socket}
  end

  # A changed tenant can have other sections, and its History has a new line.
  defp assign_changed_tenant(socket, tenant) do
    if "history" in socket.assigns.loaded_sections,
      do:
        send_update(AlterneraWeb.Components.VersionHistory,
          id: "tenant-settings-history",
          loading: true
        )

    socket = socket |> assign(:tenant, tenant) |> assign(:tab_modes, tab_modes(tenant))
    assign(socket, :active_group, active_group(socket))
  end

  # Context counts and measures the conventions and recipes below and above it.
  defp reload_context_report(socket, msg) when msg == :switched or elem(msg, 0) == :success do
    if "assistant_context" in socket.assigns.loaded_sections,
      do:
        send_update(AlterneraWeb.TenantShow.ContextSection,
          id: "tenant-context-section",
          reload_report: true
        )
  end

  defp reload_context_report(_socket, _msg), do: :ok

  defp handle_component_notification(socket, {:success, message}) do
    {:noreply, notify_success(socket, message)}
  end

  defp handle_component_notification(socket, {:error, message}) do
    {:noreply, notify_error(socket, message)}
  end

  defp handle_component_notification(socket, {:warning, message}) do
    {:noreply, notify_warning(socket, message)}
  end

  defp handle_component_notification(socket, {:info, message}) do
    {:noreply, notify_info(socket, message)}
  end

  defp handle_component_notification(socket, {:tenant_updated, updated_tenant}) do
    {:noreply, assign_changed_tenant(socket, updated_tenant)}
  end

  defp handle_component_notification(socket, {:interval_transition_updated, transition}) do
    {:noreply, assign(socket, :interval_transition, transition)}
  end

  defp handle_component_notification(socket, _msg) do
    {:noreply, socket}
  end

  @impl true
  def handle_async(:members, {:ok, members}, socket) do
    pending = socket.assigns.pending_loads - 1
    stats = %{socket.assigns.stats | member_count: length(members)}

    socket =
      socket
      |> assign(:members, members)
      |> assign(:stats, stats)
      |> assign(:pending_loads, pending)

    {:noreply, socket}
  end

  def handle_async(:stats, {:ok, stats_base}, socket) do
    pending = socket.assigns.pending_loads - 1
    stats = %{stats_base | member_count: length(socket.assigns.members)}

    socket =
      socket
      |> assign(:stats, stats)
      |> assign(:pending_loads, pending)

    {:noreply, socket}
  end

  def handle_async(load, {:exit, reason}, socket) do
    Logger.error("Tenant page: loading #{load} failed: #{inspect(reason)}")

    with true <- load in [:members, :stats],
         {%DBConnection.ConnectionError{}, _stacktrace} <- reason do
      message = {:load_tenant_data, socket.assigns.tenant, socket.assigns.active_tab}
      Process.send_after(self(), message, @read_again_ms)
    end

    {:noreply, update(socket, :pending_loads, &(&1 - 1))}
  end

  @impl true
  # Leaving a group with unsaved changes asks first, in the page's own bar
  # (`leave_to`); its two buttons answer below. The section the address names
  # is brought back into view: the page may have been scrolled away from it.
  def handle_event("switch_tab", %{"tab" => tab}, socket) do
    cond do
      tab == socket.assigns.active_tab ->
        {:noreply,
         socket
         |> close_find()
         |> clear_pending_tab()
         |> assign(:settings_show, :all)
         |> show_section(tab)}

      socket.assigns.settings_dirty > 0 and not same_group?(socket, tab) ->
        {:noreply, socket |> close_find() |> ask_to_leave(tab)}

      true ->
        patch_to_tab(socket, tab)
    end
  end

  # A placeholder came near the window (`PageSections`).
  def handle_event("load_section", %{"tab" => tab}, socket) do
    if is_binary(tab) and tab in Groups.shown(active_group(socket), socket.assigns.tab_modes),
      do: {:noreply, update(socket, :loaded_sections, &MapSet.put(&1, tab))},
      else: {:noreply, socket}
  end

  def handle_event("find_setting", %{"q" => query}, socket) when is_binary(query) do
    {:noreply, find_settings(socket, query)}
  end

  # Enter in the box opens the first result. The submitted text is searched
  # again: the box waits a moment before it sends what is typed.
  def handle_event("open_first_setting", %{"q" => query}, socket) when is_binary(query) do
    socket = find_settings(socket, query)

    case socket.assigns.find_groups do
      [{_tab, _group, _label, [entry | _]} | _] -> open_setting(socket, entry)
      [] -> {:noreply, socket}
    end
  end

  def handle_event("open_setting", %{"id" => id}, socket) do
    entries = SettingsIndex.entries(socket.assigns.tenant, socket.assigns.tab_modes)

    case Enum.find(entries, &(&1.id == id)) do
      nil ->
        Logger.warning(
          "Find a setting: no setting #{String.slice(inspect(id), 0, 100)} " <>
            "in tenant #{socket.assigns.tenant.id}"
        )

        {:noreply, socket |> close_find() |> notify_warning("That setting is no longer here")}

      entry ->
        open_setting(socket, entry)
    end
  end

  def handle_event("show_settings", %{"show" => show}, socket) do
    show =
      case show do
        "not_default" -> :not_default
        "unsaved" -> :unsaved
        _ -> :all
      end

    {:noreply, assign(socket, :settings_show, show)}
  end

  def handle_event("keep_editing", _params, socket) do
    {:noreply, clear_pending_tab(socket)}
  end

  def handle_event("discard_and_leave", _params, socket) do
    %{pending_tab: pending_tab, pending_setting: setting} = socket.assigns

    case pending_tab do
      nil ->
        {:noreply, socket}

      tab ->
        socket
        |> assign(:settings_dirty, 0)
        |> assign(:settings_edited, MapSet.new())
        |> clear_pending_tab()
        |> assign(:pending_setting, setting)
        |> patch_to_tab(tab)
    end
  end

  def handle_event("delete_tenant", _params, socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    # Only PRO super admins can delete tenants. The preconditions (disabled,
    # no other members, content and credentials removed) are enforced by the
    # Tenant :destroy action itself — the error names what is still left.
    if current_user.is_super_admin and
         Alternera.Licensing.feature_enabled?(:super_admin_bypass) do
      case Ash.destroy(tenant, actor: current_user) do
        :ok ->
          socket =
            socket
            |> notify_success("Tenant deleted successfully")
            |> redirect(to: ~p"/admin")

          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to delete tenant #{tenant.id}: #{inspect(error)}")
          {:noreply, notify_error(socket, format_ash_error(error))}
      end
    else
      {:noreply, notify_error(socket, "You must be a super admin to delete tenants")}
    end
  end

  def handle_event("toggle_tenant_disabled", _params, socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    if current_user.is_super_admin and
         Alternera.Licensing.feature_enabled?(:super_admin_bypass) do
      toggle_tenant_status(socket, tenant)
    else
      {:noreply, notify_error(socket, "You must be a super admin to perform this action")}
    end
  end

  def handle_event("run_gc", _params, socket) do
    :erlang.garbage_collect(self())
    {:noreply, assign(socket, :memory_usage, format_memory(get_memory()))}
  end

  # The licence card's form. Same rule as the one that hides the controls:
  # `Licensing.manageable_by?/1`, not the tenant role.
  def handle_event("license_" <> _ = event, params, socket) do
    if socket.assigns.can_manage_license do
      # A key installed or removed here changes which tabs exist.
      with {:noreply, socket} <- LicenseCard.handle_event(event, params, socket) do
        {:noreply, assign(socket, :tab_modes, tab_modes(socket.assigns.tenant))}
      end
    else
      {:noreply,
       notify_error(socket, "Only the installation's administrator can change the license")}
    end
  end

  # Private helper functions

  defp patch_to_tab(socket, tab) do
    # Parse current URI to get existing query params
    uri = URI.parse(socket.assigns.current_uri)

    existing_params =
      case uri.query do
        nil -> %{}
        query -> URI.decode_query(query)
      end

    # Update tab parameter. A viewer modal belongs to the tab it opened on
    # (spec 066), so leaving the tab closes it.
    updated_params =
      existing_params
      |> Map.put("tenants_tab", tab)
      |> Map.drop(@viewer_params)

    # Build new URI with tenant_id
    tenant_id = socket.assigns.tenant.id
    new_uri = build_tenant_uri(tenant_id, updated_params)

    # The assistant's fill and scroll belong to the page they opened.
    {:noreply,
     socket
     |> assign(:assistant_fill, nil)
     |> assign(:settings_scroll, nil)
     |> push_patch(to: new_uri)}
  end

  defp clear_pending_tab(socket) do
    socket
    |> assign(:pending_tab, nil)
    |> assign(:pending_setting, nil)
    |> assign(:leave_to, nil)
  end

  defp found_count(groups),
    do:
      groups |> Enum.map(fn {_tab, _group, _label, entries} -> length(entries) end) |> Enum.sum()

  defp filtered_group?(group), do: group in @filtered_groups

  # Where each section of a group starts, for the `PageSections` hook.
  defp section_anchors(group, tab_modes),
    do: group |> Groups.shown(tab_modes) |> Enum.map(&[&1, Groups.anchor(&1)]) |> Jason.encode!()

  # "1 member", "5 members", "49,542 requests".
  defp count_label(1, singular, _plural), do: "1 " <> singular
  defp count_label(count, _singular, plural), do: format_integer(count) <> " " <> plural

  # Whether this page's tenant is the one the session works in, which is
  # the one the monitor and Tests show.
  defp current_tenant?(assigns) do
    match?(%{id: id} when id == assigns.tenant.id, assigns[:current_tenant])
  end

  defp toggle_tenant_status(socket, tenant) do
    case Ash.update(tenant, %{disabled: !tenant.disabled},
           action: :update,
           actor: socket.assigns.current_user
         ) do
      {:ok, updated_tenant} -> handle_tenant_toggle_success(socket, tenant, updated_tenant)
      {:error, error} -> handle_tenant_toggle_error(socket, error)
    end
  end

  # Disabling a tenant does not touch its API keys or clients: the proxy
  # authenticator and the MCP tenant plug already refuse a disabled tenant on
  # every lookup, so each key and client keeps its own enabled state and
  # Enable Tenant restores exactly what was there before.
  defp handle_tenant_toggle_success(socket, tenant, updated_tenant) do
    current_user = socket.assigns.current_user

    case load_tenant(updated_tenant.id, current_user) do
      {:ok, fresh_tenant} ->
        action = if tenant.disabled, do: "enabled", else: "disabled"

        socket =
          socket
          |> assign(:tenant, fresh_tenant)
          |> notify_success("Tenant #{action} successfully")

        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to reload tenant #{updated_tenant.id}: #{inspect(error)}")
        {:noreply, notify_error(socket, "Failed to reload tenant data")}
    end
  end

  defp handle_tenant_toggle_error(socket, error) do
    Logger.error("Failed to toggle tenant status: #{inspect(error)}")
    {:noreply, notify_error(socket, "Failed to update tenant status")}
  end

  defp load_tenant(tenant_id, current_user) do
    Ash.get(Tenant, tenant_id, actor: current_user)
  end

  defp build_tenant_uri(tenant_id, params) do
    # Filter out routing params (like "id") but keep other query params.
    # The tenant lives in the path, which the sidebar can't carry between pages,
    # so stamp it into the query too — that is what brings "Admin" back here
    # instead of to the tenant list (see AdminReturn).
    query_params =
      params
      |> Map.drop(["id"])
      |> AdminReturn.stamp_tenant(tenant_id)
      |> Enum.filter(fn
        {_key, list} when is_list(list) -> list != []
        {_key, ""} -> false
        {_key, nil} -> false
        {_key, _value} -> true
      end)
      |> Enum.flat_map(fn
        {key, values} when is_list(values) ->
          Enum.map(values, fn v -> {"#{key}[]", v} end)

        {key, value} ->
          [{key, value}]
      end)

    if query_params != [] do
      "/tenants/#{tenant_id}?" <> URI.encode_query(query_params)
    else
      "/tenants/#{tenant_id}"
    end
  end

  # Helper function to extract query string from current_uri for use in navigation links
  defp get_query_string(current_uri) when is_binary(current_uri) do
    uri = URI.parse(current_uri)
    if uri.query, do: "?" <> uri.query, else: ""
  end

  defp get_query_string(_), do: ""

  defp get_memory do
    {:memory, memory} = Process.info(self(), :memory)
    memory
  end

  defp format_memory(bytes) when bytes < 1024, do: "#{bytes} B"
  defp format_memory(bytes) when bytes < 1_048_576, do: "#{Float.round(bytes / 1024, 1)} KB"
  defp format_memory(bytes), do: "#{Float.round(bytes / 1_048_576, 2)} MB"
end
