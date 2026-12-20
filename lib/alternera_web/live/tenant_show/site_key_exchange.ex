defmodule AlterneraWeb.TenantShow.SiteKeyExchange do
  @moduledoc """
  A reverse site's own client key exchange setting as the pages show it:
  the site editor's choice and its "What applies" list (the Workbench and
  the Reverse sites tab's modal), the Sites list's column and the Key
  exchange page's list of sites with a setting of their own.

  What a mode does is `Alternera.SSL.KeyExchangePolicy`'s; this module only
  names and colours it. A host exception wins over the site, and the site
  over the tenant (`KeyExchangePolicy.site_mode_for/3`).
  """

  use AlterneraWeb, :html

  alias Alternera.Landscape.KeyExchangeInventory
  alias Alternera.SSL.KeyExchangePolicy
  alias AlterneraWeb.TenantShow.ReverseSiteForm

  @summary_days 7

  @doc "The site's choices, as `{value, label, description}`."
  @spec options() :: [{String.t(), String.t(), String.t()}]
  def options do
    [
      {"tenant", "Tenant setting", "Follow the tenant's Key exchange page, and change with it."},
      {"prefer", "Prefer post-quantum",
       "Accept the hybrid from clients that offer it; classical clients keep working."},
      {"require", "Require post-quantum",
       "Refuse a client whose hello has no hybrid group, or that cannot do TLS 1.3. Older clients break."}
    ]
  end

  @doc "The tenant's client setting in words, for the Tenant setting choice."
  @spec tenant_label(map() | nil) :: String.t()
  def tenant_label(settings) do
    case KeyExchangePolicy.mode_for(settings, :client, nil) do
      :require -> "Require post-quantum"
      :report -> "Require post-quantum, report only"
      _prefer -> "Prefer post-quantum"
    end
  end

  @doc "A mode's short name, for a pill."
  @spec mode_label(KeyExchangePolicy.mode()) :: String.t()
  def mode_label(:prefer), do: "Prefer"
  def mode_label(:report), do: "Require, report only"
  def mode_label(:require), do: "Require, enforced"
  def mode_label(:classical_only), do: "Classical only"

  @doc "A mode's pill colour: sky enforced, amber report only, orange classical only, gray Prefer."
  @spec mode_color(KeyExchangePolicy.mode()) :: String.t()
  def mode_color(:require), do: "sky"
  def mode_color(:report), do: "amber"
  def mode_color(:classical_only), do: "orange"
  def mode_color(:prefer), do: "gray"

  @doc """
  A site's own mode for the Sites list and the Key exchange page, or nil
  when it follows the tenant.
  """
  @spec own_mode(map()) :: KeyExchangePolicy.mode() | nil
  def own_mode(site) do
    case KeyExchangePolicy.site_setting(site) do
      {:prefer, _report_only} -> :prefer
      {:require, true} -> :report
      {:require, false} -> :require
      nil -> nil
    end
  end

  @doc """
  The site as a form describes it (`key_exchange_client`,
  `key_exchange_client_report_only`), for `applies/3`.
  """
  @spec form_site(map()) :: map()
  def form_site(form) do
    %{
      key_exchange_client:
        case form["key_exchange_client"] do
          "prefer" -> :prefer
          "require" -> :require
          _tenant -> nil
        end,
      key_exchange_client_report_only: form["key_exchange_client_report_only"] != "false"
    }
  end

  @doc """
  What applies to each of a site's hostnames: `{host, mode, source}`, the
  source `{:exception, pattern}`, `:site` or `:tenant`. A wildcard
  hostname is followed by the client exceptions for names below it, which
  win over the site there.
  """
  @spec applies(map() | nil, map(), [String.t()]) ::
          [{String.t(), KeyExchangePolicy.mode(), {:exception, String.t()} | :site | :tenant}]
  def applies(settings, site, hostnames) do
    exceptions =
      if is_map(settings), do: Map.get(settings, :key_exchange_exceptions, []), else: []

    Enum.map(hostnames, fn host ->
      source =
        case KeyExchangePolicy.exception_for(exceptions, :client, host) do
          %{"pattern" => pattern} -> {:exception, pattern}
          nil -> if KeyExchangePolicy.site_setting(site), do: :site, else: :tenant
        end

      [{host, KeyExchangePolicy.site_mode_for(settings, site, host), source}] ++
        exceptions_below(exceptions, host, hostnames)
    end)
    |> Enum.concat()
  end

  # The client exceptions whose pattern sits below a wildcard hostname
  # (`legacy.example.com` or `*.old.example.com` under `*.example.com`),
  # leaving out one the site lists as a hostname of its own.
  defp exceptions_below(exceptions, "*." <> _ = wildcard, hostnames) do
    suffix = wildcard |> String.downcase() |> String.trim_leading("*")
    own = MapSet.new(hostnames, &String.downcase/1)

    exceptions
    |> Enum.filter(fn exception ->
      pattern = exception["pattern"]

      exception["direction"] == "client" and is_binary(pattern) and
        String.ends_with?(String.downcase(pattern), suffix) and
        String.downcase(pattern) != String.downcase(wildcard) and
        not MapSet.member?(own, String.downcase(pattern))
    end)
    |> Enum.sort_by(& &1["pattern"])
    |> Enum.map(fn %{"pattern" => pattern} = exception ->
      {pattern, KeyExchangePolicy.exception_setting_mode(exception), {:exception, pattern}}
    end)
  end

  defp exceptions_below(_exceptions, _host, _hostnames), do: []

  @doc """
  The site's TLS client connections over the last #{@summary_days} days
  (`KeyExchangeInventory.site_summary/4`), or nil for a new site, a site
  with no hostnames or a failed read (logged there).
  """
  @spec summary(String.t(), map() | nil) :: map() | nil
  def summary(_tenant_id, nil), do: nil

  def summary(tenant_id, site) do
    hostnames = Enum.map(site.hostnames || [], &hostname/1)
    to = DateTime.utc_now()

    with [_ | _] <- hostnames,
         {:ok, summary} <-
           KeyExchangeInventory.site_summary(
             tenant_id,
             hostnames,
             DateTime.add(to, -@summary_days, :day),
             to
           ) do
      Map.put(summary, :days, @summary_days)
    else
      _ -> nil
    end
  end

  defp hostname(%{hostname: hostname}), do: hostname
  defp hostname(hostname) when is_binary(hostname), do: hostname

  @doc "The share of `part` in `total` as a whole percent, floored, so 99.6% is not 100%."
  @spec percent(non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  def percent(_part, 0), do: 0
  def percent(part, total), do: div(part * 100, total)

  attr :form, :map, required: true, doc: "the site form, as `ReverseSiteForm` keeps it"
  attr :settings, :map, default: nil, doc: "the tenant's cached settings"
  attr :summary, :map, default: nil, doc: "`summary/2`, nil to show none"
  attr :prefix, :string, required: true, doc: "the DOM id prefix"

  @doc """
  The site form's Client key exchange choice, the "What applies" list for
  its hostnames and the last days' summary. A plain-HTTP site has no
  handshake: the choice shows disabled, and its value rides in hidden
  fields so a save keeps it.
  """
  def site_field(assigns) do
    form = assigns.form
    tls? = form["server_certificate_id"] not in [nil, ""]
    site = form_site(form)

    assigns =
      assign(assigns,
        tls?: tls?,
        choice: form["key_exchange_client"] || "tenant",
        report_only: form["key_exchange_client_report_only"] != "false",
        tenant_label: tenant_label(assigns.settings),
        applies:
          if(tls?,
            do:
              applies(
                assigns.settings,
                site,
                ReverseSiteForm.parse_hostnames(form["hostnames"])
              ),
            else: []
          ),
        summary: assigns.summary
      )

    ~H"""
    <fieldset
      id={@prefix <> "key-exchange"}
      class={["space-y-1", not @tls? && "opacity-60"]}
      disabled={not @tls?}
    >
      <legend class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
        Client key exchange <.help_link topic={:key_exchange} />
      </legend>
      <label
        :for={{value, label, description} <- options()}
        class="flex gap-2.5 py-1"
      >
        <input
          type="radio"
          id={@prefix <> "key-exchange-" <> value}
          name="site_form[key_exchange_client]"
          value={value}
          checked={@choice == value}
          class="alternera-radio mt-0.5"
        />
        <span class="text-sm">
          <span class="font-medium text-gray-900 dark:text-white">{label}</span>
          <span :if={value == "tenant"} class="text-gray-500 dark:text-gray-300">
            ({@tenant_label})
          </span>
          <span :if={@tls?} class="block text-xs text-gray-500 dark:text-gray-300">
            {description}
          </span>
        </span>
      </label>
      <div :if={@choice == "require"} class="ml-6">
        <input type="hidden" name="site_form[key_exchange_client_report_only]" value="false" />
        <.alternera_checkbox
          id={@prefix <> "key-exchange-report-only"}
          label="Report only: mark, do not refuse"
          name="site_form[key_exchange_client_report_only]"
          checked={@report_only}
        />
      </div>
      <p :if={not @tls?} class="text-xs text-gray-500 dark:text-gray-300">
        Needs a server certificate: plain HTTP has no key exchange.
      </p>

      <div
        :if={@applies != []}
        id={@prefix <> "key-exchange-applies"}
        class="mt-3 rounded-md border border-gray-200 dark:border-gray-700 px-3 py-2"
      >
        <p class="text-xs font-medium text-gray-700 dark:text-gray-300 mb-1">What applies</p>
        <table class="alternera-table alternera-table-plain text-xs w-auto min-w-0">
          <tbody>
            <tr :for={{host, mode, source} <- @applies}>
              <td class="font-mono whitespace-nowrap">{host}</td>
              <td class="whitespace-nowrap">
                <.alternera_badge color={mode_color(mode)}>
                  {mode_label(mode)}
                </.alternera_badge>
              </td>
              <td class="text-gray-500 dark:text-gray-300">
                <%= case source do %>
                  <% {:exception, pattern} -> %>
                    host exception <span class="font-mono">{pattern}</span>, which wins over the site
                  <% :site -> %>
                    this site
                  <% :tenant -> %>
                    the tenant's setting
                <% end %>
              </td>
            </tr>
          </tbody>
        </table>
      </div>

      <p
        :if={(@tls? and @summary) && @summary.connections > 0}
        id={@prefix <> "key-exchange-summary"}
        class="text-xs text-gray-500 dark:text-gray-300 mt-1"
      >
        Last {@summary.days} days: {@summary.connections} client connections, {percent(
          @summary.post_quantum,
          @summary.connections
        )}% post-quantum.
        <span :if={@summary.would_refuse > 0} class="font-medium text-gray-700 dark:text-gray-200">
          {@summary.would_refuse} would be refused, from {@summary.refused_clients} {if(
            @summary.refused_clients == 1,
            do: "client",
            else: "clients"
          )}.
        </span>
      </p>
    </fieldset>
    <%!-- A disabled fieldset posts nothing: keep the stored choice. --%>
    <input
      :if={not @tls?}
      type="hidden"
      name="site_form[key_exchange_client]"
      value={@choice}
    />
    <input
      :if={not @tls?}
      type="hidden"
      name="site_form[key_exchange_client_report_only]"
      value={to_string(@report_only)}
    />
    """
  end
end
