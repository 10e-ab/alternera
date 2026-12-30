defmodule Alternera.Workers do
  @moduledoc """
  The Oban workers. They hold no code here; the module is the root of the
  boundary below.
  """

  use Boundary,
    top_level?: true,
    deps: [
      Alternera,
      Alternera.Monitoring.HealthCheck,
      Alternera.{
        Assistant,
        CompiledVersionPruner,
        Conversations,
        DeletedVersionPruner,
        Intakes,
        Landscape,
        Pipelines,
        PluginFileCleanup,
        Proxy,
        SSL,
        Testing
      }
    ],
    exports: :all
end
