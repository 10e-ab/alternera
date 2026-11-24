defmodule AlterneraProxy.Resource.UI.Context do
  @moduledoc """
  What every component of a resource package's UI is given, as its `ctx`
  assign: who is looking, in which tenant, at what, and where.

    * `tenant_id`: the tenant.
    * `actor`: who is looking. **Opaque**: pass it to Ash as `actor:`
      (`AlterneraProxy.Resource.UI.opts/1`) and never match on it; it is the
      proxy's user, an API key's owner, or a test's stand-in.
    * `can_write?`: whether the viewer may change records here. It hides
      write controls; the resource's policies still decide at the write.
    * `licensed?`: whether the licence covers resources now. The host
      mounts nothing without it, so a component sees `true`.
    * `package_id`: the package the component belongs to.
    * `resource`: `%{name, module, label, lookup_key}` of the resource the
      component belongs to; nil on a package's page or Workbench item.
    * `timezone`: the viewer's time zone, for showing times.
    * `path`: the page's own path, for links back to it.
    * `place`: where the component is mounted: `:page` (the Resources page
      or a package page), `:workbench` (a Workbench tab) or `:test` (the
      contract kit's harness).
    * `key`: the host's name for this mount. The functions in
      `AlterneraProxy.Resource.UI` put it on what they ask the host, so the
      host knows which component asked; a component never reads it.

  The host builds it from the session; nothing in it comes from a client's
  parameters.
  """

  alias AlterneraProxy.Resource.Info

  @enforce_keys [:tenant_id, :actor, :package_id]
  defstruct [
    :tenant_id,
    :actor,
    :package_id,
    :resource,
    :timezone,
    :path,
    :key,
    can_write?: false,
    licensed?: true,
    place: :page
  ]

  @type resource :: %{
          name: String.t(),
          module: module(),
          label: String.t(),
          lookup_key: atom() | nil
        }

  @type t :: %__MODULE__{
          tenant_id: String.t(),
          actor: term(),
          package_id: String.t(),
          resource: resource() | nil,
          timezone: String.t() | nil,
          path: String.t() | nil,
          key: term(),
          can_write?: boolean(),
          licensed?: boolean(),
          place: :page | :workbench | :test
        }

  @doc "The fields every host passes, in order; a test keeps the host's in step."
  @spec fields() :: [atom()]
  def fields,
    do: [
      :tenant_id,
      :actor,
      :package_id,
      :resource,
      :timezone,
      :path,
      :key,
      :can_write?,
      :licensed?,
      :place
    ]

  @doc "The `resource` field for a resource module."
  @spec resource(module()) :: resource()
  def resource(module) do
    %{
      name: Info.name(module),
      module: module,
      label: Info.label(module),
      lookup_key: Info.lookup_key(module)
    }
  end
end
