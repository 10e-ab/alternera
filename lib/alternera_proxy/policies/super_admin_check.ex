defmodule AlterneraProxy.Policies.SuperAdminCheck do
  @moduledoc """
  Ash policy check that returns true only when the actor is a super admin
  AND the installation has a PRO license.

  On Free tier, super admin bypasses are disabled — the actor is treated
  as a regular tenant admin.
  """
  use Ash.Policy.SimpleCheck

  @impl Ash.Policy.Check
  def describe(_opts) do
    "actor is super admin and installation is PRO licensed"
  end

  @impl Ash.Policy.SimpleCheck
  def match?(nil, _context, _opts), do: false

  def match?(actor, _context, _opts) do
    Map.get(actor, :is_super_admin, false) == true and
      AlterneraProxy.Licensing.feature_enabled?(:super_admin_bypass)
  end
end
