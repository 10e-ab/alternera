defmodule AlterneraWeb.ItemLive do
  @moduledoc """
  An item of the Workbench (`AlterneraWeb.Workbench.Item`) as a page of its
  own, with an address: an exchange, its trace, its pipeline executions and
  its comparison with a pipeline, a test execution, two sets of pipelines
  compared, a schema's or an API definition's history, and those that are
  edited: a test, a client, a reverse site, a trigger, a schema, an example, an API
  definition, a pipeline test, Replay and a resource package's own item.

  The page has no content of its own. The route's action is the item's type,
  the route's parameters are the rest of its key (`item_id/3`), and
  `Workbench.Host` reads and draws the item as it does for a tab, so a change
  to an item shows in both places. The item gives the address
  itself (`Item.path/1`).

  The item's messages to its process come here instead of to the Workbench:

    * a new state is kept, and what `Item.handle_info/3` asks for is done:
      a toast, an event, for `:persist` the address follows the state, as a
      tab's stored key does (`Item.storage_key/1`), and for `{:rekey, key}`
      (a new one saved) the page is the saved one's from then on;
    * a close goes back to the list the item belongs to;
    * an item of the page's own kind (a comparison of other sides) takes
      the page's place, and any other opens as from any other page
      (`Workbench.open_or_queue/3`).

  What the page that opened the item sent it meanwhile is asked for once
  mounted (`Workbench.take_handoff/2`).

  ## An item that is edited

  Its page fills the window (`:workspace`), with its buttons in a bar at the
  foot that says whether anything is unsaved. A pipeline test and Replay have
  theirs in the item, so no bar.

  While something is unsaved that leaving would lose (`Host.unsaved?/1`,
  and not `Host.keeps_draft?/1`), the `LeaveGuard` hook holds back a link,
  Back and Forward, and sends `leave_page` with where they lead: a dialog
  offers Stay, Discard and leave, and Save and leave. The last saves as Save
  does and leaves once nothing is unsaved; a refused save stays, with its
  message. A reload or a closed browser tab asks in the browser's own words.

  The Workbench can be over this page with the same item in a tab, so the
  page draws it as `pane: :page`, whose DOM ids are its own.

  `?tenant_id=` names the tenant, as on every page. An item that does not
  open (gone, not the user's to read, its feature turned off) sends the user
  to its list with a message.
  """

  use AlterneraWeb, :live_view

  require Logger

  alias AlterneraWeb.TestWriteAccess
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.Host
  alias AlterneraWeb.Workbench.Item

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

  # By item type, which is the route's action: what the item is called in a
  # sentence, the navigation's section, and what it belongs to, the last of
  # which is the list the page goes back to.
  # `editor?` fills the window, `bar?` has the item's buttons at the foot, and
  # `save` is the element under the item that takes its Save, or `submit` the
  # form that does.
  @live [{"Live", "/monitor?monitor_tab=http"}]
  @pipelines {"Pipelines", "/pipelines"}
  @apis [@pipelines, {"APIs", "/pipelines?pipelines_tab=apis"}]
  @editor %{editor?: true, bar?: true, save: ""}
  @kinds %{
    "exchange" => %{noun: "exchange", section: :monitor, crumbs: @live},
    "trace" => %{noun: "trace", section: :monitor, crumbs: @live},
    "pipeline-executions" => %{
      noun: "exchange's pipeline executions",
      section: :monitor,
      crumbs: @live
    },
    "flow-compare" => %{noun: "comparison", section: :monitor, crumbs: @live},
    "flow-compare-many" => %{noun: "comparison", section: :monitor, crumbs: @live},
    "test-execution" => %{
      noun: "test execution",
      section: :tests,
      crumbs: [{"Tests", "/tests"}]
    },
    "test" => %{
      noun: "test",
      section: :tests,
      crumbs: [{"Tests", "/tests"}],
      editor?: true,
      bar?: true,
      submit: "#page-test-editor-form",
      help: :test_editor
    },
    "release-compare" => %{
      noun: "comparison",
      section: :pipelines,
      crumbs: [@pipelines, {"Releases", "/pipelines?pipelines_tab=releases"}]
    },
    "schema-history" => %{noun: "schema's history", section: :pipelines, crumbs: @apis},
    "api-definition-history" => %{
      noun: "API definition's history",
      section: :pipelines,
      crumbs: @apis
    },
    "client" =>
      Map.merge(@editor, %{
        noun: "client",
        section: :admin,
        crumbs: [{"Clients", "/tenants/{tenant}?tenants_tab=clients"}]
      }),
    "reverse-site" =>
      Map.merge(@editor, %{
        noun: "reverse site",
        section: :admin,
        crumbs: [{"Sites", "/tenants/{tenant}?tenants_tab=reverse_sites"}]
      }),
    "pipeline-trigger" =>
      Map.merge(@editor, %{
        noun: "trigger",
        section: :pipelines,
        crumbs: [@pipelines, {"Triggers", "/pipelines?pipelines_tab=triggers"}]
      }),
    "schema" => Map.merge(@editor, %{noun: "schema", section: :pipelines, crumbs: @apis}),
    "example" => Map.merge(@editor, %{noun: "example", section: :pipelines, crumbs: @apis}),
    "api-definition" =>
      Map.merge(@editor, %{noun: "API definition", section: :pipelines, crumbs: @apis}),
    "pipeline-test" => %{
      noun: "pipeline test",
      section: :pipelines,
      crumbs: [@pipelines],
      editor?: true,
      save: "-editor"
    },
    "replay" => %{noun: "request", section: :monitor, crumbs: @live, editor?: true},
    "resource-ui" => %{
      noun: "item",
      section: :resources,
      crumbs: [{"Resources", "/resources"}]
    }
  }

  # The types whose page shows recorded traffic in its name.
  @recorded ~w(exchange flow-compare replay)

  # The item's `Item.path/1` the other way: the rest of its key. One that is no id
  # of the type's (`Item.valid_id?/1`) is refused when the item is read.
  defp item_id("flow-compare", %{"id" => id, "pipeline" => pipeline}, _tenant_id)
       when is_binary(pipeline),
       do: "#{id}:#{pipeline}"

  defp item_id("flow-compare-many", %{"id" => id} = params, _tenant_id),
    do: "#{text(params, "pipeline")}:#{id}"

  defp item_id("release-compare", params, _tenant_id),
    do: "#{text(params, "from")}..#{text(params, "to")}"

  defp item_id(type, %{"id" => id}, tenant_id)
       when type in ~w(schema-history api-definition-history api-definition client reverse-site),
       do: "#{tenant_id}:#{id}"

  defp item_id("pipeline-trigger", %{"id" => "new"} = params, tenant_id),
    do: join([tenant_id, "new-#{text(params, "kind")}", params["pipeline"]])

  defp item_id("schema", %{"id" => "new"} = params, tenant_id),
    do: join([tenant_id, "new", encoded(params, "namespace")])

  defp item_id("example", %{"id" => "new"} = params, tenant_id),
    do: join([tenant_id, "new", params["definition"], encoded(params, "operation")])

  defp item_id(type, %{"id" => id}, tenant_id) when type in ~w(pipeline-trigger schema example),
    do: "#{tenant_id}:#{id}"

  defp item_id("pipeline-test", %{"id" => "new"} = params, _tenant_id),
    do: "new?" <> query(params, ~w(pipeline request_draft))

  defp item_id("test", %{"id" => id} = params, _tenant_id) do
    if is_binary(params["test_run"]), do: "#{id}?run=#{params["test_run"]}", else: id
  end

  # `/tests/new` has no id.
  defp item_id("test", params, _tenant_id) do
    case query(params, ~w(type from_exchange)) do
      "" -> "new"
      query -> "new?" <> query
    end
  end

  defp item_id("replay", %{"id" => id} = params, _tenant_id) do
    source = if is_binary(params["source"]), do: params["source"] <> ":", else: ""

    case query(params, ~w(pipeline request_draft run_draft through)) do
      "" -> source <> id
      query -> source <> id <> "?" <> query
    end
  end

  defp item_id("resource-ui", %{"owner" => owner, "id" => id} = params, tenant_id) do
    names = for {"p_" <> _rest = name, _value} <- params, do: name

    case query(params, ["arg" | Enum.sort(names)]) do
      "" -> "#{tenant_id}:#{owner}:#{id}"
      query -> "#{tenant_id}:#{owner}:#{id}?#{query}"
    end
  end

  defp item_id(_type, %{"id" => id}, _tenant_id), do: id

  defp join(parts), do: parts |> Enum.filter(&is_binary/1) |> Enum.join(":")

  defp encoded(params, name) do
    if is_binary(params[name]), do: URI.encode_www_form(params[name])
  end

  defp query(params, names) do
    URI.encode_query(for name <- names, is_binary(params[name]), do: {name, params[name]})
  end

  # A query parameter can be a list or a map.
  defp text(params, name) do
    case params[name] do
      value when is_binary(value) -> value
      _none -> ""
    end
  end

  @doc "The item on the page, for the assistant (`AssistantHook.page_context/1`)."
  @spec assistant_page_context(map()) :: keyword()
  def assistant_page_context(%{tab: %{key: key}}), do: [workbench_tab: key]
  def assistant_page_context(_assigns), do: []

  @impl true
  def mount(params, _session, socket) do
    user = socket.assigns.current_user
    type = Atom.to_string(socket.assigns.live_action)
    kind = Map.fetch!(@kinds, type)
    tenant_id = user.current_tenant_id
    key = type <> ":" <> item_id(type, params, tenant_id)

    socket =
      socket
      |> assign(:current_scope, user)
      |> assign(:tenant_id, tenant_id)
      |> assign(:timezone, Map.get(user, :timezone) || "UTC")
      |> assign(:kind, kind)
      |> assign(:crumbs, crumbs(kind, tenant_id))
      |> assign(:recorded?, type in @recorded)
      |> assign(:leave_to, nil)
      |> assign(:leave_when_saved, nil)

    # Some items open as the address says (a test's layout and tab).
    page_url = "/?" <> URI.encode_query(for {name, "" <> value} <- params, do: {name, value})

    case Host.load(key, %{current_user: user, tenant_id: tenant_id, page_url: page_url}) do
      {:ok, tab} ->
        if connected?(socket) and tenant_id, do: Host.follow_tenant(tenant_id)
        if connected?(socket), do: Workbench.take_handoff(socket, tab.key)

        {:ok,
         socket
         |> assign(:crumbs, crumbs(kind, tenant_id) ++ parent(type, tab.state, tenant_id))
         |> put_tab(tab)
         |> put_address(
           Workbench.item_path(stored_key(tab), tenant_id) || Workbench.item_path(key, tenant_id)
         )}

      {:error, {:turned_off, name}} ->
        Logger.info("[ItemLive] Not opening #{inspect(key)}: #{name} is turned off")
        {:ok, leave(socket, "#{name} is turned off for this tenant.")}

      {:error, reason} ->
        Logger.warning("[ItemLive] Could not open #{inspect(key)}: #{inspect(reason)}")
        {:ok, leave(socket, refusal(kind, key, reason, {user, tenant_id}))}
    end
  end

  # A new test needs the tenant admin or developer role.
  defp refusal(_kind, "test:new" <> _seed, "probes are not enabled", _viewer),
    do: "Probes are not enabled"

  defp refusal(kind, "test:new" <> _seed, _reason, {user, tenant_id}) do
    case TestWriteAccess.check(user, tenant_id) do
      :granted -> "A new #{kind.noun} could not be opened."
      access -> TestWriteAccess.refusal_message(access, "create tests")
    end
  end

  defp refusal(kind, _key, _reason, _viewer),
    do: "That #{kind.noun} could not be opened. It may be deleted."

  # The item is read once, at mount: a patch only follows its state.
  @impl true
  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  # A link, Back or Forward the `LeaveGuard` hook held back.
  @impl true
  def handle_event("leave_page", %{"href" => href}, socket) when is_binary(href),
    do: {:noreply, ask_to_leave(socket, href)}

  def handle_event("stay", _params, socket),
    do: {:noreply, assign(socket, :leave_to, nil)}

  def handle_event("discard_and_leave", _params, %{assigns: %{leave_to: "" <> path}} = socket),
    do: {:noreply, push_navigate(socket, to: path)}

  # Save and leave sends three events: this, the item's own `save`, and
  # `save_tried`. The item answers its save with messages to this process,
  # so what `save_tried` sends to it too comes after them all.
  def handle_event("save_and_leave", _params, %{assigns: %{leave_to: "" <> path}} = socket),
    do: {:noreply, assign(socket, leave_to: nil, leave_when_saved: path)}

  def handle_event("save_tried", _params, socket) do
    send(self(), :save_tried)
    {:noreply, socket}
  end

  def handle_event(event, params, socket) do
    Logger.warning("[ItemLive] Ignoring #{inspect(event)} (#{inspect(Map.keys(params))})")
    {:noreply, socket}
  end

  # The item lets go of what it holds (a shared draft gets the last of the
  # text typed), as a tab no longer drawn does.
  @impl true
  def terminate(_reason, %{assigns: %{tab: %{type: module} = tab}} = socket) do
    if connected?(socket) and Item.implements?(module, :deactivate, 1), do: module.deactivate(tab)
    :ok
  end

  def terminate(_reason, _socket), do: :ok

  # A save that was refused: the page stays, with what the item says of it.
  @impl true
  def handle_info(:save_tried, socket), do: {:noreply, assign(socket, :leave_when_saved, nil)}

  def handle_info({:workbench_item_state, key, state}, %{assigns: %{tab: %{key: key}}} = socket),
    do: {:noreply, put_state(socket, state)}

  def handle_info({:workbench_open, key, tenant_id}, socket) do
    %{tab: tab, tenant_id: page_tenant_id} = socket.assigns

    if String.starts_with?(key, tab.type.type() <> ":") do
      {:noreply, go(socket, Workbench.item_path(key, tenant_id))}
    else
      opts = if tenant_id == page_tenant_id, do: [], else: [tenant: :key]
      {:noreply, Workbench.open_or_queue(socket, key, opts)}
    end
  end

  def handle_info({:workbench_close, _key}, socket), do: {:noreply, to_list(socket)}

  # The item moved the page (`Workbench.navigate/3`) and asked the Workbench
  # over it to step aside: here it is the page that goes.
  def handle_info(:workbench_minimise, socket), do: {:noreply, socket}

  def handle_info({:workbench_item, _key, message}, socket),
    do: {:noreply, offer(socket, message)}

  def handle_info(message, socket), do: {:noreply, offer(socket, message)}

  defp offer(socket, message) do
    %{tab: tab, current_user: user} = socket.assigns
    ctx = %{current_user: user, tenant_id: tab.tenant_id, shown?: true, pane: :page}

    case Host.handle_info(message, tab, ctx) do
      {:ok, state, effects} ->
        socket |> put_state(state) |> settle(effects)

      :unhandled ->
        # Named by its tag alone: an item's message can hold recorded traffic.
        tag = if is_tuple(message), do: elem(message, 0), else: message
        Logger.debug("[ItemLive] Ignoring a message #{inspect(tag, limit: 5)}")
        socket
    end
  end

  # Save and leave: gone once nothing is unsaved. A page does one
  # navigation, so the address is left alone then.
  defp settle(%{assigns: %{leave_when_saved: "" <> path}} = socket, effects) do
    if stays_for?(socket.assigns.tab) do
      Enum.reduce(effects, socket, &effect/2)
    else
      told = for {:notify, _level, _message} = effect <- effects, do: effect
      told |> Enum.reduce(socket, &effect/2) |> push_navigate(to: path)
    end
  end

  defp settle(socket, effects), do: Enum.reduce(effects, socket, &effect/2)

  defp effect({:notify, level, message}, socket), do: Host.notify(socket, level, message)
  defp effect({:push_event, event, payload}, socket), do: push_event(socket, event, payload)
  defp effect(:close, socket), do: to_list(socket)

  defp effect(:persist, socket) do
    %{tab: tab, tenant_id: tenant_id} = socket.assigns

    # A new test has the address it was opened by until it is saved.
    path = Workbench.item_path(stored_key(tab), tenant_id) || socket.assigns.address
    socket |> put_address(path) |> push_patch(to: path, replace: true)
  end

  # Its own page has no other tab to give way to.
  defp effect({rekey, key}, socket) when rekey in [:rekey, :rekey_if_free],
    do: effect(:persist, put_tab(socket, %{socket.assigns.tab | key: key}))

  defp effect(effect, socket) do
    Logger.warning("[ItemLive] No page does #{inspect(effect)} for #{socket.assigns.tab.key}")
    socket
  end

  defp put_state(%{assigns: %{tab: tab}} = socket, state),
    do: put_tab(socket, %{tab | state: state, title: tab.type.title(state)})

  defp put_tab(socket, tab) do
    unsaved? = Host.unsaved?(tab)
    kept? = unsaved? and Host.keeps_draft?(tab)

    socket
    |> assign(:tab, tab)
    |> assign(:page_title, tab.title)
    |> assign(:unsaved, if(unsaved?, do: if(kept?, do: :kept, else: :lost)))
  end

  # What Save and leave does not leave behind: changes that are still
  # unsaved, and a password the save made, which is shown once.
  defp stays_for?(%{state: %{reveal: reveal}}) when not is_nil(reveal), do: true
  defp stays_for?(tab), do: Host.unsaved?(tab)

  # The item opened another of its kind in its place.
  defp go(%{assigns: %{unsaved: :lost}} = socket, path), do: assign(socket, :leave_to, path)
  defp go(socket, path), do: push_navigate(socket, to: path)

  # Only an address of this app is followed.
  defp ask_to_leave(socket, href) do
    case URI.parse(href) do
      %URI{path: "/" <> _rest = path, query: query} ->
        if String.starts_with?(path, "//"),
          do: refuse_leaving(socket),
          else: go(socket, if(query, do: path <> "?" <> query, else: path))

      _no_path ->
        refuse_leaving(socket)
    end
  end

  defp refuse_leaving(socket) do
    Logger.warning("[ItemLive] Not leaving for an address that is no page's")
    socket
  end

  # `current_uri` is what the menu's links take their parameters from, so of
  # the item's own (`pipeline`, `from`, `to`) it has none.
  defp put_address(socket, address) do
    %URI{path: path} = URI.parse(address)

    socket
    |> assign(:address, address)
    |> assign(:current_uri, with_query(path, tenant_id: socket.assigns.tenant_id))
  end

  # What a reload opens the item by.
  defp stored_key(%{type: module, state: state, key: key}),
    do: if(Item.implements?(module, :storage_key, 1), do: module.storage_key(state), else: key)

  defp leave(socket, message), do: socket |> put_flash(:error, message) |> to_list()

  defp to_list(%{assigns: %{crumbs: crumbs}} = socket) do
    {_label, path} = List.last(crumbs)
    push_navigate(socket, to: path)
  end

  defp crumbs(%{crumbs: crumbs}, tenant_id) do
    for {label, path} <- crumbs do
      path = String.replace(path, "{tenant}", to_string(tenant_id))
      {label, with_query(path, tenant_id: tenant_id)}
    end
  end

  # What one item belongs to, a page itself.
  defp parent("pipeline-test", %{owner: %{id: id, name: name}}, tenant_id),
    do: [{name, with_query("/pipelines/#{id}/flow?pipeline_tab=tests", tenant_id: tenant_id)}]

  defp parent("example", %{definition: definition}, tenant_id),
    do: [definition_crumb(definition, tenant_id)]

  defp parent("schema", %{owner: %{id: _, name: _} = definition}, tenant_id),
    do: [definition_crumb(definition, tenant_id)]

  defp parent(_type, _state, _tenant_id), do: []

  defp definition_crumb(%{id: id, name: name}, tenant_id),
    do: {name, with_query("/pipelines/apis/#{id}", tenant_id: tenant_id)}

  defp with_query(path, query) do
    case Enum.reject(query, fn {_name, value} -> is_nil(value) end) do
      [] -> path
      query -> path <> if(path =~ "?", do: "&", else: "?") <> URI.encode_query(query)
    end
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :heading, Host.heading(assigns.tab))

    ~H"""
    <Layouts.app
      page={if(@kind[:editor?], do: :workspace, else: :record)}
      fill={@kind[:editor?] == true}
      flash={@flash}
      current_scope={@current_scope}
      current_user={@current_user}
      user_tenants={@user_tenants}
      environment_picker={assigns[:environment_picker]}
      default_tenant_id={@default_tenant_id}
      static_changed?={@static_changed?}
      alerts_count={assigns[:alerts_count]}
      current_uri={@current_uri}
      active_section={@kind.section}
      persistent_notifications={@persistent_notifications}
    >
      <:heading :let={crumbs} crumbs={@crumbs}>
        <.page_heading id="item-page" title={@heading} crumbs={crumbs} private={@recorded?}>
          <.help_link :if={@kind[:help]} topic={@kind.help} />
          <.help_link :if={!@kind[:help]} topic={:item_page} />
        </.page_heading>
      </:heading>
      <:actions>
        <div id="item-page-actions" class="alternera-item-actions">
          <Host.actions :if={!@kind[:editor?]} tab={@tab} pane={:page} />
          <button
            type="button"
            id="item-page-open-in-workbench"
            data-workbench-open={@tab.key}
            class="alternera-btn alternera-btn-secondary alternera-workbench-only"
            disabled={@unsaved == :lost}
            title={@unsaved == :lost && "Save or discard your changes first"}
          >
            <.icon name="hero-briefcase" class="w-4 h-4 mr-1.5" /> Open in Workbench
          </button>
        </div>
      </:actions>
      <div
        :if={@unsaved == :lost}
        id="item-page-leave-guard"
        phx-hook="LeaveGuard"
        data-path={@address}
        class="hidden"
      >
      </div>
      <div
        id="item-page"
        class={if(@kind[:editor?], do: "alternera-page-fill", else: "alternera-card p-4")}
      >
        <div class={@kind[:editor?] && "alternera-item-scroll"}>
          <Host.body
            tab={@tab}
            pane={:page}
            current_user={@current_user}
            timezone={@timezone}
            return_to={@address}
          />
        </div>
        <div :if={@kind[:bar?]} id="item-page-bar" class="alternera-item-bar">
          <div id="item-page-saved" role="status" class="mr-auto flex flex-wrap items-center gap-2">
            <.unsaved_state unsaved={@unsaved} new?={new?(@tab)} />
          </div>
          <Host.actions tab={@tab} pane={:page} />
        </div>
      </div>
      <.leave_dialog :if={@leave_to} tab={@tab} kind={@kind} />
    </Layouts.app>
    """
  end

  defp save(js, %{submit: form}, _tab), do: JS.dispatch(js, "submit", to: form)

  defp save(js, %{save: element}, tab),
    do: JS.push(js, "save", target: "#" <> Workbench.item_dom_id(tab.key, :page) <> element)

  attr :unsaved, :atom, required: true
  attr :new?, :boolean, required: true

  defp unsaved_state(%{unsaved: nil} = assigns) do
    ~H"""
    {if @new?, do: "Not created yet", else: "No unsaved changes"}
    """
  end

  defp unsaved_state(assigns) do
    ~H"""
    <.alternera_badge color="amber">Unsaved changes</.alternera_badge>
    {if @unsaved == :kept, do: "Kept in your draft", else: "Only here until you save"}
    """
  end

  defp new?(%{key: key}), do: key =~ ~r/:new(\z|[-:?])/

  attr :tab, :map, required: true
  attr :kind, :map, required: true

  defp leave_dialog(assigns) do
    ~H"""
    <.alternera_modal
      id="item-page-leave"
      show
      size="md"
      title="Leave without saving?"
      on_cancel="stay"
    >
      <:body>
        <p class="text-sm text-gray-700 dark:text-gray-200">
          Your changes to “{@tab.title}” are not saved. They are lost when you leave this page.
        </p>
      </:body>
      <%!-- The first is drawn rightmost. --%>
      <:actions>
        <button
          :if={@kind[:save] || @kind[:submit]}
          type="button"
          id="item-page-save-leave"
          phx-click={JS.push("save_and_leave") |> save(@kind, @tab) |> JS.push("save_tried")}
          class="alternera-btn alternera-btn-primary"
        >
          Save and leave
        </button>
        <button
          type="button"
          id="item-page-discard-leave"
          phx-click="discard_and_leave"
          class="alternera-btn alternera-btn-danger-outline"
        >
          Discard and leave
        </button>
        <button
          type="button"
          id="item-page-stay"
          phx-click="stay"
          class="alternera-btn alternera-btn-secondary"
        >
          Stay
        </button>
      </:actions>
    </.alternera_modal>
    """
  end
end
