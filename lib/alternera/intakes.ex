defmodule Alternera.Intakes do
  @moduledoc """
  Intake (spec 071, step 4 of the context module): structured requests for
  integration work, filled in against forms a tenant admin defines in the
  UI, that follow the work from request to result.

    * `IntakeType`: a form's name, key and description, active or archived.
      A tenant's copies of the three shipped types (`Intakes.Defaults`)
      carry `default_key`.
    * `IntakeTypeVersion`: the fields of a type as they were at one save
      (`Intakes.Form` describes and checks them). Every save of the fields
      is a new version; versions are never changed or deleted.
    * `Intake`: one request, its answers pinned to the version it was
      filled in against (`Intakes.Answers`), its status in the fixed flow
      (`Intakes.Flow`), requester and assignee.
    * `IntakeEvent`: the intake's history, status changes with their notes,
      assignments and links.
    * `IntakeVersion`: an entry of a request's history (a revision, from
      the first submit on) or a change waiting for its day (a coming
      change).
    * `IntakeLink`: an object that came of an intake (a pipeline, an API
      definition, a reverse site, a client, another intake), with its name
      kept for when it is gone.

  `Intakes.Types` and `Intakes.Submissions` are the operations the Intake
  screen, the MCP tools, the assistant and the import share, run as the
  acting user under the resources' policies.

  The boundary depends on `Specs`: a request may name the spec it changes
  (`Intake.spec_id`), starts from that spec's landscape and writes its
  changes back when it is built (`Changes.CopyFromSpec`,
  `Changes.LandInSpec`). `Specs` does not depend on this boundary.
  """

  use Boundary,
    top_level?: true,
    deps: [Alternera, Alternera.{Alerts, Editing, Landscape, Pipelines, Proxy, Specs, Testing}],
    exports: :all

  use Ash.Domain,
    otp_app: :alternera,
    extensions: [AshJsonApi.Domain]

  resources do
    resource Alternera.Intakes.IntakeType
    resource Alternera.Intakes.IntakeTypeVersion
    resource Alternera.Intakes.Intake
    resource Alternera.Intakes.IntakeEvent
    resource Alternera.Intakes.IntakeLink
    resource Alternera.Intakes.IntakeVersion
  end
end
