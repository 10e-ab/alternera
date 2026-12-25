defmodule Alternera.Specs do
  @moduledoc """
  Specs: the living specification of what the tenant's integrations do
  today, kept where they are built.

    * `Spec`: one specification ("Sales quotations"), named for what
      flows and never for the systems. Its name, a summary, its features
      in order and the number of its last release.
    * `Scenario`: something that happens, as a plain sentence under one
      of the spec's features, with its Given, When and Then behind it and
      a question while one is open.
    * `ScenarioTest`: a pipeline test that proves a scenario.
    * `Link`: what a spec points at and does not own: the systems that
      take part (each with a role), the pipelines that carry it out and
      the API definitions it uses. A pipeline can serve several specs.

  `Specs.Library` holds the operations the pages, the MCP tools, the
  assistant and the import share, run as the acting user under the
  resources' policies: every member of the tenant reads, a tenant admin
  writes. (They are not functions of this module because an Ash domain
  already has a `get/3`, a `create/3` and their like.)

  The boundary depends on `Landscape`, `Pipelines` and `Testing`, whose
  objects a spec points at, and on nothing that will come to depend on
  specs: it reads the names of what it links to itself (`Specs.Targets`)
  rather than through `Intakes`.
  """

  use Boundary,
    top_level?: true,
    deps: [Alternera, Alternera.{Landscape, Pipelines, Testing}],
    exports: :all

  use Ash.Domain,
    otp_app: :alternera,
    extensions: [AshJsonApi.Domain, AshPaperTrail.Domain]

  paper_trail do
    include_versions?(true)
  end

  resources do
    resource Alternera.Specs.Spec
    resource Alternera.Specs.Scenario
    resource Alternera.Specs.ScenarioTest
    resource Alternera.Specs.Link
  end
end
