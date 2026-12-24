defmodule Alternera.ExportImport do
  @moduledoc """
  Exporting and importing pipelines and tests. It holds no code of its own;
  the module is the root of the boundary below.
  """

  use Boundary,
    top_level?: true,
    deps: [
      Alternera,
      Alternera.{
        Alerts,
        Conversations,
        Intakes,
        Landscape,
        Pipelines,
        Plugins,
        Specs,
        Testing,
        Work
      }
    ],
    exports: :all
end
