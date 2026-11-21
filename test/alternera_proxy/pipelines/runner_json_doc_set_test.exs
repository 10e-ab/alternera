defmodule AlterneraProxy.Pipelines.RunnerJsonDocSetTest do
  @moduledoc """
  Set steps that read paths out of one body, as a pipeline writes them:
  the body is scanned once for all of them (`JsonIndex.new/1` counted by a
  call trace), whether the first step builds the document (`auto`) or the
  runner does before it (`always`). A Set step hands back its scratch,
  whose view holds a spooled body as read for it; the body after it is
  still the file it was (`Runner`'s `body_after/4`). A Set step reads a
  spooled body only at paths, so it gets the file's handle and never
  reads the whole file (`Runner`'s `handed?/3`).
  """
  # async: false — counts calls with a global call trace, which other
  # tests' scans would add to.
  use ExUnit.Case, async: false

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Plugin.Body
  alias AlterneraProxy.Plugin.JsonIndex

  defp set_step(n, kind) do
    settings = %{
      "direction" => "request",
      "values" => [
        %{
          "to" => %{"in" => "vars", "name" => "v#{n}"},
          "from" => %{"in" => kind, "path" => "#{n}.id"},
          "default" => ""
        }
      ]
    }

    step =
      Runner.prepare_with(AlterneraProxy.Plugins.Set, settings, "on_receive/#{n}", %{
        pipeline_name: "Docs"
      })

    %{step | id: "set-#{n}"}
  end

  defp body,
    do: Jason.encode!(for i <- 0..2_000, do: %{"id" => i, "pad" => String.duplicate("x", 64)})

  defp scans(fun), do: calls({JsonIndex, :new, 1}, fun)

  defp calls({module, name, _arity} = mfa, fun) do
    :erlang.trace_pattern(mfa, true, [:local])
    :erlang.trace(:all, true, [:call, {:tracer, self()}])

    try do
      result = fun.()
      :erlang.trace(:all, false, [:call])
      {result, count_calls(module, name, 0)}
    after
      :erlang.trace(:all, false, [:call])
      :erlang.trace_pattern(mfa, false, [:local])
    end
  end

  defp count_calls(module, name, n) do
    receive do
      {:trace, _pid, :call, {^module, ^name, _}} -> count_calls(module, name, n + 1)
    after
      200 -> n
    end
  end

  defp spooled do
    path = Path.join(System.tmp_dir!(), "json-doc-set-#{System.unique_integer([:positive])}")
    File.write!(path, body())
    on_exit(fn -> File.rm(path) end)
    {:file, path, File.stat!(path).size}
  end

  defp run(body, directives) do
    pipeline = %{
      id: "00000000-0000-0000-0000-0000000000de",
      name: "Docs",
      tenant_id: nil,
      on_receive: for(n <- [0, 50, 99, 1000], do: set_step(n, "request_body"))
    }

    exchange = Map.put(Runner.exchange(nil), :directives, directives)
    Runner.run_body([pipeline], :request_body, body, "application/json", exchange)
  end

  for {name, directives} <- [auto: %{}, always: %{request_body_index: :always}] do
    test "four Set steps scan the body once (#{name})" do
      {result, scans} = scans(fn -> run(body(), unquote(Macro.escape(directives))) end)
      assert result.status == :cont
      assert scans == 1
    end
  end

  test "four Set steps scan the body once, spooled" do
    handle = spooled()

    {result, scans} = scans(fn -> run(handle, %{}) end)
    # The body no step changed stays on its file.
    assert result.body == handle
    assert result.status == :cont
    assert scans == 1
  end

  for {name, directives} <- [auto: %{}, always: %{request_body_index: :always}] do
    test "Set steps that read a spooled body at paths never read the whole file (#{name})" do
      handle = spooled()

      {result, reads} =
        calls({Body, :read, 1}, fn -> run(handle, unquote(Macro.escape(directives))) end)

      assert result.status == :cont
      assert result.body == handle
      assert reads == 0
    end
  end

  test "a body that is not JSON is scanned once, not once a step (auto)" do
    not_json = "[" <> String.duplicate("x", 70_000)
    {result, scans} = scans(fn -> run(not_json, %{}) end)
    assert result.status == :cont
    assert scans == 1
  end
end
