defmodule AlterneraProxy.Accounts do
  @moduledoc """
  Ash domain for user accounts and authentication.
  """
  use Ash.Domain,
    otp_app: :alternera_proxy,
    extensions: [AshAdmin.Domain, AshJsonApi.Domain, AshPaperTrail.Domain]

  admin do
    show? true
  end

  paper_trail do
    include_versions?(true)
  end

  resources do
    resource AlterneraProxy.Accounts.Token
    resource AlterneraProxy.Accounts.User

    resource AlterneraProxy.Accounts.Tenant

    resource AlterneraProxy.Accounts.UserTenantMembership
    resource AlterneraProxy.Accounts.ApiKey
    resource AlterneraProxy.Accounts.ProxyUser
    resource AlterneraProxy.Accounts.ProxyIpAddress
    resource AlterneraProxy.Accounts.ProxyUserApiKey
    resource AlterneraProxy.Accounts.ProxyUserJwtSubject
    resource AlterneraProxy.Accounts.TrustedIssuer
    resource AlterneraProxy.Accounts.UsagePlan
    resource AlterneraProxy.Accounts.CallerSigningKey
    resource AlterneraProxy.Accounts.Notification
    resource AlterneraProxy.Accounts.InstallationSettings
    resource AlterneraProxy.Accounts.SavedWorkbench
  end
end
