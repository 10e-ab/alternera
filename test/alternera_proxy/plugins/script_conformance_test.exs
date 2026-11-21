defmodule AlterneraProxy.Plugins.ScriptConformanceTest do
  @moduledoc """
  Every Script behaviour in `AlterneraProxy.ScriptConformance`, run on
  every script engine: the gate a second engine has to pass before it is
  offered.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias AlterneraProxy.ScriptConformance

  for engine <- ScriptConformance.engines(),
      {group, cases} <- ScriptConformance.groups() do
    describe "#{engine}: #{group}" do
      for {c, index} <- Enum.with_index(cases) do
        @engine engine
        @group group
        @index index
        test c.id do
          # A case may hold a matcher function, which cannot be a module
          # attribute: it is looked up when the test runs.
          c = ScriptConformance.case(@group, @index)
          {result, _log} = with_log(fn -> ScriptConformance.run(c, @engine) end)

          assert ScriptConformance.meets?(result, ScriptConformance.expect(c, @engine)),
                 """
                 #{@engine} gave #{inspect(result, limit: 50, printable_limit: 400)}
                 expected #{inspect(ScriptConformance.expect(c, @engine))}
                 source:
                 #{c.source}
                 """
        end
      end
    end
  end
end
