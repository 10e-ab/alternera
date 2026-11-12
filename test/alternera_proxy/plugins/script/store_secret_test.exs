defmodule AlterneraProxy.Plugins.Script.StoreSecretTest do
  @moduledoc """
  A value a script reads from a store marked secret (spec 062,
  `Pipelines.StoreConfig`) is recorded as the Store step records one: the
  step still gets it, and its record keeps a placeholder for every place
  the script could have put it (its variables, context names, outputs and
  the Changes record), not the value.
  """
  use AlterneraProxy.DataCase, async: true

  import ExUnit.CaptureLog

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.StepVars
  alias AlterneraProxy.Pipelines.Store
  alias AlterneraProxy.Pipelines.StoreConfig
  alias AlterneraProxy.TestHelpers

  @request %{
    method: "GET",
    host: "h",
    url: "http://h/p",
    path: "/p",
    headers: %{},
    query_string: ""
  }

  @secret "s3cr3t-partner-token"

  setup do
    tenant = TestHelpers.create_tenant()

    {:ok, _} =
      StoreConfig.upsert(tenant.id, "tokens", %{secret: true},
        authorize?: false,
        tenant: tenant.id
      )

    limits = Store.Limits.new(%{})
    :ok = Store.put(tenant.id, {:named, "tokens"}, "partner", @secret, limits: limits)
    :ok = Store.put(tenant.id, {:named, "plain"}, "partner", "visible", limits: limits)
    %{tenant: tenant.id}
  end

  defp script(id, source, rows),
    do: %{
      "id" => id,
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "direction" => "request",
        "source" => source,
        "targets" => rows
      }
    }

  defp row(output, to, key \\ nil) do
    row = %{"output" => output, "to" => to}
    if key, do: Map.put(row, "key", key), else: row
  end

  defp run(tenant, steps) do
    pipeline =
      %{id: "p", name: "p", tenant_id: tenant, context: [%{"name" => "partner_token"}]}
      |> Map.merge(Runner.prepare(%{on_receive: steps}, %{tenant_id: tenant, pipeline_id: "p"}))

    {result, _log} = with_log(fn -> Runner.run_request(pipeline, @request) end)
    result
  end

  defp outcome(result, id), do: Enum.find(result.outcomes, &(&1[:id] == id))

  # The steps as the execution record keeps them (`Engine`).
  defp recorded(result, tenant),
    do: StepVars.redact_summary(%{steps: result.outcomes}, tenant).steps

  defp rows_to_everywhere do
    [
      row("body", %{"in" => "vars", "name" => "tok"}),
      row("outputs", %{"in" => "vars", "name" => "again"}, "copy"),
      row("outputs", %{"in" => "context", "name" => "partner_token"}, "ctx")
    ]
  end

  test "store.get from a secret store: the step gets the value, the record a placeholder",
       %{tenant: t} do
    source = """
    local v = store.get("tokens", "partner")
    outputs.copy = v
    outputs.ctx = v
    return v
    """

    # A later step that reads the step's outputs, so the runner keeps them.
    reader = script("r", "return #steps.s.body .. #steps.s.outputs.copy", [])
    result = run(t, [script("s", source, rows_to_everywhere()), reader])

    assert result.status == :cont
    assert result.message.pipeline_vars["tok"] == @secret
    assert result.message.pipeline_vars["again"] == @secret

    summary = outcome(result, "s").summary
    assert summary.secret_outputs
    mark = StepVars.secret_mark()

    assert %{"tok" => ^mark, "again" => ^mark, "context.partner_token" => ^mark} =
             summary.header_vars

    [entry, _reader] = recorded(result, t)
    refute inspect(entry, limit: :infinity, printable_limit: :infinity) =~ @secret

    placeholder = StepVars.secret_placeholder()
    assert entry.vars["tok"] == placeholder
    assert entry.vars["again"] == placeholder
    assert entry.outputs["body"] == placeholder
    assert entry.outputs["outputs"] == placeholder
  end

  test "store.list and store.update on a secret store are masked too", %{tenant: t} do
    source = """
    local listed = store.list("tokens")
    local updated = store.update("tokens", "partner", {mode = "replace", value = listed[1].value})
    return updated
    """

    result =
      run(t, [script("s", source, [row("body", %{"in" => "vars", "name" => "tok"})])])

    assert result.message.pipeline_vars["tok"] == @secret
    [entry] = recorded(result, t)
    refute inspect(entry, limit: :infinity, printable_limit: :infinity) =~ @secret
  end

  test "a script that reads only plain stores is recorded as it is", %{tenant: t} do
    source = ~s[return store.get("plain", "partner")]
    result = run(t, [script("s", source, [row("body", %{"in" => "vars", "name" => "v"})])])

    summary = outcome(result, "s").summary
    refute Map.get(summary, :secret_outputs)
    refute Map.has_key?(summary, :header_vars)
    [entry] = recorded(result, t)
    assert entry.vars["v"] == "visible"
  end

  test "a later step that copies the marked variable keeps the mark", %{tenant: t} do
    read =
      script("s", ~s[return store.get("tokens", "partner")], [
        row("body", %{"in" => "vars", "name" => "tok"})
      ])

    result = run(t, [read])
    marks = StepVars.header_marks(result.outcomes)
    assert marks["tok"] == StepVars.secret_mark()

    assert StepVars.shown(%{"tok" => @secret}, t, :unmasked, marks) == %{
             "tok" => StepVars.secret_placeholder()
           }
  end
end
