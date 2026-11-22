defmodule AlterneraProxy.Workers do
  @moduledoc """
  The Oban workers. They hold no code here; the module is the root of the
  boundary below.
  """

  use Boundary,
    top_level?: true,
    deps: [
      AlterneraProxy,
      AlterneraProxy.Monitoring.HealthCheck,
      AlterneraProxy.{
        Assistant,
        CompiledVersionPruner,
        DeletedVersionPruner,
        PluginFileCleanup,
        Proxy,
        SSL,
        Testing
      }
    ],
    exports: :all
end
