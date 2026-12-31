defmodule AlterneraWeb.Workbench.ReverseSiteItem do
  @moduledoc """
  A reverse site's editor as a Workbench item (`AlterneraWeb.Workbench.Item`):
  one site in one tab, where the Sites page had a modal.

  ## Keys

    * `"reverse-site:<tenant id>:<site id>"`: a saved site;
    * `"reverse-site:<tenant id>:new"`: a site not created yet, which becomes
      the saved site's key in place when it is created (`{:rekey, key}`).

  The tenant is in the key, not taken from the page, for the reason
  `Workbench.ClientItem` gives: the tenant admin pages show a tenant
  that need not be the Workbench's. The Sites page opens these tabs with
  `Workbench.open/3` and `tenant: :key`, and `load/2` reads the site as the
  signed-in user in the key's tenant, so the resource policies decide what
  it may see.

  ## The tab

  The form, the site and the lists the form offers (server certificates,
  trusted issuers, usage plans) are the tab's state, read by `load/2` and
  kept by the component, which sends `{:reverse_site_item, key, state,
  effects}` to the Workbench after every change (`handle_info/3`).
  Switching to another tab and back keeps unsaved edits.

  The form is one form, the modal's fields grouped into sections with a
  list beside them; every checkbox posts a hidden `"false"` first, so a
  change merges what was posted into the form (`ReverseSiteForm` holds the
  fields, their attributes and the writes). Save writes what it holds.
  Serving a saved site on or off, and deleting it, act at once.

  Close with unsaved changes asks first (`request_close/1`). Every write
  tells the pages listing the tenant's sites
  (`ReverseSiteForm.broadcast_changed/1`).
  """

  use AlterneraWeb, :live_component

  @behaviour AlterneraWeb.Workbench.Item

  require Logger

  import AlterneraWeb.Components.EnabledSwitch, only: [enabled_switch: 1, switch_button: 1]
  import AlterneraWeb.Components.SectionJump, only: [section_jump: 1]

  alias AlterneraWeb.Components.EnvironmentTag
  alias AlterneraWeb.TenantShow.{ReverseSiteForm, ReverseSitesTab, SiteKeyExchange, UsagePlansTab}
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.EditorActions

  @log "[Workbench.ReverseSiteItem]"

  # The sections, in order: DOM id suffix and the label of the list beside them.
  @sections [
    {"hostnames", "Hostnames"},
    {"upstream", "Upstream"},
    {"tls", "TLS"},
    {"headers", "Headers"},
    {"environment", "Environment"},
    {"sign-in", "Sign-in"},
    {"delete", "Delete"}
  ]

  # The tenant pages the editor's notes point to.
  @pages %{
    "reverse_sites" => "Sites",
    "tokens" => "Tokens",
    "usage_plans" => "Usage plans"
  }

  # ---- Keys ------------------------------------------------------------------

  @doc "The key of `site_id`'s tab in `tenant_id`; `:new` for a site not created yet."
  @spec key(String.t(), String.t() | :new) :: String.t()
  def key(tenant_id, :new), do: "reverse-site:#{tenant_id}:new"
  def key(tenant_id, site_id), do: "reverse-site:#{tenant_id}:#{site_id}"

  # ---- Item ------------------------------------------------------------------

  @impl Workbench.Item
  def type, do: "reverse-site"

  # An editor: its frame is pinned from the first tab (`Tabs`).
  @impl Workbench.Item
  def pins_frame?, do: true

  @impl Workbench.Item
  def valid_id?(id), do: parse_id(id) != :error

  defp parse_id(id) do
    case String.split(id, ":") do
      [tenant_id, "new"] ->
        if uuid?(tenant_id), do: {tenant_id, :new}, else: :error

      [tenant_id, site_id] ->
        if uuid?(tenant_id) and uuid?(site_id), do: {tenant_id, site_id}, else: :error

      _other ->
        :error
    end
  end

  defp uuid?(id), do: match?({:ok, _uuid}, Ecto.UUID.cast(id))

  @impl Workbench.Item
  def path(id) do
    {tenant_id, site_id} = parse_id(id)
    {"/reverse-sites/#{site_id}", tenant_id: tenant_id}
  end

  @impl Workbench.Item
  def load(id, %{current_user: current_user}) do
    {tenant_id, site_id} = parse_id(id)

    case read_site(site_id, tenant_id, current_user) do
      {:ok, site} ->
        {:ok, new_state(tenant_id, site, current_user)}

      {:error, :not_found} ->
        {:error, "reverse site #{site_id} not found in tenant #{tenant_id}"}

      {:error, error} ->
        {:error,
         "reverse site #{site_id} not readable in tenant #{tenant_id} (#{inspect(error)})"}
    end
  end

  defp read_site(:new, _tenant_id, _current_user), do: {:ok, nil}

  defp read_site(site_id, tenant_id, current_user),
    do: ReverseSiteForm.get_site(site_id, tenant_id, current_user)

  @impl Workbench.Item
  def key(%{tenant_id: tenant_id, site: nil}), do: key(tenant_id, :new)
  def key(%{tenant_id: tenant_id, site: site}), do: key(tenant_id, site.id)

  @impl Workbench.Item
  def title(%{site: nil}), do: "New reverse site"
  def title(%{site: site}), do: site.name

  @impl Workbench.Item
  def heading(%{site: nil}), do: "New reverse site"
  def heading(%{site: site}), do: "Reverse site · " <> site.name

  @impl Workbench.Item
  def request_close(%{state: state}) do
    if dirty?(state), do: {:ask, %{state | close_warning: true}}, else: :close
  end

  @impl Workbench.Item
  def closing?(state), do: state.close_warning

  @impl Workbench.Item
  def deactivate(%{state: state}), do: %{state | close_warning: false}

  # The component's change: the tab's next state and what the Workbench does.
  @impl Workbench.Item
  def handle_info({:reverse_site_item, key, state, effects}, %{key: key}, _ctx),
    do: {:ok, state, effects}

  def handle_info(_message, _tab, _ctx), do: :unhandled

  @doc """
  The footer: Save (with Discard while there are unsaved changes), or the
  question Close asks while the tab has unsaved changes. The frame's Close
  is beside it.
  """
  attr :state, :map, required: true
  attr :target, :string, required: true
  attr :pane, :any, required: true, doc: "the pane it is in (`Workbench.pane_id/2`)"

  @impl Workbench.Item
  def actions(assigns) do
    # Called as a function with a plain map (`WorkbenchLive`), not as a
    # component: no change tracking to keep.
    assigns =
      Map.merge(assigns, %{
        id_prefix: Workbench.pane_id("wb-reverse-site", assigns.pane),
        dirty?: dirty?(assigns.state)
      })

    # One row: the footer lays its children out right to left
    # (`flex-row-reverse`), with Close after them.
    ~H"""
    <div
      :if={@state.close_warning}
      id={@id_prefix <> "-close-warning"}
      role="alertdialog"
      class="flex flex-wrap items-center gap-2"
    >
      <span id={@id_prefix <> "-close-question"} class="text-sm text-gray-700 dark:text-gray-300">
        Discard your unsaved changes?
      </span>
      <button
        type="button"
        id={@id_prefix <> "-keep-editing"}
        phx-click="keep_editing"
        phx-target={@target}
        class="alternera-btn alternera-btn-secondary w-full sm:w-auto"
      >
        Keep editing
      </button>
      <button
        type="button"
        id={@id_prefix <> "-discard-close"}
        phx-click="discard_and_close"
        phx-target={@target}
        class="alternera-btn alternera-btn-danger w-full sm:w-auto"
      >
        Discard and close
      </button>
    </div>
    <EditorActions.editor_actions
      :if={not @state.close_warning}
      id_prefix={@id_prefix}
      target={@target}
      dirty?={@dirty?}
      saved?={@state.site != nil}
      can_save?={true}
      save_label={if(@state.site, do: "Save", else: "Create site")}
    >
    </EditorActions.editor_actions>
    """
  end

  # ---- State -----------------------------------------------------------------

  # Everything the editor shows, read as `current_user` in `tenant_id`.
  defp new_state(tenant_id, site, current_user) do
    saved_form =
      normalize(if site, do: ReverseSiteForm.form_for(site), else: ReverseSiteForm.default_form())

    %{
      tenant_id: tenant_id,
      site: site,
      form: saved_form,
      saved_form: saved_form,
      error: nil,
      close_warning: false,
      environments: EnvironmentTag.stages(tenant_id, current_user),
      server_certificates: ReverseSiteForm.load_certificates(tenant_id, current_user),
      trusted_issuers: ReverseSiteForm.load_trusted_issuers(tenant_id, current_user),
      usage_plans: UsagePlansTab.load_plans(tenant_id, current_user),
      # The tenant's settings, for what the site's key exchange choice
      # inherits and what an exception overrides, and the site's last days
      # of client connections.
      settings: Alternera.Settings.get_settings(tenant_id),
      key_exchange_summary: SiteKeyExchange.summary(tenant_id, site)
    }
  end

  # A posted form as the state keeps it: LiveView's `_unused_` markers out,
  # the empty partners of the lists out and the lists sorted, so a form is
  # equal to the stored one whenever it says the same.
  defp normalize(params) do
    params
    |> Enum.reject(fn {name, _value} -> String.starts_with?(name, "_unused_") end)
    |> Map.new(fn
      {name, values} when is_list(values) ->
        {name, values |> Enum.reject(&(&1 == "")) |> Enum.sort()}

      pair ->
        pair
    end)
  end

  defp dirty?(state), do: state.form != state.saved_form

  # ---- Component -------------------------------------------------------------

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    %{tab: tab, current_user: current_user} = assigns

    {:ok,
     socket
     |> assign(:key, tab.key)
     |> assign(:pane, assigns[:pane] || 0)
     |> assign(:state, tab.state)
     |> assign(:current_user, current_user)
     |> assign(:dom_prefix, Workbench.dom_prefix(assigns[:pane] || 0) <> "reverse-site-")}
  end

  @impl Phoenix.LiveComponent
  def handle_event("change", %{"site_form" => params}, socket) do
    state = socket.assigns.state
    push_state(socket, %{state | form: Map.merge(state.form, normalize(params)), error: nil})
  end

  # The segmented Sign-in control is buttons, not inputs.
  def handle_event("set_sign_in", %{"mode" => mode}, socket)
      when mode in ["open", "optional", "required"] do
    state = socket.assigns.state
    push_state(socket, %{state | form: Map.put(state.form, "sign_in", mode)})
  end

  def handle_event("save", _params, socket), do: save(socket)

  def handle_event("discard", _params, socket) do
    state = socket.assigns.state
    push_state(socket, %{state | form: state.saved_form, error: nil})
  end

  def handle_event("keep_editing", _params, socket),
    do: push_state(socket, %{socket.assigns.state | close_warning: false})

  def handle_event("discard_and_close", _params, socket),
    do: push_state(socket, socket.assigns.state, [:close])

  # Serving on or off acts at once, and keeps the form's other edits.
  def handle_event("toggle_enabled", _params, socket) do
    %{state: %{site: site, tenant_id: tenant_id} = state, current_user: current_user} =
      socket.assigns

    # The opposite of what the switch shows, not of `site`, which another
    # tab may have changed since.
    enable? = state.saved_form["enabled"] != "true"

    case ReverseSiteForm.set_enabled(site.id, enable?, tenant_id, current_user) do
      {:ok, updated} ->
        ReverseSiteForm.broadcast_changed(tenant_id)
        enabled = to_string(updated.enabled)

        state = %{
          refresh_site(state, current_user)
          | form: Map.put(state.form, "enabled", enabled),
            saved_form: Map.put(state.saved_form, "enabled", enabled)
        }

        word = if updated.enabled, do: "is served", else: "is no longer served"
        push_state(socket, state, [{:notify, :success, "#{site.name} #{word}"}])

      {:error, message} when is_binary(message) ->
        push_state(socket, state, [{:notify, :error, message}])

      {:error, error} ->
        Logger.error(
          "#{@log} Failed to switch reverse site #{site.id} on or off: #{inspect(error)}"
        )

        push_state(socket, state, [{:notify, :error, ReverseSiteForm.format_error(error)}])
    end
  end

  def handle_event("delete", _params, socket) do
    %{state: %{site: site, tenant_id: tenant_id} = state, current_user: current_user} =
      socket.assigns

    case ReverseSiteForm.delete(site, tenant_id, current_user) do
      :ok ->
        ReverseSiteForm.broadcast_changed(tenant_id)

        push_state(socket, state, [
          {:notify, :success, "Reverse site #{site.name} deleted"},
          :close
        ])

      {:error, message} when is_binary(message) ->
        push_state(socket, state, [{:notify, :error, message}])

      {:error, error} ->
        Logger.error("#{@log} Failed to delete reverse site #{site.id}: #{inspect(error)}")
        push_state(socket, state, [{:notify, :error, ReverseSiteForm.format_error(error)}])
    end
  end

  # The page behind moves to one of the tenant's pages the notes name; the
  # Workbench minimises so it shows.
  def handle_event("open_page", %{"tab" => tab}, socket) when is_map_key(@pages, tab) do
    tenant_id = socket.assigns.state.tenant_id
    {:noreply, Workbench.navigate(socket, "/tenants/#{tenant_id}?tenants_tab=#{tab}", true)}
  end

  def handle_event(event, params, socket) do
    Logger.warning(
      "#{@log} Ignoring #{inspect(event)} (#{inspect(params)}): the reverse site tab does not offer it"
    )

    {:noreply, socket}
  end

  # The tab's next state, and what the Workbench does with it.
  defp push_state(socket, state, effects \\ []) do
    send(self(), {:reverse_site_item, socket.assigns.key, state, effects})
    {:noreply, assign(socket, :state, state)}
  end

  # ---- Save ----

  defp save(socket) do
    %{state: state, current_user: current_user} = socket.assigns

    with {:ok, attrs} <- ReverseSiteForm.attrs(state.form, state),
         {:ok, record} <- write_site(state, attrs, current_user) do
      saved(socket, state, record, current_user)
    else
      {:error, message} when is_binary(message) ->
        Logger.warning(
          "#{@log} Reverse site form refused in tenant #{state.tenant_id}: #{message}"
        )

        push_state(socket, %{state | error: message})

      {:error, error} ->
        Logger.error(
          "#{@log} Failed to save reverse site #{inspect(state.site && state.site.id)} in " <>
            "tenant #{state.tenant_id}: #{inspect(error)}"
        )

        push_state(socket, %{state | error: ReverseSiteForm.format_error(error)})
    end
  end

  defp write_site(%{site: nil, tenant_id: tenant_id}, attrs, current_user),
    do: ReverseSiteForm.create(attrs, tenant_id, current_user)

  defp write_site(%{site: site, tenant_id: tenant_id}, attrs, current_user),
    do: ReverseSiteForm.update(site.id, attrs, tenant_id, current_user)

  # The site is written: the editor reads it again, and a new one takes
  # its saved key.
  defp saved(socket, state, record, current_user) do
    new? = is_nil(state.site)
    ReverseSiteForm.broadcast_changed(state.tenant_id)

    site =
      case ReverseSiteForm.get_site(record.id, state.tenant_id, current_user) do
        {:ok, site} ->
          site

        {:error, error} ->
          Logger.error(
            "#{@log} Could not read reverse site #{record.id} again: #{inspect(error)}"
          )

          # The write's record lacks the hostnames aggregate; the ones just
          # saved are the form's.
          %{record | hostnames: ReverseSiteForm.parse_hostnames(state.form["hostnames"])}
      end

    fresh = new_state(state.tenant_id, site, current_user)

    effects =
      [{:notify, :success, if(new?, do: "Reverse site created", else: "Reverse site saved")}] ++
        if(new?, do: [{:rekey, key(fresh)}], else: [])

    push_state(socket, fresh, effects)
  end

  defp refresh_site(state, current_user) do
    case ReverseSiteForm.get_site(state.site.id, state.tenant_id, current_user) do
      {:ok, site} ->
        %{state | site: site}

      {:error, error} ->
        Logger.error(
          "#{@log} Could not read reverse site #{state.site.id} again: #{inspect(error)}"
        )

        state
    end
  end

  # ---- Render ----------------------------------------------------------------

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns = assign(assigns, :sections, sections(assigns.state))

    ~H"""
    <div id={Workbench.item_dom_id(@key, @pane)} data-workbench-item={@key} class="text-sm">
      <form
        id={@dom_prefix <> "form"}
        phx-change="change"
        phx-submit="save"
        phx-target={@myself}
      >
        <div class="flex flex-wrap items-center gap-x-4 gap-y-2 pb-4 border-b border-gray-200 dark:border-gray-700">
          <div class="flex-1 min-w-[14rem]">
            <label for={@dom_prefix <> "name"} class="sr-only">Name</label>
            <input
              type="text"
              id={@dom_prefix <> "name"}
              name="site_form[name]"
              value={@state.form["name"]}
              placeholder="Name of the site, like Public API"
              autocomplete="off"
              phx-debounce="300"
              class="alternera-input text-base font-medium w-full"
            />
          </div>
          <div :if={@state.site} class="flex items-center gap-2">
            <span id={@dom_prefix <> "enabled-label"} class="text-sm text-gray-700 dark:text-gray-300">
              {if @state.site.enabled, do: "Served", else: "Not served"}
            </span>
            <.switch_button
              id={@dom_prefix <> "enabled"}
              checked={@state.site.enabled}
              aria-label="Served"
              phx-click="toggle_enabled"
              phx-target={@myself}
            />
          </div>
          <.help_link topic={:reverse_sites} />
        </div>

        <.callout :if={@state.error} id={@dom_prefix <> "error"} kind={:error} size={:sm} class="mt-4">
          {@state.error}
        </.callout>

        <div class="mt-4 grid gap-6 sm:grid-cols-[9rem_minmax(0,1fr)]">
          <.section_jump>
            <:item
              :for={{id, label} <- @sections}
              id={@dom_prefix <> "nav-" <> id}
              to={"#" <> @dom_prefix <> id}
              danger={id == "delete"}
            >
              {label}
            </:item>
          </.section_jump>

          <div class="min-w-0 divide-y divide-gray-200 dark:divide-gray-700">
            <.hostnames_section state={@state} prefix={@dom_prefix} />
            <.upstream_section state={@state} prefix={@dom_prefix} />
            <.tls_section state={@state} prefix={@dom_prefix} myself={@myself} />
            <.headers_section state={@state} prefix={@dom_prefix} />
            <.environment_section
              :if={@state.environments != []}
              state={@state}
              prefix={@dom_prefix}
            />
            <.sign_in_section state={@state} prefix={@dom_prefix} myself={@myself} />
            <section
              :if={@state.site}
              id={@dom_prefix <> "delete"}
              class="py-5 flex flex-wrap items-center gap-3"
            >
              <div class="flex-1 min-w-[14rem]">
                <h3 class="text-sm font-medium text-red-700 dark:text-red-300">Delete</h3>
                <p class="text-xs text-gray-500 dark:text-gray-300 mt-0.5">
                  Releases its hostnames, which then answer as unknown. Recorded traffic stays.
                </p>
              </div>
              <button
                type="button"
                id={@dom_prefix <> "delete-button"}
                phx-click="delete"
                phx-target={@myself}
                data-confirm={"Delete the reverse site #{@state.site.name}? This cannot be undone."}
                class="alternera-btn alternera-btn-danger-outline alternera-btn-sm"
              >
                Delete site
              </button>
            </section>
          </div>
        </div>
      </form>
    </div>
    """
  end

  # The sections the editor shows, for the list beside them.
  defp sections(state) do
    Enum.filter(@sections, fn
      {"environment", _label} -> state.environments != []
      {"delete", _label} -> state.site != nil
      _section -> true
    end)
  end

  attr :title, :string, required: true
  attr :id, :string, required: true
  attr :hint, :string, default: nil
  slot :inner_block, required: true

  defp section(assigns) do
    ~H"""
    <section id={@id} class="py-5 space-y-4">
      <div>
        <h3 class="text-sm font-medium text-gray-900 dark:text-white">{@title}</h3>
        <p :if={@hint} class="text-xs text-gray-500 dark:text-gray-300 mt-0.5">{@hint}</p>
      </div>
      {render_slot(@inner_block)}
    </section>
    """
  end

  # A checkbox that posts "false" when unticked, so a change merges it.
  attr :name, :string, required: true
  attr :label, :string, required: true
  attr :form, :map, required: true
  attr :id, :string, default: nil
  attr :help, :string, default: nil

  defp check(assigns) do
    ~H"""
    <div>
      <input type="hidden" name={"site_form[#{@name}]"} value="false" />
      <.alternera_checkbox
        id={@id}
        label={@label}
        name={"site_form[#{@name}]"}
        checked={@form[@name] == "true"}
        help={@help}
      />
    </div>
    """
  end

  attr :tab, :string, required: true
  attr :myself, :any, default: nil

  defp page_link(assigns) do
    assigns = assign(assigns, :label, Map.fetch!(@pages, assigns.tab))

    ~H"""
    <button
      type="button"
      phx-click="open_page"
      phx-value-tab={@tab}
      phx-target={@myself}
      class="text-blue-700 dark:text-blue-300 hover:underline"
    >
      {@label}
    </button>
    """
  end

  attr :state, :map, required: true
  attr :prefix, :string, required: true

  defp hostnames_section(assigns) do
    ~H"""
    <.section
      id={@prefix <> "hostnames"}
      title="Hostnames"
      hint="Each hostname is claimed across all tenants: no two sites may serve the same one."
    >
      <.alternera_input
        id={@prefix <> "hostnames-input"}
        label="Hostnames"
        type="textarea"
        rows={3}
        name="site_form[hostnames]"
        value={@state.form["hostnames"]}
        placeholder={~s(api.example.com\n*.example.com)}
        class="font-mono"
        phx-debounce="300"
        help="One hostname per line. A single leading *. wildcard label is allowed."
      />
      <.check
        :if={is_nil(@state.site)}
        id={@prefix <> "enabled-new"}
        name="enabled"
        label="Serve it once created"
        form={@state.form}
      />
      <input
        :if={@state.site}
        type="hidden"
        name="site_form[enabled]"
        value={@state.form["enabled"]}
      />
    </.section>
    """
  end

  attr :state, :map, required: true
  attr :prefix, :string, required: true

  defp upstream_section(assigns) do
    assigns = assign(assigns, :answer_only?, assigns.state.form["answer_only"] == "true")

    ~H"""
    <.section id={@prefix <> "upstream"} title="Upstream">
      <.check
        id={@prefix <> "answer-only"}
        name="answer_only"
        label="No upstream: pipelines answer every request"
        form={@state.form}
        help="A request no pipeline answers gets the proxy's own 404 Not Found and is never sent anywhere. A pipeline that rewrites the host still sends its request on."
      />

      <%!-- Hidden while "No upstream" is ticked, so unticking it brings the
           typed values back and the host header policy keeps its value. --%>
      <div :if={@answer_only?} id={@prefix <> "hidden-upstream"}>
        <input
          :for={key <- ~w(upstream_scheme upstream_host upstream_port host_header_policy)}
          type="hidden"
          name={"site_form[#{key}]"}
          value={@state.form[key]}
        />
      </div>

      <div
        :if={not @answer_only?}
        id={@prefix <> "upstream-fields"}
        class="grid grid-cols-1 sm:grid-cols-[8rem_minmax(0,1fr)_7rem] gap-4"
      >
        <.alternera_select
          id={@prefix <> "upstream-scheme"}
          label="Scheme"
          name="site_form[upstream_scheme]"
          value={@state.form["upstream_scheme"]}
          options={ReverseSitesTab.scheme_options()}
        />
        <.alternera_input
          id={@prefix <> "upstream-host"}
          label="Host"
          type="text"
          name="site_form[upstream_host]"
          value={@state.form["upstream_host"]}
          placeholder="10.0.0.12 or app.internal"
          class="font-mono"
          phx-debounce="300"
        />
        <.alternera_input
          id={@prefix <> "upstream-port"}
          label="Port"
          type="number"
          name="site_form[upstream_port]"
          value={@state.form["upstream_port"]}
          min="1"
          max="65535"
          placeholder="8080"
          phx-debounce="300"
        />
      </div>

      <.alternera_select
        :if={not @answer_only?}
        id={@prefix <> "host-header-policy"}
        label="Host header"
        name="site_form[host_header_policy]"
        value={@state.form["host_header_policy"]}
        options={ReverseSitesTab.host_header_policy_options()}
        help="Whether the inbound Host header goes on unchanged or is rewritten to the upstream host."
      />

      <.alternera_input
        id={@prefix <> "max-connections"}
        label="Max connections"
        type="number"
        name="site_form[max_concurrent_connections]"
        value={@state.form["max_concurrent_connections"]}
        min="1"
        step="1"
        placeholder="No cap"
        phx-debounce="300"
        help="Most client connections this site holds open at once. Empty means no cap of its own; the tenant's connection quota still applies."
      />

      <.alternera_input
        :if={not @answer_only?}
        id={@prefix <> "upstream-pool-size"}
        label="Upstream HTTP/1.1 connections"
        type="number"
        name="site_form[upstream_pool_size]"
        value={@state.form["upstream_pool_size"]}
        min="1"
        max={Alternera.Settings.Defaults.reverse_site_upstream_pool_size_max()}
        step="1"
        placeholder={to_string(Alternera.Settings.Defaults.reverse_site_upstream_pool_size())}
        phx-debounce="300"
        help={ReverseSitesTab.upstream_pool_size_help()}
      />

      <.alternera_input
        :if={not @answer_only?}
        id={@prefix <> "upstream-http2-connections"}
        label="Upstream HTTP/2 connections"
        type="number"
        name="site_form[upstream_http2_connections]"
        value={@state.form["upstream_http2_connections"]}
        min="1"
        max={Alternera.Settings.Defaults.reverse_site_upstream_http2_connections_max()}
        step="1"
        placeholder="Tenant's"
        phx-debounce="300"
        help={ReverseSitesTab.upstream_http2_connections_help()}
      />
    </.section>
    """
  end

  attr :state, :map, required: true
  attr :prefix, :string, required: true
  attr :myself, :any, required: true

  defp tls_section(assigns) do
    assigns =
      assign(assigns, :client_cert?, assigns.state.form["client_certificate"] not in [nil, "off"])

    ~H"""
    <.section id={@prefix <> "tls"} title="TLS">
      <div>
        <.alternera_select
          id={@prefix <> "server-certificate"}
          label="Server certificate"
          name="site_form[server_certificate_id]"
          value={@state.form["server_certificate_id"]}
          options={Enum.map(@state.server_certificates, &{&1.id, &1.name})}
          prompt="None (plain HTTP only)"
        />
        <p class="text-xs text-gray-500 dark:text-gray-300 mt-1">
          The certificate presented to inbound clients. Add one on the
          <.page_link tab="reverse_sites" myself={@myself} /> page.
        </p>
      </div>

      <.alternera_select
        id={@prefix <> "client-certificate"}
        label="Client certificate"
        name="site_form[client_certificate]"
        value={@state.form["client_certificate"]}
        options={ReverseSitesTab.client_certificate_options()}
        help="Whether the TLS listener asks this site's clients for a certificate. Optional lets a client without one through; Required refuses it in the handshake."
      />

      <%!-- Hidden while client certificates are off, so switching back
           brings the pasted bundle back; saving with Off clears it. --%>
      <input
        :if={not @client_cert?}
        type="hidden"
        name="site_form[client_ca_pem]"
        value={@state.form["client_ca_pem"]}
      />
      <.alternera_input
        :if={@client_cert?}
        id={@prefix <> "client-ca-pem"}
        label="Client CA bundle (PEM)"
        type="textarea"
        rows={5}
        name="site_form[client_ca_pem]"
        value={@state.form["client_ca_pem"]}
        placeholder="-----BEGIN CERTIFICATE-----"
        class="font-mono"
        phx-debounce="300"
        help="The CA certificates a client certificate must chain to. Needs a server certificate."
      />

      <SiteKeyExchange.site_field
        form={@state.form}
        settings={@state.settings}
        summary={@state.key_exchange_summary}
        prefix={@prefix}
      />
    </.section>
    """
  end

  attr :state, :map, required: true
  attr :prefix, :string, required: true

  defp headers_section(assigns) do
    ~H"""
    <.section
      id={@prefix <> "headers"}
      title="Headers"
      hint="What the proxy adds to the requests it sends on and to the responses it returns."
    >
      <.check
        id={@prefix <> "forward-headers"}
        name="forward_headers"
        label="Forward headers"
        form={@state.form}
        help="Add X-Forwarded-For, X-Forwarded-Proto and X-Forwarded-Host to upstream requests."
      />
      <.check
        id={@prefix <> "send-traceparent"}
        name="send_traceparent"
        label="Send traceparent"
        form={@state.form}
        help="Start a W3C trace for a request that reaches the upstream without a traceparent, naming the exchange, so the upstream's logs can be matched to the recordings. A traceparent the client sent goes as it is."
      />
      <.check
        id={@prefix <> "send-correlation-id"}
        name="send_correlation_id"
        label="Send the correlation header"
        form={@state.form}
        help="Add the tenant's correlation header, holding the exchange's id, to a request that comes without it, so the calls an integration makes can be tied to the request. A value the client sent goes as it is. Name the header under Settings, Recording."
      />
      <.check
        id={@prefix <> "send-request-start"}
        name="send_request_start"
        label="Send X-Request-Start"
        form={@state.form}
        help="Tell the upstream when the request arrived at the proxy (t= microseconds since the epoch), the header APM agents read to measure queueing. Replaces any copy the client sent."
      />
      <.check
        id={@prefix <> "send-server-timing"}
        name="send_server_timing"
        label="Add Server-Timing"
        form={@state.form}
        help="Add the proxy's timings to the upstream's responses: total time, pipeline evaluation and the wait for the upstream. Browser developer tools show them. The upstream's own Server-Timing is kept."
      />
    </.section>
    """
  end

  attr :state, :map, required: true
  attr :prefix, :string, required: true

  # Saved, and with the licence every environment (`EnvironmentTag.stages/2`);
  # `EnvironmentTag.change/1` reads the select at the save.
  defp environment_section(assigns) do
    ~H"""
    <.section
      id={@prefix <> "environment"}
      title="Environment"
      hint="The environment this site's requests run in. A signed-in client's own environment wins over it. Saved runs the pipelines as saved, before a release makes them live; None, what is live."
    >
      <.alternera_select
        id={@prefix <> "environment-select"}
        label="Environment"
        name="site_form[environment_id]"
        value={@state.form["environment_id"]}
        options={EnvironmentTag.select_options(@state.environments, @state.form["environment_id"])}
        prompt="None"
      />
      <.check
        id={@prefix <> "accept-draft-calls"}
        name="accept_draft_calls"
        label="Accept draft calls"
        form={@state.form}
        help={ReverseSiteForm.draft_calls_help()}
      />
      <ReverseSiteForm.draft_calls_need_sign_in
        id={@prefix <> "draft-calls-need-sign-in"}
        form={@state.form}
      />
    </.section>
    """
  end

  attr :state, :map, required: true
  attr :prefix, :string, required: true
  attr :myself, :any, required: true

  defp sign_in_section(assigns) do
    assigns = assign(assigns, :form, assigns.state.form)

    ~H"""
    <.section id={@prefix <> "sign-in"} title="Sign-in">
      <div
        role="radiogroup"
        aria-label="Sign-in"
        class="alternera-segmented"
      >
        <button
          :for={{mode, label} <- ReverseSitesTab.sign_in_options()}
          type="button"
          id={@prefix <> "sign-in-" <> mode}
          role="radio"
          aria-checked={to_string(@form["sign_in"] == mode)}
          phx-click="set_sign_in"
          phx-value-mode={mode}
          phx-target={@myself}
          class="alternera-segment px-3"
        >
          {label}
        </button>
      </div>
      <input type="hidden" name="site_form[sign_in]" value={@form["sign_in"]} />
      <p id={@prefix <> "sign-in-help"} class="text-sm text-gray-600 dark:text-gray-300">
        {ReverseSitesTab.sign_in_help(@form["sign_in"])}
      </p>

      <%!-- While Open the methods, the header and the issuers are hidden
           fields, so going back to Optional or Required brings them back. --%>
      <input type="hidden" name="site_form[sign_in_methods][]" value="" />
      <input type="hidden" name="site_form[trusted_issuer_ids][]" value="" />
      <%= if @form["sign_in"] == "open" do %>
        <input
          :for={method <- List.wrap(@form["sign_in_methods"])}
          type="hidden"
          name="site_form[sign_in_methods][]"
          value={method}
        />
        <input
          :for={id <- List.wrap(@form["trusted_issuer_ids"])}
          type="hidden"
          name="site_form[trusted_issuer_ids][]"
          value={id}
        />
        <input
          :for={
            key <-
              ~w(api_key_header client_id_header client_secret_header upstream_checks_client_secret pass_token_upstream default_usage_plan_id anonymous_usage_plan_id rate_limit_fields)
          }
          type="hidden"
          name={"site_form[#{key}]"}
          value={@form[key]}
        />
      <% else %>
        <fieldset id={@prefix <> "sign-in-methods"} class="space-y-1 border-0 p-0 min-w-0">
          <legend class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
            How clients sign in
          </legend>
          <label
            :for={{method, label} <- ReverseSitesTab.sign_in_method_options()}
            class="flex items-center gap-2 text-sm text-gray-700 dark:text-gray-300"
          >
            <input
              type="checkbox"
              id={@prefix <> "sign-in-method-" <> method}
              name="site_form[sign_in_methods][]"
              value={method}
              checked={ReverseSitesTab.method_checked?(@form, method)}
              class="alternera-check"
            />
            {label}
          </label>
          <p class="text-xs text-gray-500 dark:text-gray-300">
            At least one. A credential of a method not ticked is not looked at.
          </p>
        </fieldset>

        <%= if ReverseSitesTab.method_checked?(@form, "api_key") do %>
          <.alternera_input
            id={@prefix <> "api-key-header"}
            label="Key header"
            type="text"
            name="site_form[api_key_header]"
            value={@form["api_key_header"]}
            placeholder="Authorization: Bearer"
            maxlength={100}
            class="font-mono"
            phx-debounce="300"
            help="The request header the client's API key is read from, in lower case. Leave empty to read Authorization: Bearer <key>."
          />
        <% else %>
          <input type="hidden" name="site_form[api_key_header]" value={@form["api_key_header"]} />
        <% end %>

        <%= if ReverseSitesTab.method_checked?(@form, "client_secret") do %>
          <div class="grid grid-cols-1 sm:grid-cols-2 gap-3">
            <.alternera_input
              id={@prefix <> "client-id-header"}
              label="Client ID header"
              type="text"
              name="site_form[client_id_header]"
              value={@form["client_id_header"]}
              placeholder="client-id"
              maxlength={100}
              class="font-mono"
              phx-debounce="300"
            />
            <.alternera_input
              id={@prefix <> "client-secret-header"}
              label="Client secret header"
              type="text"
              name="site_form[client_secret_header]"
              value={@form["client_secret_header"]}
              placeholder="client-secret"
              maxlength={100}
              class="font-mono"
              phx-debounce="300"
            />
          </div>
          <p class="text-xs text-gray-500 dark:text-gray-300">
            The request headers clients already send, in lower case. Add each client's ID and secret on the client.
          </p>
          <.check
            id={@prefix <> "upstream-checks-client-secret"}
            name="upstream_checks_client_secret"
            label="The upstream still checks them too"
            form={@form}
            help="For while an API moves here. Both headers go on to the upstream, and an ID and secret no client has here is left for the upstream to judge. Off: they are removed, and unknown ones are refused with 401."
          />
          <.callout
            :if={@form["upstream_checks_client_secret"] == "true"}
            id={@prefix <> "client-secret-recorded"}
            kind={:info}
            size={:sm}
          >
            Recordings keep the headers that go on. Add the secret's header to the tenant's
            redacted headers to keep it out of them.
          </.callout>
        <% else %>
          <input
            :for={key <- ~w(client_id_header client_secret_header upstream_checks_client_secret)}
            type="hidden"
            name={"site_form[#{key}]"}
            value={@form[key]}
          />
        <% end %>

        <%= if ReverseSitesTab.method_checked?(@form, "jwt") do %>
          <fieldset id={@prefix <> "trusted-issuers"} class="space-y-1 border-0 p-0 min-w-0">
            <legend class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
              Trusted issuers
            </legend>
            <p
              :if={@state.trusted_issuers == []}
              id={@prefix <> "no-trusted-issuers"}
              class="text-sm text-gray-600 dark:text-gray-300"
            >
              This tenant trusts no issuer yet. Add one on the
              <.page_link tab="tokens" myself={@myself} /> page.
            </p>
            <label
              :for={issuer <- @state.trusted_issuers}
              class="flex items-center gap-2 text-sm text-gray-700 dark:text-gray-300 min-w-0"
            >
              <input
                type="checkbox"
                id={@prefix <> "trusted-issuer-" <> issuer.id}
                name="site_form[trusted_issuer_ids][]"
                value={issuer.id}
                checked={issuer.id in List.wrap(@form["trusted_issuer_ids"])}
                class="alternera-check"
              />
              <span class="font-medium">{issuer.name}</span>
              <code class="font-mono text-xs text-gray-500 dark:text-gray-300 truncate">
                {issuer.issuer}
              </code>
              <.alternera_badge :if={!issuer.active} color="gray" variant="small">
                Off
              </.alternera_badge>
            </label>
          </fieldset>
          <.check
            id={@prefix <> "pass-token-upstream"}
            name="pass_token_upstream"
            label="Pass the token on to the upstream"
            form={@form}
            help="For an upstream that checks the same token itself. Off: the proxy removes it before pipelines and the upstream see the request."
          />
        <% else %>
          <input
            :for={id <- List.wrap(@form["trusted_issuer_ids"])}
            type="hidden"
            name="site_form[trusted_issuer_ids][]"
            value={id}
          />
          <input
            type="hidden"
            name="site_form[pass_token_upstream]"
            value={@form["pass_token_upstream"]}
          />
        <% end %>

        <.callout
          :if={ReverseSitesTab.method_checked?(@form, "tenant_token")}
          id={@prefix <> "tenant-token-note"}
          kind={:info}
          size={:sm}
        >
          Clients get the token from the token endpoint on the
          <.page_link tab="tokens" myself={@myself} /> page, naming this site's URL as
          resource. Only clients who may sign in at this site get one.
        </.callout>

        <.callout
          :if={ReverseSitesTab.method_checked?(@form, "client_certificate")}
          id={@prefix <> "client-certificate-note"}
          kind={:info}
          size={:sm}
        >
          The TLS handshake asks the client for a certificate. The certificates that sign in are
          the clients' registered client certificates. A plain HTTP request carries none.
        </.callout>

        <.callout
          :if={ReverseSitesTab.method_checked?(@form, "client_address")}
          id={@prefix <> "client-address-note"}
          kind={:warning}
          size={:sm}
        >
          <:title>Only for clients that connect directly</:title>
          A request that presents no other credential signs in as the client that reserved
          its address and signs in by address. The address is the connection's own: behind a
          load balancer every client has the balancer's, unless the balancer sends PROXY
          protocol and the operator has the proxy read it. Use this only on a private network
          where the proxy sees each client's own address.
        </.callout>

        <div id={@prefix <> "usage-plans"} class="space-y-3">
          <div>
            <.alternera_select
              id={@prefix <> "default-usage-plan"}
              label="Plan for signed-in clients"
              name="site_form[default_usage_plan_id]"
              value={@form["default_usage_plan_id"]}
              options={UsagePlansTab.plan_options(@state.usage_plans)}
              prompt="No plan"
            />
            <p class="text-xs text-gray-500 dark:text-gray-300 mt-1">
              The usage plan of a client that signs in here with no plan of its own: a client
              without one, or an issuer's unmapped client when the issuer names none. Add plans on
              the <.page_link tab="usage_plans" myself={@myself} /> page.
            </p>
          </div>

          <%= if @form["sign_in"] == "optional" do %>
            <.alternera_select
              id={@prefix <> "anonymous-usage-plan"}
              label="Plan for anonymous clients"
              name="site_form[anonymous_usage_plan_id]"
              value={@form["anonymous_usage_plan_id"]}
              options={UsagePlansTab.plan_options(@state.usage_plans)}
              prompt="No plan"
              help="The usage plan of a request that comes without a credential, counted by its client address."
            />
          <% else %>
            <%!-- Kept for going back to Optional; a save under Required
                 clears it. --%>
            <input
              type="hidden"
              name="site_form[anonymous_usage_plan_id]"
              value={@form["anonymous_usage_plan_id"]}
            />
          <% end %>

          <div>
            <.enabled_switch
              id={@prefix <> "rate-limit-fields"}
              name="site_form[rate_limit_fields]"
              checked={@form["rate_limit_fields"] == "true"}
            >
              Send RateLimit fields
            </.enabled_switch>
            <p class="mt-1 text-xs text-gray-500 dark:text-gray-300">
              Responses to a client on a plan carry RateLimit-Policy and RateLimit, saying what it
              has left. They name no plan and no client.
            </p>
          </div>
        </div>
      <% end %>
    </.section>
    """
  end
end
