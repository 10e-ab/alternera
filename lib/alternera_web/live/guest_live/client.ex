defmodule AlterneraWeb.GuestLive.Client do
  @moduledoc """
  A client whose keys the guest handles (plan 072 phase 9,
  `stakeholder-login-page.html` screen 9), at `/guest/clients/:id`: its
  plan, what it has used today, the APIs it may call, its keys and what
  happened with them.

  The client, its plan and its APIs are read through `GuestLive.Scope`.
  The keys are not: they are read, made, replaced, ended and removed
  through `Accounts.ClientKeys` with the guest as the actor, so the Ash
  policy on `Accounts.ClientApiKey` decides every one of those. A new
  key's text is shown once, in this process's assigns, and nowhere after.

  Parts of the mockup with nothing behind them yet are left out: the
  busiest minute, the 30-day chart, refusals by reason, per-key last use,
  reading-only APIs and the API docs links.
  """

  use AlterneraWeb, :live_view

  require Logger

  alias Alternera.Accounts.{ClientApiKey, ClientKeys}
  alias Alternera.SystemActor
  alias AlterneraWeb.GuestLive.Scope
  alias AlterneraWeb.HomeLive
  alias AlterneraWeb.TenantShow.ClientUsage

  on_mount {AlterneraWeb.GuestAuth, :guest_required}

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    %{person: person, tenant_id: tenant_id} = socket.assigns

    case Scope.client(tenant_id, person, id) do
      {:ok, client} ->
        {:ok,
         socket
         |> assign(:page_title, client.display_name)
         |> assign(client: client, apis: Scope.client_apis(tenant_id, client))
         |> assign(making: false, form: key_form(), shown: nil, sure: nil)
         |> assign(:usage, usage(tenant_id, client))
         |> read_keys()}

      :not_found ->
        {:ok,
         socket
         |> put_flash(:error, "That client is not in your view.")
         |> push_navigate(to: "/guest")}
    end
  end

  defp key_form(name \\ ""), do: to_form(%{"name" => name}, as: :key)

  defp usage(tenant_id, client) do
    case ClientUsage.load(tenant_id, ClientUsage.user_key(client.id), client.usage_plan) do
      {:ok, usage} -> {:ok, usage, ClientUsage.site_names(tenant_id, SystemActor.new())}
      {:error, message} -> {:error, message}
    end
  end

  defp read_keys(socket) do
    %{tenant_id: tenant_id, client: client, current_user: user} = socket.assigns

    with {:ok, keys} <- ClientKeys.list(tenant_id, client.id, user),
         {:ok, log} <- ClientKeys.log(tenant_id, client.id, user),
         {:ok, made_by} <- ClientKeys.makers(tenant_id, keys) do
      # A replaced key stays under the one that replaced it.
      keys =
        Enum.sort_by(
          keys,
          &{String.downcase(&1.name), -DateTime.to_unix(&1.inserted_at, :microsecond)}
        )

      assign(socket, keys: keys, log: log, made_by: made_by, failed: false)
    else
      {:error, _error} -> assign(socket, keys: [], log: [], made_by: %{}, failed: true)
    end
  end

  @impl true
  def handle_event("make", _params, socket),
    do: {:noreply, assign(socket, making: true, form: key_form())}

  def handle_event("not_now", _params, socket), do: {:noreply, assign(socket, making: false)}
  def handle_event("saved", _params, socket), do: {:noreply, assign(socket, :shown, nil)}

  def handle_event("create", %{"key" => %{"name" => name}}, socket) do
    %{tenant_id: tenant_id, client: client, current_user: user} = socket.assigns

    case String.trim(name) do
      "" ->
        {:noreply,
         assign(socket, :form, key_form(name))
         |> put_flash(:error, "Give the key a name, so you know where it is used.")}

      name ->
        case ClientKeys.make(tenant_id, client.id, name, user) do
          {:ok, _key, text} ->
            shown = %{title: ~s(The key "#{name}"), text: text, note: nil}
            {:noreply, socket |> assign(making: false, shown: shown, sure: nil) |> read_keys()}

          {:error, error} ->
            Logger.error("Guest client: making a key for #{client.id} failed: #{inspect(error)}")
            {:noreply, put_flash(socket, :error, "The key could not be made.")}
        end
    end
  end

  def handle_event("replace", %{"id" => id}, socket) do
    with %ClientApiKey{} = key <- find_key(socket, id),
         {:ok, _new, text, old} <- ClientKeys.replace(key, socket.assigns.current_user) do
      shown = %{
        title: ~s(The new key for "#{key.name}"),
        text: text,
        note:
          "The one before keeps working until #{HomeLive.day(old.expires_at)}, so you can move over without a stop."
      }

      {:noreply, socket |> assign(shown: shown, sure: nil) |> read_keys()}
    else
      other -> refused(socket, "replace", id, other)
    end
  end

  def handle_event(action, %{"id" => id}, socket) when action in ["end_now", "remove"] do
    if socket.assigns.sure == {action, id} do
      user = socket.assigns.current_user

      result =
        case find_key(socket, id) do
          %ClientApiKey{} = key when action == "end_now" -> ClientKeys.end_now(key, user)
          %ClientApiKey{} = key -> ClientKeys.remove(key, user)
          nil -> nil
        end

      case result do
        {:ok, _} -> {:noreply, socket |> assign(:sure, nil) |> read_keys()}
        :ok -> {:noreply, socket |> assign(:sure, nil) |> read_keys()}
        other -> refused(socket, action, id, other)
      end
    else
      {:noreply, assign(socket, :sure, {action, id})}
    end
  end

  defp find_key(socket, id), do: Enum.find(socket.assigns.keys, &(&1.id == id))

  defp refused(socket, action, id, result) do
    Logger.error("Guest client: #{action} of key #{id} failed: #{inspect(result)}")

    {:noreply,
     socket |> assign(:sure, nil) |> put_flash(:error, "That did not go through.") |> read_keys()}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.guest
      flash={@flash}
      person={@person}
      tenants={@guest_tenants}
      tenant_id={@tenant_id}
      clients={@guest_clients}
      active={:clients}
    >
      <div class="alternera-page" id="guest-client">
        <div class="alternera-page-crumbs">
          <.link navigate="/guest">Home</.link> / Clients / <b>{@client.display_name}</b>
        </div>
        <div class="alternera-page-titlebar">
          <div>
            <h1 class="alternera-page-title" id="guest-client-title">{@client.display_name}</h1>
            <p class="alternera-page-lede">
              Its way in to the APIs published here. You handle its keys.
            </p>
          </div>
          <div class="alternera-page-actions">
            <.link
              navigate="/guest/requests/new"
              class="alternera-btn alternera-btn-secondary"
              id="guest-client-ask"
            >
              Ask for more
            </.link>
          </div>
        </div>

        <div id="guest-client-facts" class="alternera-card p-4 mb-6">
          <.alternera_detail_list layout="grid" cols={3}>
            <:item label="Plan">{plan_words(@client.usage_plan)}</:item>
            <:item label="May call">
              {if @apis == [],
                do: "No published API yet",
                else: Enum.map_join(@apis, " · ", &api_name/1)}
            </:item>
            <:item label="Last call">{last_call(@client.last_used_at)}</:item>
          </.alternera_detail_list>
        </div>

        <div id="guest-client-keys" class="mb-6">
          <.alternera_section title="Keys">
            <:action>
              <button
                :if={not @making}
                type="button"
                id="guest-key-make"
                class="alternera-btn alternera-btn-primary alternera-btn-sm"
                phx-click="make"
              >
                Make a key
              </button>
            </:action>

            <.form
              :if={@making}
              for={@form}
              id="guest-key-form"
              phx-submit="create"
              class="flex items-end gap-3 mb-4"
            >
              <div class="grow">
                <.input
                  field={@form[:name]}
                  label="Call it, so you know where it is used"
                  control_size="sm"
                />
              </div>
              <button
                type="submit"
                class="alternera-btn alternera-btn-primary alternera-btn-sm"
                id="guest-key-create"
              >Make it</button>
              <button
                type="button"
                class="alternera-btn alternera-btn-secondary alternera-btn-sm"
                phx-click="not_now"
              >Not now</button>
            </.form>

            <.callout :if={@shown} kind={:warning} id="guest-key-once" class="mb-4">
              <:title>{@shown.title}</:title>
              <p>
                This is the only time it is shown. Alternera does not keep it and nobody can look it up later, not an admin either.
              </p>
              <.code_block id="guest-key-once-text" label="The new key" phx-no-format>{@shown.text}</.code_block>
              <p :if={@shown.note} class="mt-2">{@shown.note}</p>
              <button
                type="button"
                id="guest-key-saved"
                class="alternera-btn alternera-btn-secondary alternera-btn-sm mt-3"
                phx-click="saved"
              >
                I have saved it
              </button>
            </.callout>

            <.callout :if={@failed} kind={:error} id="guest-keys-failed" class="mb-4">
              The keys could not be read right now.
            </.callout>

            <p :if={@keys == [] and not @failed} class="alternera-page-note" id="guest-keys-none">
              The client has no key yet.
            </p>
            <table
              :if={@keys != []}
              class="alternera-table alternera-table-compact text-sm"
              id="guest-keys"
            >
              <thead>
                <tr>
                  <th>Name</th><th>Starts with</th><th>Made</th><th>State</th><th class="text-right">
                    Actions
                  </th>
                </tr>
              </thead>
              <tbody>
                <tr :for={key <- @keys} id={"guest-key-#{key.id}"}>
                  <td>
                    <b>{key.name}</b>
                    <span :if={before?(key, @keys)} class="text-gray-500 dark:text-gray-400"> · the one before</span>
                  </td>
                  <td class="font-mono">{key.key_hint}…</td>
                  <td>
                    {HomeLive.day(key.inserted_at)} by {who(Map.get(@made_by, key.id), @current_user)}
                  </td>
                  <td>
                    <.alternera_badge color={state_color(key)}>{state_words(key)}</.alternera_badge>
                  </td>
                  <td class="text-right whitespace-nowrap">
                    <%= cond do %>
                      <% ClientKeys.works?(key) and is_nil(key.expires_at) -> %>
                        <button
                          type="button"
                          class="alternera-btn alternera-btn-secondary alternera-btn-xs"
                          id={"guest-key-replace-#{key.id}"}
                          phx-click="replace"
                          phx-value-id={key.id}
                        >
                          Replace
                        </button>
                        <.sure_button action="remove" key={key} sure={@sure} label="Remove" />
                      <% ClientKeys.works?(key) -> %>
                        <.sure_button action="end_now" key={key} sure={@sure} label="End it now" />
                      <% true -> %>
                        <.sure_button action="remove" key={key} sure={@sure} label="Remove" />
                    <% end %>
                  </td>
                </tr>
              </tbody>
            </table>
            <p class="alternera-page-note mt-3">
              Replacing a key keeps the old one working for {ClientApiKey.phase_out_days()} days. Ending or removing one stops it at once.
            </p>
          </.alternera_section>
        </div>

        <%!-- Two columns, as the mockup pairs them: what it used beside what
             it may call, and below them the key log. --%>
        <div class="alternera-home-two" id="guest-client-columns">
          <div>
            <div id="guest-client-usage" class="mb-6">
              <.alternera_section title="What it has used">
                <%= case @usage do %>
                  <% {:ok, %{buckets: []}, _names} -> %>
                    <p class="alternera-page-note" id="guest-usage-none">
                      {if @client.usage_plan,
                        do: "Its plan has no limit on calls a day or a month.",
                        else: "It has no plan, so nothing is counted against one."}
                    </p>
                  <% {:ok, %{buckets: buckets}, names} -> %>
                    <ul class="space-y-1">
                      <li :for={bucket <- buckets}>
                        <b>{ClientUsage.delimit(bucket.used)}</b>
                        of {ClientUsage.delimit(bucket.used + bucket.left)} calls {period_words(
                          @client.usage_plan
                        )}{if length(buckets) > 1,
                          do: " at #{ClientUsage.bucket_label(bucket.bucket, names)}",
                          else: ""}
                      </li>
                    </ul>
                  <% {:error, message} -> %>
                    <p class="alternera-page-note">{message}.</p>
                <% end %>
              </.alternera_section>
            </div>
          </div>
          <div>
            <div id="guest-client-apis" class="mb-6">
              <.alternera_section title="What it may call">
                <p :if={@apis == []} class="alternera-page-note">
                  No API is published where it signs in yet.
                </p>
                <ul :if={@apis != []} class="space-y-2">
                  <li :for={api <- @apis} id={"guest-api-#{api.id}"}>
                    <b>{api_name(api)}</b>
                    <span :if={api.description} class="text-gray-600 dark:text-gray-300"> · {api.description}</span>
                  </li>
                </ul>
              </.alternera_section>
            </div>

            <div id="guest-client-log">
              <.alternera_section title="What happened with the keys">
                <p :if={@log == []} class="alternera-page-note">Nothing yet.</p>
                <ul :if={@log != []} class="alternera-home-log alternera-home-log-stacked">
                  <li :for={entry <- @log}>
                    <div>
                      {log_line(entry, @current_user)}
                      <small><time datetime={DateTime.to_iso8601(entry.at)}>{at_words(entry.at)}</time></small>
                    </div>
                  </li>
                </ul>
                <p class="alternera-page-note mt-3">
                  An admin sees the same list. They can remove a key, and they cannot see one.
                </p>
              </.alternera_section>
            </div>
          </div>
        </div>
      </div>
    </Layouts.guest>
    """
  end

  attr :action, :string, required: true
  attr :key, :map, required: true
  attr :sure, :any, required: true
  attr :label, :string, required: true

  defp sure_button(assigns) do
    ~H"""
    <button
      type="button"
      class="alternera-btn alternera-btn-danger-outline alternera-btn-xs"
      id={"guest-key-#{@action}-#{@key.id}"}
      phx-click={@action}
      phx-value-id={@key.id}
    >
      {if @sure == {@action, @key.id}, do: "It stops at once. Sure?", else: @label}
    </button>
    """
  end

  defp before?(key, keys),
    do:
      key.expires_at != nil and
        Enum.any?(
          keys,
          &(&1.name == key.name and &1.id != key.id and
              DateTime.after?(&1.inserted_at, key.inserted_at))
        )

  defp state_words(key) do
    cond do
      not key.active -> "Turned off"
      ClientKeys.works?(key) and key.expires_at -> "Works until #{HomeLive.day(key.expires_at)}"
      ClientKeys.works?(key) -> "Works"
      true -> "Ended #{HomeLive.day(key.expires_at)}"
    end
  end

  defp state_color(key) do
    cond do
      not ClientKeys.works?(key) -> "gray"
      key.expires_at -> "amber"
      true -> "sky"
    end
  end

  defp who(%{id: id}, %{id: id}), do: "you"
  defp who(%{name: name}, _me) when is_binary(name) and name != "", do: name
  defp who(%{email: email}, _me) when not is_nil(email), do: to_string(email)
  defp who(_user, _me), do: "someone"

  @doc """
  One line of the key log, `me` named "you". The admin's key window uses
  it too. A person is named by their name; one with no name by their
  address, as it is written (never with a capital letter it does not
  have).
  """
  def log_line(entry, me) do
    who =
      case who(entry.who, me) do
        "you" -> "You"
        "someone" -> "Someone"
        name -> name
      end

    name = ~s("#{entry.name}")

    case entry.what do
      :made -> "#{who} made the key #{name}"
      :phased_out -> "#{who} replaced the key #{name}#{until(entry.expires_at)}"
      :ended -> "#{who} ended a key #{name}; calls with it are refused from then on"
      :removed -> "#{who} removed a key #{name}"
      :changed -> "#{who} changed the key #{name}"
    end
  end

  defp until(nil), do: ""

  defp until(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _} -> "; the one before works until #{HomeLive.day(at)}"
      _ -> ""
    end
  end

  defp until(%DateTime{} = at), do: "; the one before works until #{HomeLive.day(at)}"

  defp plan_words(nil), do: "None"

  defp plan_words(plan) do
    limits =
      [
        plan.rate_requests && plan.rate_per_seconds &&
          "#{ClientUsage.delimit(div(plan.rate_requests * 60, plan.rate_per_seconds))} calls a minute",
        plan.quota_requests &&
          "#{ClientUsage.delimit(plan.quota_requests)} #{if plan.quota_period == :month, do: "a month", else: "a day"}"
      ]
      |> Enum.filter(& &1)

    Enum.join([plan.name | limits], " · ")
  end

  defp period_words(%{quota_period: :month}), do: "this month"
  defp period_words(_plan), do: "today"

  # A log entry's day and time, as the last call is written.
  defp at_words(%DateTime{} = at), do: Calendar.strftime(at, "%-d %b %H:%M UTC")

  defp last_call(nil), do: "Not in the last 24 hours"
  defp last_call(%DateTime{} = at), do: Calendar.strftime(at, "%-d %b %H:%M UTC")

  @doc false
  def api_name(api),
    do: if(api.active_version, do: "#{api.name} #{api.active_version}", else: api.name)
end
