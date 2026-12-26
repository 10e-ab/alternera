defmodule AlterneraWeb.SystemsLive.Components do
  @moduledoc """
  What the Systems list (`AlterneraWeb.SystemsLive`) and a system's page
  (`AlterneraWeb.SystemsLive.Show`) share: the traffic window and its
  picker, the system form's fields and their parsing, the labels and badge
  colours of a system's kind, lifecycle and criticality, the traffic
  figures, and who may write.

  The traffic is read asynchronously by both pages and held as
  `:loading`, `:failed` or `{:ok, rows}`. A failed read shows
  `traffic_error/1` and a dash in every figure: a page never shows zeros
  for traffic it could not read.
  """

  use AlterneraWeb, :html

  alias Alternera.Accounts.EffectiveRole
  alias Alternera.Accounts.TenantRole
  alias Alternera.Intakes.Links, as: IntakeLinks
  alias Alternera.Landscape.ExternalSystem
  alias Alternera.Partition.UUIDv7
  alias Alternera.Policies.SuperAdminCheck
  alias AlterneraWeb.ProxyMonitor.Shared.FormatHelpers
  alias AlterneraWeb.RequestLive.Components, as: RequestComponents

  @windows [{1, "24 hours"}, {7, "7 days"}, {30, "30 days"}]
  @default_days 30

  @kind_labels %{
    saas: "SaaS",
    erp: "ERP",
    database: "Database",
    partner_api: "Partner API",
    internal_service: "Internal service",
    other: "Other"
  }

  @protocol_labels %{
    http1: "HTTP/1.1",
    http2: "HTTP/2",
    websocket: "WebSocket",
    passthrough: "Passthrough",
    tls: "TLS"
  }

  @doc """
  A host name in `<code>`, with a break allowed after each dot, so a long
  host in a narrow card wraps between its labels (`itab--partial.` /
  `sandbox.lightning.` / `force.com`) before CSS breaks it inside one.
  """
  attr :host, :string, required: true

  def host_code(assigns) do
    assigns = assign(assigns, :parts, String.split(assigns.host, "."))

    # phx-no-format: any whitespace the formatter put between the parts
    # would show as a space inside the host.
    ~H"""
    <code phx-no-format><%= for {part, index} <- Enum.with_index(@parts) do %>{if index > 0, do: "."}<wbr :if={index > 0} />{part}<% end %></code>
    """
  end

  @doc "The traffic windows offered, `{days, label}`."
  def windows, do: @windows

  @doc "The window in days `params[\"days\"]` names, 30 when it names none of `windows/0`."
  @spec parse_days(map()) :: pos_integer()
  def parse_days(params) do
    case Integer.parse(to_string(params["days"] || "")) do
      {days, ""} -> if List.keymember?(@windows, days, 0), do: days, else: @default_days
      _other -> @default_days
    end
  end

  @doc "The default window in days."
  def default_days, do: @default_days

  @doc """
  `{from, to}` for the last `days` days. `to` is `UUIDv7.now/0`, not
  `DateTime.utc_now/0`, so the newest rows' ids fall inside it.
  """
  @spec window(pos_integer()) :: {DateTime.t(), DateTime.t()}
  def window(days) do
    to = UUIDv7.now()
    {DateTime.add(to, -days * 86_400, :second), to}
  end

  @doc """
  Whether `user` may write the tenant's systems: a super admin or the
  tenant's administrator (the resources' policies decide in the end).
  """
  @spec can_admin?(map() | nil, String.t() | nil, list() | nil) :: boolean()
  def can_admin?(nil, _tenant_id, _memberships), do: false
  def can_admin?(_user, nil, _memberships), do: false

  def can_admin?(user, tenant_id, memberships),
    do: SuperAdminCheck.user?(user) or TenantRole.tenant_admin?(user, tenant_id, memberships)

  @doc """
  Whether `user` may write the tenant's systems, requests and work: a super
  admin, the tenant's administrator or a developer (the resources' policies
  decide in the end). People, their logins and what only an administrator
  deletes stay with `can_admin?/3`.
  """
  @spec can_build?(map() | nil, String.t() | nil, list() | nil) :: boolean()
  def can_build?(nil, _tenant_id, _memberships), do: false
  def can_build?(_user, nil, _memberships), do: false

  def can_build?(user, tenant_id, memberships) do
    # A failed read is logged by EffectiveRole and answers no.
    case EffectiveRole.fetch(user, tenant_id, memberships) do
      {:ok, role} -> role in [:super_admin, :tenant_admin, :developer]
      {:error, _error} -> false
    end
  end

  @doc "A path with the tenant query (and `params`) kept."
  def href(tenant_query, base, params \\ %{}) do
    query = Map.merge(tenant_query, params)
    # A flow's path can come with a query of its own.
    joint = if String.contains?(base, "?"), do: "&", else: "?"
    if query == %{}, do: base, else: base <> joint <> URI.encode_query(query)
  end

  # ── labels and colours ──────────────────────────────────────────────

  def kind_label(kind), do: Map.get(@kind_labels, kind, humanize(kind))
  def lifecycle_label(:retiring), do: "Being replaced"
  def lifecycle_label(lifecycle), do: humanize(lifecycle)
  def criticality_label(:medium), do: "Normal"
  def criticality_label(criticality), do: humanize(criticality)

  @doc "A count as a person reads it on a card: 940, 8.6k, 41k, 1.2M."
  def compact(nil), do: "-"
  def compact(value) when value < 1000, do: to_string(value)

  def compact(value) when value < 10_000,
    do: "#{:erlang.float_to_binary(value / 1000, decimals: 1) |> String.trim_trailing(".0")}k"

  def compact(value) when value < 1_000_000, do: "#{round(value / 1000)}k"

  def compact(value),
    do:
      "#{:erlang.float_to_binary(value / 1_000_000, decimals: 1) |> String.trim_trailing(".0")}M"

  @doc "A failure rate as a percentage with one decimal, or a dash."
  def percent(nil), do: "-"
  def percent(rate) when rate == 0, do: "0%"
  def percent(rate) when rate < 0.001, do: "<0.1%"

  def percent(rate),
    do: "#{:erlang.float_to_binary(rate * 100, decimals: 1) |> String.trim_trailing(".0")}%"

  @doc "Milliseconds as a person reads them: 180 ms, 4.2 s."
  def duration_ms(nil), do: "-"
  def duration_ms(ms) when ms < 1000, do: "#{round(ms)} ms"
  def duration_ms(ms), do: "#{:erlang.float_to_binary(ms / 1000, decimals: 1)} s"

  @doc "The two letters on a system's square: its initials, or the first two letters."
  def badge(name) do
    words = String.split(name || "", ~r/[\s_-]+/, trim: true)

    case words do
      [one] -> one |> String.slice(0, 2) |> String.upcase()
      [a, b | _] -> String.upcase(String.first(a) <> String.first(b))
      [] -> "?"
    end
  end

  @doc "How long ago a moment was, in words: just now, 2 minutes ago, 3 days ago."
  def ago(nil), do: "never"

  def ago(%NaiveDateTime{} = at), do: ago(DateTime.from_naive!(at, "Etc/UTC"))

  def ago(%DateTime{} = at) do
    seconds = DateTime.diff(DateTime.utc_now(), at)

    cond do
      seconds < 60 -> "just now"
      seconds < 3600 -> plural(div(seconds, 60), "minute") <> " ago"
      seconds < 86_400 -> plural(div(seconds, 3600), "hour") <> " ago"
      true -> plural(div(seconds, 86_400), "day") <> " ago"
    end
  end

  defp plural(1, noun), do: "1 #{noun}"
  defp plural(n, noun), do: "#{n} #{noun}s"

  def lifecycle_color(:planned), do: "indigo"
  def lifecycle_color(:active), do: "sky"
  def lifecycle_color(:retiring), do: "amber"
  def lifecycle_color(_retired), do: "gray"

  def criticality_color(:critical), do: "fuchsia"
  def criticality_color(:high), do: "orange"
  def criticality_color(:medium), do: "blue"
  def criticality_color(_low), do: "gray"

  def protocols_text([]), do: "—"
  def protocols_text(protocols), do: Enum.map_join(protocols, ", ", &protocol_label/1)

  def protocol_label(protocol), do: Map.get(@protocol_labels, protocol, to_string(protocol))

  def ports_text([]), do: "—"
  def ports_text(ports), do: Enum.join(ports, ", ")

  def bytes(value), do: FormatHelpers.format_bytes(value, "—")
  def count(value) when is_integer(value), do: FormatHelpers.format_number(value)
  def count(_value), do: "—"

  defp humanize(nil), do: ""

  defp humanize(value),
    do: value |> to_string() |> String.replace("_", " ") |> String.capitalize()

  # ── the system form ─────────────────────────────────────────────────

  @doc "The form of a new system, with `hosts` as its endpoints."
  def new_system_form(hosts \\ []) do
    to_form(
      %{
        "name" => "",
        "key" => "",
        "kind" => "other",
        "lifecycle" => "active",
        "criticality" => "medium",
        "description" => "",
        "endpoints" => Enum.join(hosts, "\n")
      },
      as: :system
    )
  end

  @doc "The form of `system`'s fields, for an edit."
  def edit_system_form(%ExternalSystem{} = system) do
    to_form(
      %{
        "name" => system.name,
        "key" => system.key,
        "kind" => to_string(system.kind),
        "lifecycle" => to_string(system.lifecycle),
        "criticality" => to_string(system.criticality),
        "description" => system.description || ""
      },
      as: :system
    )
  end

  @doc """
  The attributes a create or an update takes from the form's params: an
  unknown kind, lifecycle or criticality is left out (and so refused or
  defaulted by the resource), an empty description is none.
  """
  @spec system_attrs(map()) :: map()
  def system_attrs(params) do
    %{
      name: String.trim(params["name"] || ""),
      key: String.trim(params["key"] || ""),
      description: blank_to_nil(String.trim(params["description"] || ""))
    }
    |> put_choice(:kind, params["kind"], ExternalSystem.kinds())
    |> put_choice(:lifecycle, params["lifecycle"], ExternalSystem.lifecycles())
    |> put_choice(:criticality, params["criticality"], ExternalSystem.criticalities())
  end

  @doc "The endpoints of the form's text, one per non-empty line, for every environment."
  @spec endpoint_lines(String.t() | nil) :: [map()]
  def endpoint_lines(text) do
    (text || "")
    |> String.split(["\r\n", "\n"])
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.map(&%{host_pattern: &1})
  end

  defp put_choice(attrs, key, value, allowed) do
    case Enum.find(allowed, &(Atom.to_string(&1) == value)) do
      nil -> attrs
      atom -> Map.put(attrs, key, atom)
    end
  end

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  def kind_options, do: Enum.map(ExternalSystem.kinds(), &{kind_label(&1), Atom.to_string(&1)})

  def lifecycle_options,
    do: Enum.map(ExternalSystem.lifecycles(), &{lifecycle_label(&1), Atom.to_string(&1)})

  def criticality_options,
    do: Enum.map(ExternalSystem.criticalities(), &{criticality_label(&1), Atom.to_string(&1)})

  @doc """
  The system form's fields: name, key, kind, lifecycle, criticality and
  description, plus the endpoints when `endpoints` (a new system).
  """
  attr :form, Phoenix.HTML.Form, required: true
  attr :id, :string, required: true
  attr :endpoints, :boolean, default: false

  def system_fields(assigns) do
    ~H"""
    <div class="grid grid-cols-1 sm:grid-cols-2 gap-4">
      <.input
        field={@form[:name]}
        id={"#{@id}-name"}
        label="Name"
        type="text"
        maxlength="120"
        placeholder="Billing"
        required
        phx-debounce="200"
      />
      <.input
        field={@form[:key]}
        id={"#{@id}-key"}
        label="Key"
        type="text"
        maxlength="64"
        class="mt-2 block w-full font-mono"
        placeholder="billing"
        required
        phx-debounce="200"
      />
    </div>
    <p class="mt-1 text-xs text-gray-500 dark:text-gray-300">
      The key is the system's short name in the tenant: lower-case letters, digits, - and _.
      An export, an import and the assistant name the system by it.
    </p>
    <div class="grid grid-cols-1 sm:grid-cols-3 gap-4 mt-4">
      <.input
        field={@form[:kind]}
        id={"#{@id}-kind"}
        label="Kind"
        type="select"
        options={kind_options()}
      />
      <.input
        field={@form[:lifecycle]}
        id={"#{@id}-lifecycle"}
        label="Lifecycle"
        type="select"
        options={lifecycle_options()}
      />
      <.input
        field={@form[:criticality]}
        id={"#{@id}-criticality"}
        label="Criticality"
        type="select"
        options={criticality_options()}
      />
    </div>
    <div class="mt-4">
      <.input
        field={@form[:description]}
        id={"#{@id}-description"}
        label="Description"
        type="textarea"
        rows="2"
        maxlength="2000"
        placeholder="What the system is, for people"
        phx-debounce="300"
      />
    </div>
    <div :if={@endpoints} class="mt-4">
      <.input
        field={@form[:endpoints]}
        id={"#{@id}-endpoints"}
        label="Endpoints"
        type="textarea"
        rows="4"
        class="mt-2 block w-full font-mono"
        placeholder="api.billing.example\n*.billing.example:8443"
        phx-debounce="300"
      />
      <p class="mt-1 text-xs text-gray-500 dark:text-gray-300">
        One per line, an exact host like api.example.com or *.example.com, with an optional
        :port. Each applies to every environment; a system's page sets one per environment.
      </p>
    </div>
    """
  end

  # ── pieces of both pages ────────────────────────────────────────────

  @doc "The window picker: a segmented control that sends `window` with `days`."
  attr :id, :string, required: true
  attr :days, :integer, required: true

  def window_picker(assigns) do
    assigns = assign(assigns, :windows, @windows)

    ~H"""
    <div id={@id} class="alternera-segmented" role="radiogroup" aria-label="Traffic window">
      <button
        :for={{days, label} <- @windows}
        type="button"
        role="radio"
        id={"#{@id}-#{days}"}
        aria-checked={to_string(@days == days)}
        phx-click="window"
        phx-value-days={days}
        class="alternera-segment px-3"
      >
        {label}
      </button>
    </div>
    """
  end

  @doc "The callout of a traffic read that failed."
  attr :id, :string, required: true
  attr :class, :any, default: nil

  def traffic_error(assigns) do
    ~H"""
    <.callout id={@id} kind={:error} class={@class}>
      <:title>The traffic could not be read</:title>
      The connection records of this window could not be read, so no traffic figures are shown.
      Reload the page to try again; the server log has the reason.
    </.callout>
    """
  end

  @doc "A muted line while the traffic is read."
  attr :id, :string, required: true

  def traffic_loading(assigns) do
    ~H"""
    <p id={@id} class="flex items-center gap-2 text-sm text-gray-500 dark:text-gray-300">
      <.icon name="hero-arrow-path" class="w-4 h-4 animate-spin" /> Reading the traffic…
    </p>
    """
  end

  @doc """
  A system's Requests tab (`system-page.html`): the requests that name it,
  with who asked, when, their state and what came of them (the objects
  linked to each, `Intakes.IntakeLink`, by the name kept on the link). The
  requests come with their `links` loaded.

  With a `title` the list is one card with that title and `sub` in its
  head, the empty note inside it, so the tab starts with a card.
  """
  attr :id, :string, required: true
  attr :requests, :list, required: true
  attr :tenant_id, :string, required: true
  attr :tenant_query, :map, required: true
  attr :empty, :string, required: true
  attr :title, :string, default: nil
  attr :sub, :string, default: nil

  def system_requests_table(assigns) do
    ~H"""
    <div :if={@title} class="alternera-card" style="overflow-x:auto">
      <AlterneraWeb.Components.RecordPage.card_head title={@title} sub={@sub} />
      <p :if={@requests == []} class="alternera-page-note p-4" id={"#{@id}-empty"}>{@empty}</p>
      <.requests_rows
        :if={@requests != []}
        id={@id}
        requests={@requests}
        tenant_id={@tenant_id}
        tenant_query={@tenant_query}
      />
    </div>
    <p :if={!@title and @requests == []} class="alternera-page-note" id={"#{@id}-empty"}>
      {@empty}
    </p>
    <div :if={!@title and @requests != []} class="alternera-card" style="overflow-x:auto">
      <.requests_rows
        id={@id}
        requests={@requests}
        tenant_id={@tenant_id}
        tenant_query={@tenant_query}
      />
    </div>
    """
  end

  attr :id, :string, required: true
  attr :requests, :list, required: true
  attr :tenant_id, :string, required: true
  attr :tenant_query, :map, required: true

  defp requests_rows(assigns) do
    ~H"""
    <table class="alternera-table" id={@id}>
      <thead>
        <tr>
          <th>Request</th><th>Asked by</th><th>When</th><th>State</th><th>Came of it</th>
        </tr>
      </thead>
      <tbody>
        <tr :for={request <- @requests} id={"#{@id}-#{request.id}"}>
          <td>
            <.link
              class="alternera-row-link"
              navigate={href(@tenant_query, "/requests/#{request.id}")}
            >
              {request.title}
            </.link>
          </td>
          <td>{RequestComponents.person_name(request.requester, "Unknown")}</td>
          <td>{RequestComponents.day(request.inserted_at)}</td>
          <td>
            <% {colour, words} = RequestComponents.status_pill(request.status) %>
            <span class={"alternera-pill alternera-pill-#{colour}"}>{words}</span>
          </td>
          <td data-role="came-of-it">
            <% links = came_of_it(request) %>
            <span :if={links == []}>-</span>
            <%= for {link, index} <- Enum.with_index(links) do %>
              {if index > 0, do: ", "}<.link
                class="alternera-row-link"
                navigate={IntakeLinks.href(link.kind, link.target_id, @tenant_id)}
              >{link.target_name || IntakeLinks.kind_label(link.kind)}</.link>
            <% end %>
          </td>
        </tr>
      </tbody>
    </table>
    """
  end

  # A system is not something that comes of a request; the others are.
  defp came_of_it(%{links: links}) when is_list(links),
    do: links |> Enum.reject(&(&1.kind == :intake)) |> Enum.sort_by(& &1.inserted_at, DateTime)

  defp came_of_it(_request), do: []

  @doc "The window's label for prose: `the last 30 days`."
  def window_text(1), do: "the last 24 hours"
  def window_text(days), do: "the last #{days} days"
end
