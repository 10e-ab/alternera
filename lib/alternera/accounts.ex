defmodule Alternera.Accounts do
  @moduledoc """
  Ash domain for user accounts and authentication.
  """
  use Ash.Domain,
    otp_app: :alternera,
    extensions: [AshAdmin.Domain, AshJsonApi.Domain, AshPaperTrail.Domain]

  admin do
    show? true
  end

  paper_trail do
    include_versions?(true)
  end

  resources do
    resource Alternera.Accounts.Token
    resource Alternera.Accounts.User

    resource Alternera.Accounts.Tenant

    resource Alternera.Accounts.UserTenantMembership
    resource Alternera.Accounts.ApiKey
    resource Alternera.Accounts.ProxyUser
    resource Alternera.Accounts.ProxyIpAddress
    resource Alternera.Accounts.ProxyUserApiKey
    resource Alternera.Accounts.ProxyUserJwtSubject
    resource Alternera.Accounts.TrustedIssuer
    resource Alternera.Accounts.UsagePlan
    resource Alternera.Accounts.CallerSigningKey
    resource Alternera.Accounts.Notification
    resource Alternera.Accounts.InstallationSettings
    resource Alternera.Accounts.SavedWorkbench
  end
end
