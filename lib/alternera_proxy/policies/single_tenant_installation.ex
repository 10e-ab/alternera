defmodule AlterneraProxy.Policies.SingleTenantInstallation do
  @moduledoc """
  Ash policy check that returns true only on an installation with no other
  tenant to affect: the `:multi_tenant` licence feature is off AND at most one
  `AlterneraProxy.Accounts.Tenant` row exists.

  Some rows are installation-wide (a `ProxyIpAddress` is unique across every
  tenant, and a connection from that address is served as its proxy user), so
  letting a tenant admin create one lets tenant A claim an address that
  tenant B's clients use. With a single tenant there is no tenant B, which is
  why a tenant admin may still do it there and no one but the licensed super
  admin may do it anywhere else.

  Both halves are needed. The feature flag alone would let a lapsed licence
  that left several tenants behind pass; the row count alone would let a
  licensed installation that has only created its first tenant so far pass.
  If the tenants cannot be counted the check answers false: refusing is the
  safe degraded state.
  """
  use Ash.Policy.SimpleCheck

  require Logger

  alias AlterneraProxy.Repo

  @impl Ash.Policy.Check
  def describe(_opts) do
    "installation is single-tenant (no :multi_tenant licence, at most one tenant)"
  end

  # No actor guard: the answer is about the installation, not the caller.
  @impl Ash.Policy.SimpleCheck
  def match?(_actor, _context, _opts) do
    not AlterneraProxy.Licensing.feature_enabled?(:multi_tenant) and at_most_one_tenant?()
  end

  # Counts the `tenants` table rather than going through the `Tenant`
  # resource: a check named in a resource's `policies` is a compile-time
  # dependency of that resource, and `Tenant` reaches back to
  # `ProxyIpAddress`, which names this check. Every row counts (the resource
  # has no base filter), so the count is the one `Ash.count(Tenant)` made.
  defp at_most_one_tenant? do
    Repo.aggregate("tenants", :count) <= 1
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.error("[SingleTenantInstallation] could not count tenants: #{inspect(error)}")
      false
  end
end
