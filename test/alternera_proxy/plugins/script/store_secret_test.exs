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
  alias AlterneraProxy.Plugin.CallAdapter
  alias AlterneraProxy.Plugins.Script.Lua
  alias AlterneraProxy.ScriptStep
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
    # The suite logs at :none; the log lines the refutes below read are
    # the Script step's warnings and the call process's crash report.
    AlterneraProxy.LogLevelHelpers.raise_module_level(AlterneraProxy.Plugins.Script, :warning)

    AlterneraProxy.LogLevelHelpers.raise_module_level(
      AlterneraProxy.Plugins.Script.Sandbox,
      :error
    )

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

  describe "a script that fails after reading a secret store" do
    test "a Lua error's message is withheld, its line kept, in the record and the log",
         %{tenant: t} do
      source = """
      local v = store.get("tokens", "partner")
      error("rejected " .. v)
      """

      pipeline =
        %{id: "p", name: "p", tenant_id: t}
        |> Map.merge(
          Runner.prepare(%{on_receive: [script("s", source, [])]}, %{
            tenant_id: t,
            pipeline_id: "p"
          })
        )

      {result, log} = with_log(fn -> Runner.run_request(pipeline, @request) end)

      assert result.status == :error
      assert result.error.type == "script_error"
      refute result.error.message =~ @secret
      assert result.error.message =~ "line 2"
      assert result.error.message =~ "secret store"
      refute inspect(recorded(result, t), limit: :infinity, printable_limit: :infinity) =~ @secret
      refute log =~ @secret
    end

    test "fail()'s own message is kept, with the values read replaced", %{tenant: t} do
      source = """
      local v = store.get("tokens", "partner")
      fail("unauthorized", "token " .. v .. " was refused", 401)
      """

      result = run(t, [script("s", source, [])])

      assert result.error.type == "unauthorized"
      assert result.error.status == 401
      assert result.error.message == "token #{StepVars.secret_placeholder()} was refused"
    end

    test "a fail() type holding a value read falls back to failed", %{tenant: t} do
      :ok =
        Store.put(t, {:named, "tokens"}, "slug", "tok-abcd1234", limits: Store.Limits.new(%{}))

      source = """
      local v = store.get("tokens", "slug")
      fail(v, "refused", 401)
      """

      result = run(t, [script("s", source, [])])
      assert result.error.type == "failed"
      assert result.error.status == 401
      refute inspect(result.error) =~ "abcd1234"

      # A type that holds nothing read stays as it was.
      kept =
        run(t, [
          script(
            "k",
            ~s[local v = store.get("tokens", "slug")\nfail("unauthorized", "no", 401)],
            []
          )
        ])

      assert kept.error.type == "unauthorized"
    end

    test "two values that overlap: the longer is replaced whole", %{tenant: t} do
      # "s3cr3t" is inside "s3cr3t-partner-token".
      :ok =
        Store.put(t, {:named, "tokens"}, "short", "s3cr3t", limits: Store.Limits.new(%{}))

      source = """
      local short = store.get("tokens", "short")
      local long = store.get("tokens", "partner")
      fail("unauthorized", long .. " / " .. short, 401)
      """

      result = run(t, [script("s", source, [])])
      placeholder = StepVars.secret_placeholder()
      assert result.error.message == "#{placeholder} / #{placeholder}"
    end

    test "a run that read over 1000 texts has its message withheld whole", %{tenant: t} do
      limits = Store.Limits.new(%{})

      for i <- 1..600,
          do: :ok = Store.put(t, {:named, "many"}, "key-#{i}", "value-#{i}", limits: limits)

      {:ok, _} = StoreConfig.upsert(t, "many", %{secret: true}, authorize?: false, tenant: t)

      source = """
      local listed = store.list("many", {limit = 1000})
      fail("unauthorized", "first: " .. listed[1].value, 401)
      """

      result = run(t, [script("s", source, [])])
      assert result.error.status == 401
      refute result.error.message =~ "value-"
      assert result.error.message =~ "withheld"
    end

    test "a failure with no secret read keeps its message", %{tenant: t} do
      source = """
      local v = store.get("plain", "partner")
      error("rejected " .. v)
      """

      result = run(t, [script("s", source, [])])
      assert result.error.message =~ "rejected visible"
    end
  end

  describe "a record script that reads a secret store" do
    @records_context %{
      pipeline_id: "00000000-0000-0000-0000-000000000001",
      pipeline_name: "records",
      step: 0,
      phase: :response_body,
      content_type: "application/json"
    }

    defp records_opts(source, extra \\ %{}),
      do:
        ScriptStep.init!(
          Map.merge(
            %{"direction" => "response", "language" => "lua", "source" => source},
            extra
          )
        )

    test "held: the body it returns is marked secret", %{tenant: t} do
      source = """
      function each(r)
        return obj("id", r.id, "token", store.get("tokens", "partner"))
      end
      """

      context = Map.put(@records_context, :tenant_id, t)

      assert {:ok, out, summary} =
               ScriptStep.run(~s([{"id":1}]), records_opts(source), context)

      assert out =~ @secret
      assert summary.secret_outputs
      assert summary.header_outputs["body"] == StepVars.secret_mark()
    end

    test "held: a read in the first record still marks the body past a state reset",
         %{tenant: t} do
      # The state goes back to the one after setup every so many records
      # (`Lua.records_per_reset/0`); what was read before it goes along.
      source = """
      function each(r)
        if r.id == 1 then return obj("id", r.id, "token", store.get("tokens", "partner")) end
        return obj("id", r.id)
      end
      """

      count = Lua.records_per_reset() + 5
      body = "[" <> Enum.map_join(1..count, ",", &~s({"id":#{&1}})) <> "]"
      context = Map.put(@records_context, :tenant_id, t)

      assert {:ok, out, summary} = ScriptStep.run(body, records_opts(source), context)
      assert out =~ @secret
      assert summary.secret_outputs
      assert summary.header_outputs["body"] == StepVars.secret_mark()
    end

    test "a Full body map run per record marks a read as the script run whole does",
         %{tenant: t} do
      # `Script.AutoStream`: the read in the first record still marks the
      # body after the state resets, and the step's record is the same.
      source = """
      return json.encode(map(json.decode(res.body), function(r)
        if r.id == 1 then return obj("id", r.id, "token", store.get("tokens", "partner")) end
        return obj("id", r.id)
      end))
      """

      opts = records_opts(source)
      assert opts.auto_stream
      count = Lua.records_per_reset() + 5
      body = "[" <> Enum.map_join(1..count, ",", &~s({"id":#{&1}})) <> "]"
      context = Map.put(@records_context, :tenant_id, t)

      assert {:ok, out, summary} = ScriptStep.run(body, opts, context)
      assert out =~ @secret
      assert summary.secret_outputs
      assert summary.header_outputs["body"] == StepVars.secret_mark()

      assert {:ok, ^out, whole} = ScriptStep.run(body, %{opts | auto_stream: nil}, context)
      assert Map.delete(whole, :time_us) == Map.delete(summary, :time_us)
    end

    test "held: a read in tail is seen too", %{tenant: t} do
      source = """
      stream { from = "items" }
      function each(r) return r end
      function tail(t, stats) return obj("token", store.get("tokens", "partner")) end
      """

      context = Map.put(@records_context, :tenant_id, t)

      assert {:ok, out, summary} =
               ScriptStep.run(~s({"items":[{"id":1}],"after":1}), records_opts(source), context)

      assert out =~ @secret
      assert summary.header_outputs["body"] == StepVars.secret_mark()
    end

    test "held: an error after the read withholds its message", %{tenant: t} do
      source = """
      function each(r)
        error("bad " .. store.get("tokens", "partner"))
      end
      """

      context = Map.put(@records_context, :tenant_id, t)

      {result, log} =
        with_log(fn -> ScriptStep.run(~s([{"id":1}]), records_opts(source), context) end)

      assert {:error, :script_error, message} = result
      refute message =~ @secret
      assert message =~ "line 2"
      refute log =~ @secret
    end

    test "held: tail failing after a read withholds its message", %{tenant: t} do
      source = """
      stream { from = "items" }
      function each(r) return r end
      function tail(t, stats)
        error("bad " .. store.get("tokens", "partner"))
      end
      """

      context = Map.put(@records_context, :tenant_id, t)

      {result, log} =
        with_log(fn ->
          ScriptStep.run(~s({"items":[{"id":1}],"after":1}), records_opts(source), context)
        end)

      assert {:error, :script_error, message} = result
      refute message =~ @secret
      assert message =~ "line 4"
      refute log =~ @secret
    end

    test "streamed: an error after the read withholds its message", %{tenant: t} do
      source = """
      function each(r)
        if r.bad then error("bad " .. store.get("tokens", "partner")) end
        return r
      end
      """

      context = Map.put(@records_context, :tenant_id, t)
      {:ok, _first, state} = ScriptStep.stream_init(records_opts(source), context)

      {result, log} =
        with_log(fn ->
          with {:ok, _out, state} <- CallAdapter.stream_chunk(~s([{"ok":1},{"bad":true}]), state),
               do: CallAdapter.stream_finish(state)
        end)

      assert {:error, :script_error, message} = result
      refute message =~ @secret
      assert message =~ "line 2"
      refute log =~ @secret
    end
  end

  describe "a value read from a secret store that the proxy cannot encode" do
    @bytes_context %{
      pipeline_id: "00000000-0000-0000-0000-000000000001",
      pipeline_name: "records",
      step: 0,
      phase: :response_body,
      content_type: "application/json"
    }

    # The secret's bytes as `inspect/1` writes a binary that is not UTF-8.
    defp quoted_bytes, do: @secret |> :binary.bin_to_list() |> Enum.take(6) |> Enum.join(", ")

    defp refute_quoted(term, log) do
      text = inspect(term, limit: :infinity, printable_limit: :infinity) <> log
      refute text =~ @secret
      refute text =~ quoted_bytes()
    end

    test "held: each returning it with a byte that is not UTF-8", %{tenant: t} do
      source = """
      function each(r)
        return obj("t", store.get("tokens", "partner") .. "\\255")
      end
      """

      context = Map.put(@bytes_context, :tenant_id, t)

      {result, log} =
        with_log(fn -> ScriptStep.run(~s([{"id":1}]), records_opts(source), context) end)

      assert {:error, :invalid_result, message} = result
      assert message =~ "invalid byte 0xFF"
      refute_quoted(result, log)
    end

    test "streamed: each returning it with a byte that is not UTF-8", %{tenant: t} do
      source = """
      function each(r)
        return obj("t", store.get("tokens", "partner") .. "\\255")
      end
      """

      context = Map.put(@bytes_context, :tenant_id, t)
      {:ok, _first, state} = ScriptStep.stream_init(records_opts(source), context)

      {result, log} =
        with_log(fn ->
          with {:ok, _out, state} <- CallAdapter.stream_chunk(~s([{"id":1}]), state),
               do: CallAdapter.stream_finish(state)
        end)

      assert {:error, :invalid_result, _message} = result
      refute_quoted(result, log)
    end

    test "held and streamed: tail returning it fails the step, quoting nothing", %{tenant: t} do
      source = """
      stream { from = "items" }
      function each(r) return r end
      function tail(o, stats) return obj("t", store.get("tokens", "partner") .. "\\255") end
      """

      body = ~s({"items":[{"id":1}],"after":1})
      context = Map.put(@bytes_context, :tenant_id, t)

      {held, log} = with_log(fn -> ScriptStep.run(body, records_opts(source), context) end)
      assert {:error, :invalid_result, message} = held
      assert message =~ "tail returned what JSON cannot hold"
      refute_quoted(held, log)

      {:ok, _first, state} = ScriptStep.stream_init(records_opts(source), context)

      {streamed, log} =
        with_log(fn ->
          with {:ok, _out, state} <- CallAdapter.stream_chunk(body, state),
               do: CallAdapter.stream_finish(state)
        end)

      assert {:error, :invalid_result, _message} = streamed
      refute_quoted(streamed, log)
    end

    test "head returning it fails the step, quoting nothing", %{tenant: t} do
      source = """
      stream { from = "items" }
      function each(r) return r end
      function head(o) return obj("t", store.get("tokens", "partner") .. "\\255") end
      """

      context = Map.put(@bytes_context, :tenant_id, t)

      {held, log} =
        with_log(fn ->
          ScriptStep.run(~s({"before":1,"items":[{"id":1}]}), records_opts(source), context)
        end)

      assert {:error, :invalid_result, message} = held
      assert message =~ "head returned what JSON cannot hold"
      refute_quoted(held, log)
    end

    test "without a secret read the message still quotes the string", %{tenant: t} do
      source = """
      stream { from = "items" }
      function each(r) return r end
      function tail(o, stats) return obj("t", "plain\\255") end
      """

      context = Map.put(@bytes_context, :tenant_id, t)

      assert {:error, :invalid_result, message} =
               ScriptStep.run(~s({"items":[{"id":1}],"after":1}), records_opts(source), context)

      assert message =~ "invalid byte 0xFF in <<112, 108, 97, 105, 110, 255>>"
    end
  end

  describe "a pipeline.call after a secret store read" do
    test "the called pipeline's failure is scrubbed of what the script read", %{tenant: t} do
      source = """
      local v = store.get("tokens", "partner")
      return pipeline.call(v)
      """

      {result, log} =
        with_log(fn ->
          pipeline =
            %{id: "p", name: "p", tenant_id: t}
            |> Map.merge(
              Runner.prepare(
                %{
                  on_receive: [
                    script("s", source, [row("body", %{"in" => "vars", "name" => "v"})])
                  ]
                },
                %{tenant_id: t, pipeline_id: "p"}
              )
            )

          Runner.run_request(pipeline, @request)
        end)

      assert result.error.type == "not_found"
      assert result.error.message =~ StepVars.secret_placeholder()
      refute inspect(result.error) =~ @secret
      refute inspect(recorded(result, t), limit: :infinity, printable_limit: :infinity) =~ @secret
      refute log =~ @secret
    end
  end
end
