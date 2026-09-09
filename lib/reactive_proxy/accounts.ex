defmodule ReactiveProxy.Accounts do
  @moduledoc """
  Ash domain for user accounts and authentication.
  """
  use Ash.Domain,
    otp_app: :reactive_proxy,
    extensions: [AshAdmin.Domain, AshJsonApi.Domain, AshPaperTrail.Domain]

  admin do
    show? true
  end

  paper_trail do
    include_versions?(true)
  end

  resources do
    resource ReactiveProxy.Accounts.Token
    resource ReactiveProxy.Accounts.User

    resource ReactiveProxy.Accounts.Tenant do
      define :create_tenant, action: :create, args: [:name]
      define :read_tenants, action: :read
      define :destroy_tenant, action: :destroy
    end

    resource ReactiveProxy.Accounts.UserTenantMembership
    resource ReactiveProxy.Accounts.ApiKey
    resource ReactiveProxy.Accounts.ProxyUser
    # Keep for migration
    resource ReactiveProxy.Accounts.ProxyCredential
    resource ReactiveProxy.Accounts.ProxyIpAddress
    resource ReactiveProxy.Accounts.Notification
    resource ReactiveProxy.Accounts.InstallationSettings
  end
end
