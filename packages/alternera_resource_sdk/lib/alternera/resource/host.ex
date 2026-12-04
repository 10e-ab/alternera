defmodule Alternera.Resource.Host do
  @moduledoc """
  What a resource package needs from the proxy at run time, as a behaviour.

  A package compiles before the proxy and cannot name its modules, so the
  policy checks (`Alternera.Resource.Checks.*`), the version mixin and
  the cache change ask the host. The proxy's implementation is
  `Alternera.Resources.Host`, set with
  `config :alternera_resource_sdk, :host, …`; a package's own tests run
  against `Alternera.Resource.Test.Host`.
  """

  @typedoc "Whether a check is about reading records or changing them."
  @type mode :: :read | :write

  @doc "Whether the actor is the system or a super admin: every check passes."
  @callback system_actor?(actor :: term()) :: boolean()

  @doc """
  Whether the host serves resources now. While it does not, every policy
  but destroy refuses (`Alternera.Resource.Checks.Available`).
  """
  @callback available?() :: boolean()

  @doc "Whether the actor may read (`:read`) or change (`:write`) records of the tenant."
  @callback role_allows?(actor :: term(), tenant_id :: String.t(), mode()) :: boolean()

  @doc """
  A record of resource `name` (`"<package id>.<resource id>"`) was written in
  the tenant: drop what is cached for `key` (a lookup key value, the record's
  primary key when the resource has no lookup key, or `:all`).
  """
  @callback changed(tenant_id :: String.t(), name :: String.t(), key :: term()) :: :ok

  @doc "The id a version row records for the actor; `nil` for the system."
  @callback actor_id(actor :: term()) :: String.t() | nil

  @doc "The configured host module."
  @spec impl() :: module()
  def impl, do: Application.fetch_env!(:alternera_resource_sdk, :host)
end
