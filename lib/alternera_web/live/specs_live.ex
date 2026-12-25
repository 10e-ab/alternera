defmodule AlterneraWeb.SpecsLive do
  @moduledoc """
  Specs, `/specs`: the tenant's specs (`Alternera.Specs`), the first tab of
  the section it shares with **Requests** and **Tasks** (`WorkLive`). Laid
  out as those two are: a title, the section's tab bar
  (`SpecsLive.Components.section_tabs/1`), a filter panel and the list.

  Each spec shows its name, its summary, the systems that take part with
  their roles, how many scenarios it has and how many of them are proven,
  and how many pipelines carry it out. The find box (`?q=`, kept in the
  address) narrows the list in memory by name, summary, system and the
  sentences of the scenarios.

  **New spec** is offered to who may edit specs (a tenant admin or a
  developer, `SpecsLive.Components.can_edit?/3`); every member reads.
  """

  use AlterneraWeb, :live_view

  require Logger

  import AlterneraWeb.AlterneraEmptyState
  import AlterneraWeb.SpecsLive.Components

  alias Alternera.Specs.Library
  alias AlterneraWeb.CollapsedParams
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

  # The filter panel, collapsed, is in the address.
  @collapsed [filters_collapsed: "specs_filters_collapsed"]

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns.current_user
    tenant_id = user && user.current_tenant_id
    memberships = socket.assigns[:mount_memberships]

    tenant_query =
      if socket.assigns[:tenant_from_url] && tenant_id, do: %{"tenant_id" => tenant_id}, else: %{}

    {:ok,
     socket
     |> assign(:page_title, "Specs")
     |> assign(:current_scope, user)
     |> assign(:tenant_id, tenant_id)
     |> assign(:tenant_query, tenant_query)
     |> assign(:can_edit, can_edit?(user, tenant_id, memberships))
     |> assign(:can_admin, SystemsComponents.can_admin?(user, tenant_id, memberships))
     # Who works anyone's requests and tasks, for the Work counts.
     |> assign(:can_build, SystemsComponents.can_build?(user, tenant_id, memberships))
     |> assign(:q, "")
     |> assign(:filters_collapsed, false)
     |> assign(:specs, [])
     |> assign(:texts, %{})
     |> assign(:work_counts, %{requests: nil, tasks: nil})
     |> assign(:list_error, nil)
     |> assign(:modal, nil)
     |> assign(:form, new_form())
     |> assign(:form_error, nil)
     |> load()}
  end

  @impl true
  def handle_params(params, uri, socket) do
    q = if is_binary(params["q"]), do: params["q"], else: ""

    {:noreply,
     socket
     |> assign(:q, q)
     |> CollapsedParams.assign_from(params, uri, @collapsed)}
  end

  @impl true
  def handle_event("list_tab", %{"tab" => "specs"}, socket), do: {:noreply, socket}

  def handle_event("list_tab", %{"tab" => tab}, socket) when tab in ["requests", "tasks"],
    do: {:noreply, push_navigate(socket, to: tab_path(socket.assigns.tenant_query, tab))}

  def handle_event("filters", %{"filters" => filters}, socket),
    do: {:noreply, patch(socket, Map.get(filters, "q", ""))}

  def handle_event("clear_filters", _params, socket), do: {:noreply, patch(socket, "")}

  def handle_event("toggle_filters", _params, socket),
    do: {:noreply, CollapsedParams.toggle(socket, :filters_collapsed, "specs_filters_collapsed")}

  def handle_event("refresh", _params, socket), do: {:noreply, load(socket)}

  def handle_event("close_modal", _params, socket),
    do: {:noreply, assign(socket, modal: nil, form_error: nil)}

  def handle_event("change_spec", %{"spec" => params}, socket),
    do: {:noreply, assign(socket, :form, to_form(params, as: :spec))}

  def handle_event(event, params, socket) when event in ["new_spec", "save_spec"] do
    if socket.assigns.can_edit do
      write_event(event, params, socket)
    else
      Logger.warning(
        "Specs: #{event} refused for user #{socket.assigns.current_user.id}: neither a tenant admin nor a developer"
      )

      {:noreply,
       put_flash(socket, :error, "Only a tenant admin or a developer can change specs.")}
    end
  end

  defp write_event("new_spec", _params, socket),
    do: {:noreply, assign(socket, modal: :new, form: new_form(), form_error: nil)}

  defp write_event("save_spec", %{"spec" => params}, socket) do
    %{tenant_id: tenant_id, current_user: actor} = socket.assigns

    attrs = %{
      name: params["name"],
      summary: blank_to_nil(params["summary"]),
      features: lines(params["features"])
    }

    # The Library logs a refusal or a failure before it gives it back.
    case Library.create(tenant_id, actor, attrs) do
      {:ok, spec} ->
        {:noreply,
         socket
         |> assign(modal: nil, form_error: nil)
         |> push_navigate(
           to: SystemsComponents.href(socket.assigns.tenant_query, "/specs/#{spec.id}")
         )}

      {:error, error} ->
        {:noreply,
         assign(socket,
           form_error: page_message(error),
           form: to_form(params, as: :spec)
         )}
    end
  end

  defp new_form, do: to_form(%{"name" => "", "summary" => "", "features" => ""}, as: :spec)

  defp blank_to_nil(text) do
    case String.trim(text || "") do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp lines(text) do
    (text || "")
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp patch(socket, q) do
    query =
      if(String.trim(q) == "", do: %{}, else: %{"q" => q})
      |> Map.merge(CollapsedParams.query(socket.assigns, @collapsed))

    push_patch(socket, to: SystemsComponents.href(socket.assigns.tenant_query, "/specs", query))
  end

  defp load(%{assigns: %{tenant_id: nil}} = socket), do: socket

  defp load(socket) do
    %{tenant_id: tenant_id, current_user: user, can_build: can_build} = socket.assigns
    socket = assign(socket, :work_counts, work_counts(tenant_id, user, can_build))

    # The Library logs a failed read.
    with {:ok, specs} <- Library.list(tenant_id, user),
         {:ok, texts} <- Library.scenario_texts(tenant_id, user) do
      assign(socket, specs: specs, texts: texts, list_error: nil)
    else
      {:error, _logged} ->
        assign(socket, specs: [], texts: %{}, list_error: "The specs could not be read.")
    end
  end

  # The specs whose name, summary, systems (name or role) or scenarios hold
  # every word of the find box.
  defp keep(specs, texts, q) do
    case q |> String.downcase() |> String.split() do
      [] -> specs
      words -> Enum.filter(specs, &found?(haystack(&1, texts), words))
    end
  end

  defp found?(haystack, words), do: Enum.all?(words, &String.contains?(haystack, &1))

  defp haystack(row, texts) do
    systems = Enum.flat_map(row.participants, &[&1.name, &1.role])

    [row.spec.name, row.spec.summary | systems ++ Map.get(texts, row.spec.id, [])]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
    |> String.downcase()
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_scope={@current_scope}
      current_user={@current_user}
      user_tenants={@user_tenants}
      environment_picker={assigns[:environment_picker]}
      default_tenant_id={@default_tenant_id}
      static_changed?={@static_changed?}
      alerts_count={assigns[:alerts_count]}
      current_uri={SystemsComponents.href(@tenant_query, "/specs")}
      active_section={:specs}
    >
      <div id="specs-page">
        <div class="mb-4 flex flex-wrap justify-between items-start gap-3">
          <div>
            <h1 class="text-2xl font-bold text-gray-900 dark:text-white">
              Specs <.help_link topic={:specs} />
            </h1>
            <p class="mt-1 text-sm text-gray-600 dark:text-gray-300">
              What everything does today, in plain sentences, and which of them tests prove.
            </p>
          </div>
        </div>

        <.section_tabs
          active="specs"
          specs={if @list_error, do: nil, else: length(@specs)}
          requests={@work_counts.requests}
          tasks={@work_counts.tasks}
        />

        <% kept = keep(@specs, @texts, @q) %>
        <.alternera_filter_panel
          id="specs-filters"
          collapsed={@filters_collapsed}
          active_filter_count={if String.trim(@q) == "", do: 0, else: 1}
          displayed_count={length(kept)}
          total_count={length(@specs)}
          item_type="specs"
          filter_description="Find a spec by name, summary, system or scenario"
          toggle_event="toggle_filters"
          clear_event="clear_filters"
          filter_event="filters"
          grid_class="grid-cols-1"
          class="mb-4"
        >
          <.alternera_filter_text_input
            label="Search"
            name="filters[q]"
            value={@q}
            placeholder="Search by name, summary, system or scenario"
            phx-debounce="200"
          />
          <:action>
            <.refresh_button id="specs-refresh" phx-click="refresh" />
            <button
              :if={@can_edit}
              type="button"
              id="new-spec"
              phx-click="new_spec"
              data-palette-section="Actions"
              data-palette-action
              class="alternera-btn alternera-filter-btn alternera-btn-primary"
            >
              <.icon name="hero-plus" class="w-4 h-4 sm:mr-1" />
              <span class="hidden sm:inline">New spec</span>
            </button>
          </:action>
        </.alternera_filter_panel>

        <.callout :if={@list_error} kind={:error} id="specs-list-error" class="mb-4">
          {@list_error}
        </.callout>

        <%= cond do %>
          <% @list_error -> %>
          <% @specs == [] -> %>
            <.alternera_empty_state
              variant="card"
              icon="hero-clipboard-document-check"
              message="No specs yet"
              description={
                "A spec says what something does today, as plain sentences that tests prove. " <>
                  "It is named for what flows (\"Sales quotations\"), not for the systems." <>
                  if(@can_edit, do: "", else: " A tenant admin or a developer writes them.")
              }
              description_id="specs-empty"
              class="mb-6"
            >
              <:action :if={@can_edit}>
                <.alternera_button id="new-spec-empty" variant="primary" phx-click="new_spec">
                  New spec
                </.alternera_button>
              </:action>
            </.alternera_empty_state>
          <% kept == [] -> %>
            <div
              id="specs-no-match"
              class="alternera-prose-empty mb-6"
              style="max-width:none;cursor:default"
            >
              No spec matches.
              <button type="button" class="alternera-link-btn" phx-click="clear_filters">Clear the filter</button>
            </div>
          <% true -> %>
            <div
              id="specs-list"
              class="alternera-card mb-6 divide-y divide-gray-200 dark:divide-gray-700"
            >
              <.spec_row :for={row <- kept} row={row} tenant_query={@tenant_query} />
            </div>
        <% end %>
      </div>

      <.alternera_modal
        id="spec-modal"
        show={@modal == :new}
        title="New spec"
        on_cancel="close_modal"
      >
        <:body>
          <.form for={@form} id="spec-form" phx-change="change_spec" phx-submit="save_spec">
            <.callout :if={@form_error} id="spec-form-error" kind={:error} class="mb-4">
              {@form_error}
            </.callout>
            <.input
              field={@form[:name]}
              label="Name"
              placeholder="Sales quotations"
              phx-debounce="300"
            />
            <p class="alternera-page-note mt-1">
              Name it for what flows, not for the systems: systems join and leave.
            </p>
            <.input
              field={@form[:summary]}
              type="textarea"
              rows="2"
              label="Summary"
              placeholder="One or two sentences on what it does today."
              phx-debounce="300"
            />
            <.input
              field={@form[:features]}
              type="textarea"
              rows="4"
              label="Features, one on each line"
              placeholder="Create a quotation"
              phx-debounce="300"
            />
          </.form>
        </:body>
        <:actions>
          <.alternera_button variant="secondary" phx-click="close_modal">Cancel</.alternera_button>
          <.alternera_button id="save-spec" type="submit" variant="primary" form="spec-form">
            Create
          </.alternera_button>
        </:actions>
      </.alternera_modal>
    </Layouts.app>
    """
  end

  attr :row, :map, required: true
  attr :tenant_query, :map, required: true

  defp spec_row(assigns) do
    assigns = assign(assigns, :totals, totals(assigns.row.counts))

    ~H"""
    <div id={"spec-row-#{@row.spec.id}"} class="p-4 sm:px-6">
      <.link
        class="text-base font-semibold text-blue-600 dark:text-blue-400 hover:underline"
        navigate={SystemsComponents.href(@tenant_query, "/specs/#{@row.spec.id}")}
      >
        {@row.spec.name}
      </.link>
      <p :if={@row.spec.summary} class="mt-1 text-sm text-gray-600 dark:text-gray-300 max-w-prose">
        {@row.spec.summary}
      </p>
      <div class="mt-2 flex flex-wrap items-center gap-x-4 gap-y-2 text-sm text-gray-600 dark:text-gray-300">
        <span :if={@row.participants != []} class="inline-flex flex-wrap items-center gap-1.5">
          <.alternera_badge :for={system <- @row.participants} color="gray">
            {system_chip(system)}
          </.alternera_badge>
        </span>
        <span>{plural(@totals.total, "scenario")}</span>
        <.proof_counts counts={@row.counts} />
        <span>{plural(length(@row.pipelines), "pipeline")}</span>
      </div>
    </div>
    """
  end

  defp system_chip(system) do
    [system.name, system.role, if(system.exists?, do: nil, else: "removed")]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end
end
