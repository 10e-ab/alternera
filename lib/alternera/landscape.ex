defmodule Alternera.Landscape do
  @moduledoc """
  The system registry (spec 070, step 1 of the context module): the
  external systems a tenant's integrations connect, each defined by its
  endpoints, host patterns in `Alternera.HostPattern`'s grammar.

  Nothing else names a system. Which reverse sites, pipelines, API
  definitions, auth profiles and upstream certificates belong to one, and
  which traffic went to it, is derived by host matching
  (`Landscape.Matcher`, `Landscape.Links`, `Landscape.Traffic`) each time
  it is asked, never stored on those objects.

  The words for the user are "system" and "endpoint"; the modules are
  `ExternalSystem` and `SystemEndpoint` because `System*` and `Endpoint`
  are taken in the code (`SystemActor`, `SystemSettings`,
  `AlterneraWeb.Endpoint`).
  """

  use Boundary,
    top_level?: true,
    deps: [Alternera, Alternera.{Pipelines, Proxy, SSL, Testing}],
    exports: :all

  use Ash.Domain,
    otp_app: :alternera,
    extensions: [AshJsonApi.Domain, AshPaperTrail.Domain]

  paper_trail do
    include_versions?(true)
  end

  resources do
    resource Alternera.Landscape.ExternalSystem
    resource Alternera.Landscape.SystemEndpoint
    resource Alternera.Landscape.DismissedHost
    resource Alternera.Landscape.Person
    resource Alternera.Landscape.SystemRole
    resource Alternera.Landscape.ClientPart
    resource Alternera.Landscape.MailItem
    resource Alternera.Landscape.PictureImage
  end
end
