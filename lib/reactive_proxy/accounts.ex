defmodule ReactiveProxy.Accounts do
  use Ash.Domain, otp_app: :reactive_proxy, extensions: [AshAdmin.Domain]

  admin do
    show? true
  end

  resources do
    resource ReactiveProxy.Accounts.Token
    resource ReactiveProxy.Accounts.User
    resource ReactiveProxy.Accounts.Tenant
    resource ReactiveProxy.Accounts.UserTenantMembership
    resource ReactiveProxy.Accounts.ApiKey
    resource ReactiveProxy.Accounts.ProxyUser
    # Keep for migration
    resource ReactiveProxy.Accounts.ProxyCredential
    resource ReactiveProxy.Accounts.ProxyIpAddress
  end
end
