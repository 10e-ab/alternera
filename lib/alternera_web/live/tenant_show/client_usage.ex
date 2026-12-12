defmodule AlterneraWeb.TenantShow.ClientUsage do
  @moduledoc """
  What a client has used of its usage plan, on the tenant admin screens
  (spec 068 S6): the panel a client's usage shows in (the Clients
  tab's Plan usage modal and the Workbench editor's Usage section), the
  readable names of buckets and client references, and the reads and the reset
  behind them, over `Alternera.Proxy.ClientLimits`.

  Every read here goes to the database and asks every node, so the screens
  call them when a panel opens, never for each row of a list.

  Resetting a client is for tenant admins (and the licensed super admin),
  the rule the `reset_client_usage` MCP tool holds; the pages ask
  `can_reset?/2` both to offer the button and again when it is pressed.
  """

  use AlterneraWeb, :html

  require Logger
  require Ash.Query

  alias Alternera.Accounts.{Client, TenantRole, TrustedIssuer, UsagePlan}
  alias Alternera.Policies.SuperAdminCheck
  alias Alternera.Proxy.ClientLimits
  alias AlterneraWeb.TenantShow.{ClientForm, UsagePlansTab}

  @doc "A client's reference, as `${client.ref}` reads it."
  @spec user_key(String.t()) :: String.t()
  def user_key(client_id), do: "client:" <> client_id

  @doc "Whether `user` may reset a client's usage in `tenant_id`."
  @spec can_reset?(term(), String.t()) :: boolean()
  def can_reset?(user, tenant_id),
    do: SuperAdminCheck.user?(user) or TenantRole.tenant_admin?(user, tenant_id)

  @doc """
  The usage plan `plan_id` of `tenant_id` as `actor` may read it, or nil for
  none, one not found, or a failed read (logged).
  """
  @spec get_plan(String.t(), String.t() | nil, term()) :: struct() | nil
  def get_plan(_tenant_id, nil, _actor), do: nil

  def get_plan(tenant_id, plan_id, actor) do
    case Ash.get(UsagePlan, plan_id, actor: actor, tenant: tenant_id, error?: false) do
      {:ok, plan} ->
        plan

      {:error, error} ->
        Logger.error(
          "[ClientUsage] Could not read usage plan #{plan_id} of tenant #{tenant_id}: #{inspect(error)}"
        )

        nil
    end
  end

  @doc """
  `client_ref`'s usage of `plan` (`ClientLimits.client_usage/3`), or
  `{:error, message}` to show, logged.
  """
  @spec load(String.t(), String.t(), struct() | nil) :: {:ok, map()} | {:error, String.t()}
  def load(tenant_id, client_ref, plan) do
    case ClientLimits.client_usage(tenant_id, client_ref, plan) do
      {:ok, usage} ->
        {:ok, usage}

      {:error, error} ->
        Logger.error(
          "[ClientUsage] Could not read the usage of #{client_ref} in tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, "Could not read the usage right now"}
    end
  end

  @doc """
  Starts `client_ref` again (`ClientLimits.reset/2`): `:ok`, or
  `{:error, message}` to show, logged.
  """
  @spec reset(String.t(), String.t()) :: :ok | {:error, String.t()}
  def reset(tenant_id, client_ref) do
    case ClientLimits.reset(tenant_id, client_ref) do
      {:ok, _rows} ->
        Logger.info("[ClientUsage] Reset the usage of #{client_ref} in tenant #{tenant_id}")
        :ok

      {:error, error} ->
        Logger.error(
          "[ClientUsage] Could not reset the usage of #{client_ref} in tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, "Could not reset the usage"}
    end
  end

  @doc """
  The most active unmapped subjects of trusted issuer `issuer_id`
  (`ClientLimits.issuer_subjects/3`), or `{:error, message}`, logged.
  """
  @spec issuer_subjects(String.t(), String.t(), struct() | nil) ::
          {:ok, [map()]} | {:error, String.t()}
  def issuer_subjects(tenant_id, issuer_id, plan) do
    case ClientLimits.issuer_subjects(tenant_id, issuer_id, plan) do
      {:ok, rows} ->
        {:ok, rows}

      {:error, error} ->
        Logger.error(
          "[ClientUsage] Could not read the subjects of issuer #{issuer_id} in tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, "Could not read the subjects' usage right now"}
    end
  end

  @doc """
  The clients refused most at reverse site `site_id` in the last hour, each
  `%{client_ref, label, count}` with a readable label (`client_labels/3`).
  """
  @spec most_refused(String.t(), String.t(), term()) :: [map()]
  def most_refused(tenant_id, site_id, actor) do
    rows = ClientLimits.most_refused(tenant_id, site_id)
    labels = client_labels(tenant_id, Enum.map(rows, &elem(&1, 0)), actor)

    for {key, count} <- rows,
        do: %{client_ref: key, label: Map.get(labels, key, key), count: count}
  end

  @doc """
  Readable names of `keys`: a client's display name for `client:<id>`,
  the issuer's name and the subject for `subject:<issuer id>:<subject>`,
  the address for `address:<ip>`. A key whose client or issuer is not found
  keeps its id, marked as such.
  """
  @spec client_labels(String.t(), [String.t()], term()) :: %{String.t() => String.t()}
  def client_labels(_tenant_id, [], _actor), do: %{}

  def client_labels(tenant_id, keys, actor) do
    parsed = Map.new(keys, &{&1, parse_key(&1)})
    user_ids = for {_key, {:user, id}} <- parsed, uniq: true, do: id
    issuer_ids = for {_key, {:subject, id, _subject}} <- parsed, uniq: true, do: id
    users = names(Client, :display_name, user_ids, tenant_id, actor)
    issuers = names(TrustedIssuer, :name, issuer_ids, tenant_id, actor)

    Map.new(parsed, fn
      {key, {:user, id}} ->
        {key, Map.get(users, id, "Client #{id} (not found)")}

      {key, {:subject, id, subject}} ->
        {key, "#{Map.get(issuers, id, "Issuer #{id} (not found)")}: #{subject}"}

      {key, {:address, ip}} ->
        {key, "Address #{ip}"}

      {key, :unknown} ->
        {key, key}
    end)
  end

  defp parse_key("client:" <> id), do: {:user, id}

  defp parse_key("subject:" <> rest) do
    case String.split(rest, ":", parts: 2) do
      [issuer_id, subject] -> {:subject, issuer_id, subject}
      _ -> :unknown
    end
  end

  defp parse_key("address:" <> ip), do: {:address, ip}
  defp parse_key(_key), do: :unknown

  defp names(_resource, _field, [], _tenant_id, _actor), do: %{}

  defp names(resource, field, ids, tenant_id, actor) do
    valid = Enum.filter(ids, &match?({:ok, _}, Ecto.UUID.cast(&1)))

    resource
    |> Ash.Query.filter(id in ^valid)
    |> Ash.Query.select([:id, field])
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, records} ->
        Map.new(records, &{&1.id, Map.get(&1, field)})

      {:error, error} ->
        Logger.error(
          "[ClientUsage] Could not read the names of #{inspect(resource)} #{inspect(valid)}: #{inspect(error)}"
        )

        %{}
    end
  end

  @doc "The tenant's reverse sites' names by id, for `bucket_label/2`."
  @spec site_names(String.t(), term()) :: %{String.t() => String.t()}
  def site_names(tenant_id, actor),
    do: tenant_id |> ClientForm.load_reverse_sites(actor) |> Map.new(&{&1.id, &1.name})

  @doc ~S(Where a bucket counts: a site's name for "site:<id>", the forward proxy port for "forward".)
  @spec bucket_label(String.t(), map()) :: String.t()
  def bucket_label("forward", _site_names), do: "Forward proxy port"

  def bucket_label("site:" <> id, site_names),
    do: Map.get(site_names, id, "Site #{id} (deleted)")

  def bucket_label(bucket, _site_names), do: bucket

  @doc "A count with thousands separators."
  @spec delimit(term()) :: String.t()
  def delimit(n) when is_integer(n) do
    n
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end

  def delimit(other), do: to_string(other)

  # ---- The panel ---------------------------------------------------------------

  attr :id, :string, required: true
  attr :plan, :any, required: true, doc: "the client's `UsagePlan`, or nil"
  attr :usage, :any, required: true, doc: "`{:ok, usage}`, `{:error, message}` or nil (not read)"
  attr :site_names, :map, required: true
  attr :client_ref, :string, required: true
  attr :can_reset, :boolean, required: true
  attr :reset_event, :string, required: true

  attr :refresh_event, :string,
    default: nil,
    doc: "the event that reads the usage again; nil for no Refresh (the page has its own)"

  attr :target, :any, default: nil
  attr :confirm, :string, required: true, doc: "the Reset button's confirm question"

  @doc """
  One client's plan, what it used and has left of the quota's current window
  per site, its refusals today, Refresh and Reset. The usage is read when
  the panel opens; Refresh (`refresh_event`) reads it again, as traffic
  goes on meanwhile.
  """
  def usage_panel(assigns) do
    ~H"""
    <div id={@id} class="space-y-3">
      <%= if @plan == nil do %>
        <p id={@id <> "-no-plan"} class="text-sm text-gray-500 dark:text-gray-300">
          The usage plan is not found; it may have been deleted.
        </p>
      <% else %>
        <.alternera_detail_list layout="rows">
          <:item label="Plan">
            <span id={@id <> "-plan"} class="font-medium">{@plan.name}</span>
            <span class="text-gray-500 dark:text-gray-300">
              · {UsagePlansTab.limits_text(@plan)}
            </span>
          </:item>
          <:item :if={match?({:ok, _}, @usage)} label="Refusals today">
            <span id={@id <> "-refusals"}>{delimit(elem(@usage, 1).refusals_today)}</span>
          </:item>
        </.alternera_detail_list>

        <%= case @usage do %>
          <% {:error, message} -> %>
            <.callout id={@id <> "-error"} kind={:error} size={:sm}>{message}</.callout>
          <% {:ok, %{buckets: buckets}} -> %>
            <p
              :if={UsagePlansTab.quota_text(@plan) == nil}
              id={@id <> "-no-quota"}
              class="text-sm text-gray-500 dark:text-gray-300"
            >
              The plan has no quota, only a rate; nothing is counted per window.
            </p>
            <p
              :if={UsagePlansTab.quota_text(@plan) != nil and buckets == []}
              id={@id <> "-unused"}
              class="text-sm text-gray-500 dark:text-gray-300"
            >
              Nothing used of this {@plan.quota_period}'s quota yet.
            </p>
            <table
              :if={buckets != []}
              id={@id <> "-buckets"}
              class="alternera-table alternera-table-compact text-sm"
            >
              <thead>
                <tr>
                  <th>Where</th>
                  <th class="text-right">Used</th>
                  <th class="text-right">Left</th>
                  <th>Window ends (UTC)</th>
                </tr>
              </thead>
              <tbody>
                <tr
                  :for={bucket <- buckets}
                  id={@id <> "-bucket-" <> String.replace(bucket.bucket, ":", "-")}
                >
                  <td>{bucket_label(bucket.bucket, @site_names)}</td>
                  <td class="text-right font-mono" data-role="used">{delimit(bucket.used)}</td>
                  <td class="text-right font-mono" data-role="left">{delimit(bucket.left)}</td>
                  <td class="font-mono">{Calendar.strftime(bucket.window_end, "%Y-%m-%d %H:%M")}</td>
                </tr>
              </tbody>
            </table>
          <% _ -> %>
        <% end %>

        <div class="flex justify-end gap-2">
          <button
            :if={@refresh_event}
            type="button"
            id={@id <> "-refresh"}
            phx-click={@refresh_event}
            phx-target={@target}
            class="alternera-btn alternera-btn-secondary alternera-btn-sm"
          >
            <.icon name="hero-arrow-path" class="w-4 h-4 mr-1" /> Refresh
          </button>
          <button
            :if={@can_reset}
            type="button"
            id={@id <> "-reset"}
            phx-click={@reset_event}
            phx-value-client-ref={@client_ref}
            phx-target={@target}
            data-confirm={@confirm}
            class="alternera-btn alternera-btn-danger-outline alternera-btn-sm"
          >
            <.icon name="hero-arrow-path" class="w-4 h-4 mr-1" /> Reset usage
          </button>
        </div>
      <% end %>
    </div>
    """
  end
end
