defmodule ReactiveProxy.SSL.TenantCaBackfill do
  @moduledoc """
  One-time backfill that gives existing tenants their own default CA.

  New tenants get a CA automatically on creation
  (`ReactiveProxy.Accounts.Changes.GenerateTenantCa`). Tenants that predate
  that hook have none and still rely on the shared system CA. This backfill
  closes that gap.

  ## Inactive by default — on purpose

  Backfill generates each CA **inactive**. An existing tenant's clients
  currently trust the shared system CA; activating a freshly-generated
  per-tenant CA would immediately switch which CA signs that tenant's leaves,
  breaking every client that hasn't yet installed the new CA. So the safe
  migration is: (1) backfill makes the CA *exist* (downloadable/installable),
  (2) tenants distribute it to their clients, (3) a deliberate cutover
  activates it (`TenantCaProvisioner.activate_ca/2`, or `run(activate: true)`
  only where you know clients already trust it).

  Idempotent: tenants that already have ANY certificate (active or inactive)
  are skipped, so re-running never duplicates.

  ## Running it

  This is a plain function, meant to be invoked against a running node (no
  extra OS process, no port conflict) — e.g.:

      elixir --name debug@127.0.0.1 --cookie reactive_proxy_secret -e \\
        ':rpc.call(:"reactive_proxy@127.0.0.1", ReactiveProxy.SSL.TenantCaBackfill, :run, [[]])'

  Options:
    * `:tenant_ids` — restrict to these tenant id strings (default: all tenants,
      subject to `:include_disabled`).
    * `:include_disabled` — also backfill disabled tenants (default `false`).
    * `:activate` — activate each generated CA (default `false`; the cutover —
      use only when clients already trust the new CA).
  """

  require Logger
  require Ash.Query

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.SSL.TenantCaProvisioner
  alias ReactiveProxy.SSL.TenantCertificate

  @type summary :: %{
          provisioned: non_neg_integer(),
          skipped: non_neg_integer(),
          failed: non_neg_integer()
        }

  @spec run(keyword()) :: summary()
  def run(opts \\ []) do
    activate? = Keyword.get(opts, :activate, false)
    tenants = list_tenants(opts)

    Logger.info(
      "[TenantCaBackfill] Starting: #{length(tenants)} tenant(s), activate=#{activate?}"
    )

    summary =
      Enum.reduce(tenants, %{provisioned: 0, skipped: 0, failed: 0}, fn tenant, acc ->
        backfill_tenant(tenant, activate?, acc)
      end)

    Logger.info("[TenantCaBackfill] Done: #{inspect(summary)}")
    summary
  end

  defp backfill_tenant(%{id: tenant_id, name: name}, activate?, acc) do
    cond do
      has_any_certificate?(tenant_id) ->
        %{acc | skipped: acc.skipped + 1}

      true ->
        case provision(tenant_id, name, activate?) do
          :ok -> %{acc | provisioned: acc.provisioned + 1}
          :error -> %{acc | failed: acc.failed + 1}
        end
    end
  end

  defp provision(tenant_id, name, activate?) do
    with {:ok, cert} <- TenantCaProvisioner.generate_and_persist(tenant_id, name),
         {:ok, _} <- maybe_activate(cert, tenant_id, activate?) do
      Logger.info(
        "[TenantCaBackfill] Provisioned #{if activate?, do: "active", else: "inactive"} default CA for tenant #{tenant_id}"
      )

      :ok
    else
      {:error, reason} ->
        Logger.error(
          "[TenantCaBackfill] Failed to provision CA for tenant #{tenant_id}: #{inspect(reason)}"
        )

        :error
    end
  end

  defp maybe_activate(_cert, _tenant_id, false), do: {:ok, :inactive}
  defp maybe_activate(cert, tenant_id, true), do: TenantCaProvisioner.activate_ca(cert, tenant_id)

  defp list_tenants(opts) do
    actor = ReactiveProxy.SystemActor.new()

    query =
      case Keyword.get(opts, :tenant_ids) do
        ids when is_list(ids) ->
          Ash.Query.filter(Tenant, id in ^ids)

        _ ->
          if Keyword.get(opts, :include_disabled, false) do
            Tenant
          else
            Ash.Query.filter(Tenant, disabled == false)
          end
      end

    case Ash.read(query, actor: actor) do
      {:ok, tenants} ->
        tenants

      {:error, reason} ->
        Logger.error("[TenantCaBackfill] Failed to list tenants: #{inspect(reason)}")
        []
    end
  end

  defp has_any_certificate?(tenant_id) do
    query = TenantCertificate |> Ash.Query.limit(1)

    case Ash.read(query, actor: ReactiveProxy.SystemActor.new(), tenant: tenant_id) do
      {:ok, [_ | _]} -> true
      _ -> false
    end
  end
end
