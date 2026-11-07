defmodule AlterneraProxyWeb.Components.BlockedAddressNote do
  @moduledoc """
  The fix-it note under an exchange or a connection the SSRF guard
  (`AlterneraProxy.SsrfProtection`) refused: an exchange recorded with
  `termination_reason: :refused_address`, and an inbound connection closed
  with `close_reason: "ssrf_blocked"`. The wording lives here only, and has
  to agree with `docs/user/blocked-upstream-addresses.md`.

  It names the host that would need allowing and speaks to two readers. The
  installation's operator (`operator?/1`) sees the current allowlist and how
  to add the host; everyone else is told that whoever runs the installation
  has to allow it, and sees neither.

  Whether the host is already allowed is read from the effective list
  (`SsrfProtection.allowlist/0`: the configured hosts plus, while the
  `:multi_user` gate counts it, the list saved on Admin → Allowed addresses). How to
  add it depends on that gate (`SsrfAllowlist.saved_counts?/0`):

    * counted: the first fix is the **Allowed upstream addresses** card on
      Admin → Allowed addresses, linked, which applies at once; the
      `SSRF_CONNECT_ALLOWLIST` line follows as the alternative that needs
      a restart;
    * not counted: the `SSRF_CONNECT_ALLOWLIST` line and a restart only.

  The line is built from the configured list (`SsrfAllowlist.configured/0`),
  never the effective one: it replaces the variable, and putting the saved
  hosts into it would copy them into the environment.

  A host that is a link-local or cloud metadata IP literal
  (`SsrfAllowlist.never_allowed?/1`) gets a note saying it is never allowed,
  for every reader, without the allowlist, the card or the line: the card
  refuses such an entry, and the forward door dials an allowlisted host
  without checking its address, so the line would open the metadata service.

  The note renders inside LiveView stream rows (the monitor's and Search's
  expanded rows), so its icon is a literal span rather than `<.icon>`
  (CLAUDE.md's stream carve-out) and the callout's own icon is off.
  """
  use Phoenix.Component

  import AlterneraProxyWeb.Components.Callout, only: [callout: 1]

  require Logger

  alias AlterneraProxy.Proxy.ReverseSite
  alias AlterneraProxy.SsrfAllowlist
  alias AlterneraProxy.SsrfProtection
  alias AlterneraProxyWeb.UserDocs.Help

  @env_var "SSRF_CONNECT_ALLOWLIST"

  # ── predicates and host derivation ────────────────────────────────────

  @doc """
  Whether an exchange ended as an address refusal. Reads come with atoms,
  the JSON side of a flat map may carry strings, and an explicit `select`
  leaves the field not loaded.
  """
  @spec refused_address?(map()) :: boolean()
  def refused_address?(exchange) when is_map(exchange) do
    case Map.get(exchange, :termination_reason) do
      :refused_address -> true
      "refused_address" -> true
      _ -> false
    end
  end

  @doc "Whether an inbound connection was closed by the SSRF guard."
  @spec connection_blocked?(map()) :: boolean()
  def connection_blocked?(conn) when is_map(conn),
    do: Map.get(conn, :close_reason) == "ssrf_blocked"

  @doc """
  Whether the viewer runs the installation: the `is_super_admin` flag
  alone, without a licensing check, as `AlterneraProxyWeb.Plugs.RequireOperator`
  reads it. Allowing a host means editing the proxy's environment and
  restarting it, or, while the `:multi_user` gate is on, the card on
  Admin → Allowed addresses; either is the operator's job on every tier.
  """
  @spec operator?(map() | nil) :: boolean()
  def operator?(%{is_super_admin: true}), do: true
  def operator?(_user), do: false

  @doc """
  The host the guard refused for an exchange, as the allowlist compares it:

    * the host of `forwarded_url`, when a pipeline sent the request
      elsewhere: that is the target that was dialed. `forwarded_host` is not
      read, because it is the Host header as forwarded, which a pipeline can
      change without changing the target;
    * for a reverse-site row, the site's upstream host, which
      `put_reverse_site_upstream/3` puts under `:reverse_site_upstream_host`
      when the details are read; nil when it was not read, because the
      URL's host is the name the client asked for, not the upstream;
    * otherwise the host of `url` (a CONNECT row's is `https://host:port`).
  """
  @spec exchange_host(map()) :: String.t() | nil
  def exchange_host(exchange) when is_map(exchange) do
    cond do
      host = forwarded_url_host(exchange) -> host
      reverse_site?(exchange) -> present(Map.get(exchange, :reverse_site_upstream_host))
      true -> url_host(Map.get(exchange, :url))
    end
  end

  @doc """
  Puts the reverse site's upstream host on an exchange the guard refused,
  for `exchange_host/1`. Called once where an expanded row's details are
  read, never per table row: nothing is read unless the exchange is an
  address refusal on a reverse site and no pipeline retargeted it. The read
  goes through Ash as the viewer under the tenant; a site the viewer may
  not read, or one deleted since, leaves the note without a host.

  The site is read as it is now: a site edited since the refusal names its
  new upstream.
  """
  @spec put_reverse_site_upstream(map(), map() | nil, String.t() | nil) :: map()
  def put_reverse_site_upstream(exchange, actor, tenant_id) when is_map(exchange) do
    site_id = Map.get(exchange, :reverse_site_id)

    if refused_address?(exchange) and is_binary(site_id) and is_nil(forwarded_url_host(exchange)) and
         is_binary(tenant_id) do
      case Ash.get(ReverseSite, site_id, actor: actor, tenant: tenant_id) do
        {:ok, site} ->
          Map.put(exchange, :reverse_site_upstream_host, site.upstream_host)

        {:error, error} ->
          Logger.warning(
            "[BlockedAddressNote] Could not read reverse site #{site_id} for exchange " <>
              "#{inspect(Map.get(exchange, :id))}: #{inspect(error)}"
          )

          exchange
      end
    else
      exchange
    end
  end

  defp reverse_site?(exchange), do: is_binary(Map.get(exchange, :reverse_site_id))

  defp forwarded_url_host(exchange), do: url_host(Map.get(exchange, :forwarded_url))

  defp url_host(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host} -> present(host)
    end
  end

  defp url_host(_), do: nil

  defp present(value) when is_binary(value) and value != "", do: value
  defp present(_), do: nil

  # ── components ────────────────────────────────────────────────────────

  @doc """
  The note for an exchange; renders nothing unless `refused_address?/1`.
  """
  attr :exchange, :map, required: true
  attr :operator, :boolean, default: false, doc: "`operator?/1` of the viewer"
  attr :id, :string, required: true

  def exchange_note(assigns) do
    assigns =
      assigns
      |> assign(:show, refused_address?(assigns.exchange))
      |> assign(:host, exchange_host(assigns.exchange))
      |> assign(:reverse_site, reverse_site?(assigns.exchange))

    ~H"""
    <.note
      :if={@show}
      id={@id}
      host={@host}
      operator={@operator}
      reverse_site={@reverse_site}
      subject="exchange"
    />
    """
  end

  @doc """
  The note for an inbound connection; renders nothing unless
  `connection_blocked?/1`. A row recorded before `target_host` was set on
  this close gets the note without a host.
  """
  attr :conn, :map, required: true
  attr :operator, :boolean, default: false, doc: "`operator?/1` of the viewer"
  attr :id, :string, required: true

  def connection_note(assigns) do
    assigns =
      assigns
      |> assign(:show, connection_blocked?(assigns.conn))
      |> assign(:host, present(Map.get(assigns.conn, :target_host)))

    ~H"""
    <.note
      :if={@show}
      id={@id}
      host={@host}
      operator={@operator}
      reverse_site={false}
      subject="connection"
    />
    """
  end

  attr :id, :string, required: true
  attr :host, :string, default: nil
  attr :operator, :boolean, default: false
  attr :reverse_site, :boolean, default: false
  attr :subject, :string, required: true

  defp note(assigns) do
    allowlist = SsrfProtection.allowlist() |> Enum.uniq()

    assigns =
      assigns
      |> assign(:allowlist, allowlist)
      |> assign(:allowed, assigns.host != nil and assigns.host in allowlist)
      |> assign(
        :never_allowed,
        assigns.host != nil and SsrfAllowlist.never_allowed?(assigns.host)
      )
      |> assign(:card, SsrfAllowlist.saved_counts?())
      |> assign(:env_line, env_line(SsrfAllowlist.configured(), assigns.host))
      |> assign(:docs_path, Help.path(:blocked_upstream_addresses))

    ~H"""
    <.callout kind={:warning} size={:sm} icon={nil} id={@id} class="mt-2">
      <:title>
        <%!-- A literal span rather than <.icon>: this renders inside a
              stream row, where a static class is shared across the diff. --%>
        <span class="hero-exclamation-triangle w-4 h-4 -mt-px mr-1 align-middle" />
        The proxy refused to connect to this address
      </:title>
      <div class="space-y-1.5">
        <p>
          <%= if @host do %>
            <code class="font-mono">{@host}</code>
            is, or resolves to, an address on the proxy's own host, a private network or another range the SSRF guard refuses, so the proxy did not connect to it.
          <% else %>
            The address this {@subject} was going to is on the proxy's own host, a private network or another range the SSRF guard refuses, so the proxy did not connect to it.
          <% end %>
        </p>
        <%= cond do %>
          <% @never_allowed -> %>
            <p id={"#{@id}-never"}>
              <code class="font-mono">{@host}</code>
              is a link-local or cloud metadata address. The proxy never connects to one, and no allowlist entry or setting changes that: send the request to another address.
            </p>
          <% not @operator -> %>
            <p id={"#{@id}-ask"}>
              <%= if @host do %>
                Whoever runs this installation has to allow <code class="font-mono">{@host}</code>
                before the proxy connects to it; ask them.
              <% else %>
                Whoever runs this installation has to allow the host before the proxy connects to it; ask them.
              <% end %>
            </p>
          <% @allowed and @reverse_site -> %>
            <p id={"#{@id}-allowed"}>
              <code class="font-mono">{@host}</code>
              is already on this installation's allowlist. A reverse site's allowed upstream is still refused when it resolves to a link-local or cloud metadata address, and allowing it cannot change that: point the site at another address. (If the host was added after this exchange, the refusal predates the change.)
            </p>
          <% @allowed -> %>
            <p id={"#{@id}-allowed"}>
              <code class="font-mono">{@host}</code>
              is on this installation's allowlist now, so the proxy connects to it; this refusal happened before it was added.
            </p>
          <% true -> %>
            <p id={"#{@id}-allowlist"}>
              The host has to be on this installation's allowlist. Current allowlist:
              <%= if @allowlist == [] do %>
                empty.
              <% else %>
                <code class="font-mono break-all">{Enum.join(@allowlist, ",")}</code>
              <% end %>
            </p>
            <p :if={@card} id={"#{@id}-card"}>
              <%= if @host do %>
                Add <code class="font-mono">{@host}</code> under
              <% else %>
                Add the host it was going to under
              <% end %>
              <.link
                navigate="/admin?admin_tab=allowed_addresses"
                id={"#{@id}-card-link"}
                class="font-medium text-blue-600 dark:text-blue-400 hover:underline"
              >
                Allowed addresses
              </.link>
              on Admin → Allowed addresses; it applies at once.
            </p>
            <%= if @env_line do %>
              <p>
                {if @card,
                  do: "Or set this in the proxy's environment and restart the proxy:",
                  else: "Set this in the proxy's environment and restart the proxy:"}
              </p>
              <code
                id={"#{@id}-env"}
                class="block font-mono break-all select-all rounded bg-gray-100 dark:bg-gray-800 px-2 py-1 text-gray-900 dark:text-gray-100"
              >
                {@env_line}
              </code>
            <% else %>
              <p>
                {if @card, do: "Or add", else: "Add"} the host it was going to, separated by a comma, to the
                <code class="font-mono">{env_var()}</code>
                environment variable and restart the proxy.
              </p>
            <% end %>
            <p :if={@reverse_site} class="text-gray-500 dark:text-gray-400">
              A reverse site's upstream at a link-local or cloud metadata address stays refused even when allowed.
            </p>
        <% end %>
        <p>
          <.link
            navigate={@docs_path}
            id={"#{@id}-docs"}
            class="font-medium text-blue-600 dark:text-blue-400 hover:underline"
          >
            Why the proxy refuses these addresses
          </.link>
        </p>
      </div>
    </.callout>
    """
  end

  @doc """
  The `SSRF_CONNECT_ALLOWLIST=…` line that adds `host` to `allowlist`, the
  configured list (`SsrfAllowlist.configured/0`); nil without a host.
  """
  @spec env_line([String.t()], String.t() | nil) :: String.t() | nil
  def env_line(_allowlist, nil), do: nil
  def env_line(allowlist, host), do: "#{@env_var}=" <> Enum.join(allowlist ++ [host], ",")

  defp env_var, do: @env_var
end
