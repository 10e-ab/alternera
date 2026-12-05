defmodule Alternera.RefusalLogHelpers do
  @moduledoc """
  Asserts that a refused write was logged for one tenant.

  `AlterneraWeb.TestWriteAccess.log_refusal/4` and
  `AlterneraWeb.PipelineWriteAccess.log_refusal/4` write
  `"<source> refused for user <id> in tenant <id>: <reason>"`.
  `ExUnit.CaptureLog.capture_log/1` takes the whole node's log, so in an
  async test it can hold another test's refusal from the same page; matching
  the test's own tenant keeps the assertion about this test.
  """

  import ExUnit.Assertions, only: [assert: 2]

  @doc "Asserts `log` holds `source`'s refusal in the tenant `tenant_id`."
  def assert_refusal_logged(log, source, tenant_id) do
    pattern =
      ~r/#{Regex.escape(source)} refused for user \S+ in tenant #{Regex.escape(inspect(tenant_id))}:/

    assert log =~ pattern,
           "expected #{source}'s refusal in tenant #{inspect(tenant_id)} in the log:\n#{log}"
  end
end
