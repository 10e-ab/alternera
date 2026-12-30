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

  What the client did comes from `Proxy.ClientUse`, as flushed once a
  minute: the calls a day over 30 days, the busiest minute today, each
  key's last use, the refusals of the last 7 days by reason with the newest
  as an example, keys nobody has whose first characters are one of its
  removed keys, and the calls in 7 days of each API whose site no other of
  its APIs shares (calls are counted a site, not an API).

  Parts of the mockup with nothing behind them yet are left out:
  reading-only APIs, the path a refused call asked for and the API docs
  links.
  """

  use AlterneraWeb, :live_view

  require Logger

  alias Alternera.Accounts.{ClientApiKey, ClientKeys}
  alias Alternera.Accounts.MemberName
  alias Alternera.Proxy.ClientUse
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
         |> assign(:use, use_of(tenant_id, client))
         |> assign(:last_call, last_call_at(tenant_id, client))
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

  # What the client did, as `Proxy.ClientUse` keeps it; `:error` when it
  # could not be read (`ClientUse` logs why).
  defp use_of(tenant_id, client) do
    now = DateTime.utc_now()
    today = DateTime.to_date(now)
    week = Date.add(today, -6)

    with {:ok, days} <- ClientUse.calls_a_day(tenant_id, client.id, 30, now),
         {:ok, busiest} <-
           ClientUse.busiest_minute(tenant_id, client.id, DateTime.new!(today, ~T[00:00:00])),
         {:ok, sites} <-
           ClientUse.calls_a_site(tenant_id, client.id, DateTime.new!(week, ~T[00:00:00])),
         {:ok, refusals} <- ClientUse.refusals(tenant_id, client.id, week),
         {:ok, unknown} <- ClientUse.unknown_keys(tenant_id, client.id, week) do
      {:ok, %{days: days, busiest: busiest, sites: sites, refusals: refusals, unknown: unknown}}
    else
      {:error, _error} -> :error
    end
  end

  # The later of the newest recorded exchange (the client's `last_used_at`,
  # 24 hours back) and the newest minute counted for it, so a client whose
  # calls are not recorded still has a last call. `:error` when the counted
  # minutes could not be read and no exchange says otherwise: "not in 31
  # days" would then be a guess.
  defp last_call_at(tenant_id, client) do
    case ClientUse.last_minute(tenant_id, client.id) do
      {:ok, %DateTime{} = minute} ->
        if client.last_used_at && DateTime.after?(client.last_used_at, minute),
          do: client.last_used_at,
          else: minute

      {:ok, nil} ->
        client.last_used_at

      {:error, _error} ->
        client.last_used_at || :error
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
      current_user={@current_user}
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
            <:item label="Last call">{last_call(@last_call)}</:item>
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
                  <th>Name</th><th>Starts with</th><th>Made</th><th>Last used</th><th>State</th><th class="text-right">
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
                  <td class="font-mono">{key.key_hint}{if !ClientApiKey.existing?(key), do: "…"}</td>
                  <td>
                    {HomeLive.day(key.inserted_at)} by {who(Map.get(@made_by, key.id), @current_user)}
                  </td>
                  <td>{if key.last_used_at, do: at_words(key.last_used_at), else: "Not yet"}</td>
                  <td>
                    <.alternera_badge color={state_color(key)}>{state_words(key)}</.alternera_badge>
                  </td>
                  <td class="text-right whitespace-nowrap">
                    <%= cond do %>
                      <% ClientKeys.works?(key) and is_nil(key.expires_at) -> %>
                        <button
                          :if={!ClientApiKey.existing?(key)}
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
                        <div
                          class="alternera-progress"
                          role="img"
                          aria-label={"#{used_percent(bucket)}% used"}
                        >
                          <span style={"width: #{used_percent(bucket)}%"}></span>
                        </div>
                      </li>
                    </ul>
                  <% {:error, message} -> %>
                    <p class="alternera-page-note">{message}.</p>
                <% end %>
                <%= case @use do %>
                  <% {:ok, use} -> %>
                    <p
                      :if={use.busiest}
                      class="alternera-page-note"
                      id="guest-usage-busiest"
                    >
                      {busiest_words(use.busiest, @client.usage_plan)}
                    </p>
                    <.call_days days={use.days} />
                  <% :error -> %>
                    <p class="alternera-page-note" id="guest-use-failed">
                      What it did could not be read right now.
                    </p>
                <% end %>
              </.alternera_section>
            </div>

            <div :if={match?({:ok, _}, @use)} id="guest-client-refused" class="mb-6">
              <.alternera_section title="Refused in 7 days">
                <.refusal_list use={elem(@use, 1)} plan={@client.usage_plan} usage={@usage} />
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
                    <span
                      :if={api_calls(api, @apis, @use)}
                      class="text-gray-600 dark:text-gray-300"
                      id={"guest-api-calls-#{api.id}"}
                    > · {ClientUsage.delimit(api_calls(api, @apis, @use))} calls in 7 days</span>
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

  attr :use, :map, required: true
  attr :plan, :any, required: true
  attr :usage, :any, required: true

  defp refusal_list(assigns) do
    ~H"""
    <p
      :if={@use.refusals == [] and @use.unknown == []}
      class="alternera-page-note"
      id="guest-refused-none"
    >
      Nothing was refused.
    </p>
    <ul
      :if={@use.refusals != [] or @use.unknown != []}
      class="alternera-home-log alternera-home-refused"
    >
      <li :for={refusal <- @use.refusals} id={"guest-refused-#{refusal.reason}"}>
        <b class="alternera-home-refused-n">{ClientUsage.delimit(refusal.refused)}</b>
        <div>
          {reason_words(refusal.reason, @plan)}
          <small>{example_words(refusal, @usage)}</small>
        </div>
        <.link
          :if={refusal.reason in [:rate_limited, :quota_exceeded]}
          navigate="/guest/requests/new"
          class="alternera-btn alternera-btn-secondary alternera-btn-xs"
        >
          Ask for a higher limit
        </.link>
      </li>
      <li
        :for={{unknown, i} <- Enum.with_index(@use.unknown)}
        id={"guest-refused-unknown-#{i}"}
        data-key-hint={unknown.key_hint}
      >
        <b class="alternera-home-refused-n">{ClientUsage.delimit(unknown.refused)}</b>
        <div>
          A key that is not known
          <small>
            Starts with <code>{unknown.key_hint}…</code>, removed on {HomeLive.day(unknown.removed_at)}.
            Something still sends it, from {from_words(unknown.address)}; last at {at_words(
              unknown.last_at
            )}.
          </small>
        </div>
      </li>
    </ul>
    """
  end

  attr :days, :list, required: true

  # The calls a day as bars, the tallest the full height; a day without a
  # call keeps a sliver so the 30 days stay countable.
  defp call_days(assigns) do
    assigns =
      assign(assigns,
        top: assigns.days |> Enum.map(&elem(&1, 1)) |> Enum.max(fn -> 0 end),
        total: assigns.days |> Enum.map(&elem(&1, 1)) |> Enum.sum()
      )

    ~H"""
    <div :if={@total > 0} id="guest-usage-days">
      <div
        class="alternera-home-days"
        role="img"
        aria-label={"Calls a day over 30 days, most on one day #{ClientUsage.delimit(@top)}"}
      >
        <i
          :for={{day, calls} <- @days}
          aria-hidden="true"
          style={"height: #{max(round(calls * 100 / max(@top, 1)), 3)}%"}
          title={"#{Calendar.strftime(day, "%-d %b")}: #{ClientUsage.delimit(calls)} calls"}
        ></i>
      </div>
      <p class="alternera-page-note">
        Calls a day, 30 days · {ClientUsage.delimit(@total)} in all
      </p>
    </div>
    <p :if={@total == 0} class="alternera-page-note" id="guest-usage-days-none">
      No calls in 30 days.
    </p>
    """
  end

  defp from_words(""), do: "an address not known"
  defp from_words(address), do: address

  defp used_percent(%{used: used, left: left}) when used + left > 0,
    do: min(round(used * 100 / (used + left)), 100)

  defp used_percent(_bucket), do: 0

  # Calls a minute the plan allows, or nil when it has no rate.
  defp per_minute(%{rate_requests: requests, rate_per_seconds: seconds})
       when is_integer(requests) and is_integer(seconds) and seconds > 0,
       do: div(requests * 60, seconds)

  defp per_minute(_plan), do: nil

  defp busiest_words(%{calls: calls}, plan) do
    case per_minute(plan) do
      nil ->
        "The busiest minute today had #{ClientUsage.delimit(calls)} calls."

      allowed ->
        "The busiest minute today had #{ClientUsage.delimit(calls)} of the #{ClientUsage.delimit(allowed)} allowed."
    end
  end

  defp reason_words(:rate_limited, plan) do
    case per_minute(plan) do
      nil -> "Too many calls in a minute"
      allowed -> "More than #{ClientUsage.delimit(allowed)} calls in a minute"
    end
  end

  defp reason_words(:quota_exceeded, %{quota_requests: n} = plan) when is_integer(n),
    do:
      "More than #{ClientUsage.delimit(n)} calls #{if plan.quota_period == :month, do: "in a month", else: "in a day"}"

  defp reason_words(:quota_exceeded, _plan), do: "More calls than its plan allows"
  defp reason_words(:key_ended, _plan), do: "A key that was turned off or had ended"
  defp reason_words(:site_not_allowed, _plan), do: "A site it may not call"

  defp example_words(refusal, usage) do
    where =
      case usage do
        {:ok, _usage, names} when refusal.reason == :site_not_allowed ->
          " at #{ClientUsage.bucket_label(refusal.example_bucket, names)}"

        _ ->
          ""
      end

    from = if refusal.example_address, do: " from #{refusal.example_address}", else: ""

    after_words =
      if refusal.reason in [:rate_limited, :quota_exceeded],
        do: " The calls were answered 429 and can be sent again.",
        else: ""

    "The last was at #{at_words(refusal.example_at)}#{where}#{from}.#{after_words}"
  end

  # The calls in 7 days at the API's site, when no other API listed shares
  # the site: the count is a site's, not an API's.
  defp api_calls(%{reverse_site_id: site_id}, apis, {:ok, %{sites: sites}})
       when is_binary(site_id) do
    if Enum.count(apis, &(&1.reverse_site_id == site_id)) == 1,
      do: Map.get(sites, "site:" <> site_id, 0)
  end

  defp api_calls(_api, _apis, _use), do: nil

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
  defp who(%{email: email} = user, _me) when not is_nil(email), do: MemberName.shown(user)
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

  defp last_call(nil), do: "Not in 31 days"
  defp last_call(:error), do: "Could not be read right now"
  defp last_call(%DateTime{} = at), do: Calendar.strftime(at, "%-d %b %H:%M UTC")

  @doc false
  def api_name(api),
    do: if(api.active_version, do: "#{api.name} #{api.active_version}", else: api.name)
end
