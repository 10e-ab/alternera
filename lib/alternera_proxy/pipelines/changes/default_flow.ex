defmodule AlterneraProxy.Pipelines.Changes.DefaultFlow do
  @moduledoc """
  A pipeline created without an `implementation` starts with the default
  for where its requests come in (`Pipelines.Flow.default_implementation/1`,
  `Pipelines.SiteUpstream.site/3`): `[Upstream]` on the forward proxy,
  `[Continue]` on a reverse site with an upstream, empty on an answer-only
  one. An `implementation` the caller gives, `[]` included, is kept.

  The attribute's own default (`[]`) marks it as not given: Ash lists an
  attribute it defaulted in `changeset.defaults`.
  """

  use Ash.Resource.Change

  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.SiteUpstream

  @impl true
  def change(changeset, _opts, context) do
    if :implementation in changeset.defaults do
      tenant_id =
        Ash.Changeset.get_attribute(changeset, :tenant_id) || changeset.tenant || context.tenant

      host_pattern = Ash.Changeset.get_attribute(changeset, :host_pattern)
      implementation = Flow.default_implementation(SiteUpstream.site(tenant_id, host_pattern))

      Ash.Changeset.force_change_attribute(changeset, :implementation, implementation)
    else
      changeset
    end
  end
end
