defmodule AlterneraProxy.Testing.Assertions do
  @moduledoc """
  The assertions a test and a pipeline test run: `Assertions.Evaluator`, one
  module per assertion type, and the ignore rules in
  `Assertions.IgnoreFields`.

  A boundary of its own because both `Testing` and `Pipelines` call it, and
  `Testing` already depends on `Pipelines`. It reads the values it is given and
  depends on the Kernel alone, so `Pipelines.TestRun.Compare` can use it
  without reaching up.
  """

  use Boundary,
    top_level?: true,
    deps: [AlterneraProxy],
    exports: :all
end
