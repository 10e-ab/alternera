defmodule Alternera.Accounts.Hooks do
  @moduledoc """
  What `Accounts` asks of the parts above it when a tenant, a client or a
  membership changes: the contract, and the calls that go to it.

  `Accounts` sits in the Kernel, which depends on nothing, while almost every
  part above it keeps something per tenant: the proxy's auth caches, the
  pipelines' store and compiled modules, the tests' runtime, the certificate
  caches. This module references none of them. Each call goes to the
  implementation `config/config.exs` names under `:accounts_hooks`
  (`Alternera.Application.AccountsHooks`), looked up when the hook runs.

  The hooks keep the failure handling of the code that calls them. Only
  `TenantDeletion` is best-effort, which is why `c:tenant_deleted_steps/2`
  returns its steps rather than running them: each one runs on its own under
  `TenantDeletion`'s guard. Every other hook is a plain call, and what it
  raises reaches its caller.
  """

  @typedoc "A cleanup step: the label a failure is logged under, and the step."
  @type step :: {label :: String.t(), run :: (-> term())}

  @doc """
  What to evict once a deleted tenant's transaction has committed, in the
  order to run it. Called after the clients are gone, so it takes their
  ids.
  """
  @callback tenant_deleted_steps(tenant_id :: String.t(), client_ids :: [String.t()]) ::
              [step()]

  @doc "Carries a flip of `Tenant.disabled`, already committed, into the proxy's caches."
  @callback tenant_disabled_changed(tenant :: %{id: String.t(), disabled: boolean()}) :: :ok

  @doc "Creates the missing partitions of a disabled tenant about to be enabled; failures are logged."
  @callback tenant_enabling(tenant_id :: String.t()) :: :ok

  @doc "`SSL.TenantCaProvisioner.provision_default_ca/2`."
  @callback provision_default_ca(tenant_id :: String.t(), tenant_name :: String.t()) ::
              {:ok, term()} | {:error, term()}

  @doc "Drops what is cached for a client whose record or IP allowlist changed."
  @callback client_changed(client_id :: String.t()) :: term()

  @doc """
  Closes the connections a client signed in to before a change that may have
  taken its access away: an update or a removal of the client or of one of
  its credentials. Not called for a credential that was added.
  """
  @callback client_access_changed(client_id :: String.t()) :: term()

  @doc "Drops what is cached for a trusted issuer that changed: its settings and key set."
  @callback trusted_issuer_changed(issuer_id :: String.t()) :: term()

  @doc """
  Whether `profile_id` is an auth profile of tenant `tenant_id`: what an
  introspection issuer may name (`Validations.IssuerKind`).
  """
  @callback auth_profile_in_tenant?(tenant_id :: String.t() | nil, profile_id :: String.t()) ::
              boolean()

  @doc """
  Gives a tenant just committed what it starts with outside the Kernel: its
  built-in Saved environment (`Testing.Environment.ensure_saved/1`) and the
  default conventions (`Pipelines.Conventions.seed_defaults/1`).
  """
  @callback tenant_created(tenant_id :: String.t()) :: :ok

  @doc "Drops what is cached about a user whose membership changed."
  @callback membership_changed(user_id :: String.t()) :: term()

  @doc """
  Tells of a change to a user's API keys, or to whether the user may use them,
  once it is saved.
  """
  @callback user_access_changed(user_id :: String.t()) :: term()

  @doc "Tells that a session of the user was begun or ended, once it is saved."
  @callback user_sessions_changed(user_id :: String.t()) :: term()

  @doc "`MaskedSearch.pattern_problems/1`: the mask patterns that cannot be saved, with why."
  @callback mask_pattern_problems(patterns :: [String.t()]) :: [{String.t(), String.t()}]

  @doc "`MaskedSearch.pattern_notification_reference/1`."
  @callback mask_pattern_notification_reference(tenant_id :: String.t()) :: String.t()

  @doc "See `c:tenant_deleted_steps/2`."
  def tenant_deleted_steps(tenant_id, client_ids),
    do: impl().tenant_deleted_steps(tenant_id, client_ids)

  @doc "See `c:tenant_disabled_changed/1`."
  def tenant_disabled_changed(tenant), do: impl().tenant_disabled_changed(tenant)

  @doc "See `c:tenant_enabling/1`."
  def tenant_enabling(tenant_id), do: impl().tenant_enabling(tenant_id)

  @doc "See `c:provision_default_ca/2`."
  def provision_default_ca(tenant_id, tenant_name),
    do: impl().provision_default_ca(tenant_id, tenant_name)

  @doc "See `c:client_changed/1`."
  def client_changed(client_id), do: impl().client_changed(client_id)

  @doc "See `c:client_access_changed/1`."
  def client_access_changed(client_id), do: impl().client_access_changed(client_id)

  @doc "See `c:trusted_issuer_changed/1`."
  def trusted_issuer_changed(issuer_id), do: impl().trusted_issuer_changed(issuer_id)

  @doc "See `c:auth_profile_in_tenant?/2`."
  def auth_profile_in_tenant?(tenant_id, profile_id),
    do: impl().auth_profile_in_tenant?(tenant_id, profile_id)

  @doc "See `c:tenant_created/1`."
  def tenant_created(tenant_id), do: impl().tenant_created(tenant_id)

  @doc "See `c:membership_changed/1`."
  def membership_changed(user_id), do: impl().membership_changed(user_id)

  @doc "See `c:user_access_changed/1`."
  def user_access_changed(user_id), do: impl().user_access_changed(user_id)

  @doc "See `c:user_sessions_changed/1`."
  def user_sessions_changed(user_id), do: impl().user_sessions_changed(user_id)

  @doc "See `c:mask_pattern_problems/1`."
  def mask_pattern_problems(patterns), do: impl().mask_pattern_problems(patterns)

  @doc "See `c:mask_pattern_notification_reference/1`."
  def mask_pattern_notification_reference(tenant_id),
    do: impl().mask_pattern_notification_reference(tenant_id)

  defp impl, do: Application.fetch_env!(:alternera, :accounts_hooks)
end
