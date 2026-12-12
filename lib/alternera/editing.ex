defmodule Alternera.Editing do
  @moduledoc """
  Live shared editing (feature 055): the working copies of documents being
  edited (`Editing.Draft`) and who is in them (`Editing.Participant`).

  The reducer is `Editing.Document`; the per-document process is
  `Editing.Session`.
  """

  use Boundary,
    top_level?: true,
    deps: [Alternera, Alternera.{Pipelines, Plugins, Testing}],
    exports: :all

  use Ash.Domain,
    validate_config_inclusion?: false

  resources do
    resource Alternera.Editing.Draft
    resource Alternera.Editing.Participant
  end
end
