defmodule Alternera.Pipelines.RunnerJsonDocSetTest do
  @moduledoc """
  Set steps that read paths out of one body, as a pipeline writes them:
  the body is scanned once for all of them (`JsonIndex.finish/1` counted by a
  call trace), whether the first step builds the document (`auto`) or the
  runner does before it (`always`). A Set step hands back its scratch,
  whose view holds a spooled body as read for it; the body after it is
  still the file it was (`Runner`'s `body_after/4`). A Set step reads a
  spooled body only at paths, so it gets the file's handle and never
  reads the whole file (`Runner`'s `handed?/3`).
  """
  # async: false — counts calls with a global call trace, which other
  # tests' scans would add to. (A trace session of the test's own, with a
  # sequential-trace label to tell its calls apart, made the module async
  # but stalled a concurrent fake-agent turn for its whole timeout: setting
  # a call trace pattern while other tests run is not safe.)
  use ExUnit.Case, async: false

  alias Alternera.Pipelines.Runner
  alias Alternera.Plugin.Body
  alias Alternera.Plugin.JsonIndex

  defp set_step(n, kind, path \\ nil) do
    settings = %{
      "direction" => "request",
      "values" => [
        %{
          "to" => %{"in" => "vars", "name" => "v#{n}"},
          "from" => %{"in" => kind, "path" => path || "#{n}.id"},
          "default" => ""
        }
      ]
    }

    step =
      Runner.prepare_with(Alternera.Plugins.Set, settings, "on_receive/#{n}", %{
        pipeline_name: "Docs"
      })

    %{step | id: "set-#{n}"}
  end

  defp write_step(path, value) do
    settings = %{
      "direction" => "request",
      "values" => [%{"to" => %{"in" => "request_body", "path" => path}, "value" => value}]
    }

    step =
      Runner.prepare_with(Alternera.Plugins.Set, settings, "on_receive/w", %{
        pipeline_name: "Docs"
      })

    %{step | id: "set-w"}
  end

  defp transform_step(actions) do
    settings = %{"direction" => "request", "actions" => actions}

    step =
      Runner.prepare_with(Alternera.Plugins.Transform, settings, "on_receive/t", %{
        pipeline_name: "Docs"
      })

    %{step | id: "transform-t"}
  end

  defp read_step(path), do: %{set_step(0, "request_body", path) | id: "set-r"}

  defp body,
    do: Jason.encode!(for i <- 0..2_000, do: %{"id" => i, "pad" => String.duplicate("x", 64)})

  # A scan of a whole text ends in `JsonIndex.finish/1`; the fragment an
  # edit inserts is indexed without one (`JsonIndex.entries_of/3`).
  defp scans(fun), do: calls({JsonIndex, :finish, 1}, fun)

  defp calls({module, name, _arity} = mfa, fun) do
    :erlang.trace_pattern(mfa, true, [:local])
    :erlang.trace(:all, true, [:call, {:tracer, self()}])

    try do
      result = fun.()
      :erlang.trace(:all, false, [:call])
      # Every trace message of the calls made so far is in the mailbox once
      # this arrives, so the count needs no quiet window after it.
      delivered = :erlang.trace_delivered(:all)
      assert_receive {:trace_delivered, :all, ^delivered}, 5_000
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
      0 -> n
    end
  end

  defp spooled do
    path = Path.join(System.tmp_dir!(), "json-doc-set-#{System.unique_integer([:positive])}")
    File.write!(path, body())
    on_exit(fn -> File.rm(path) end)
    {:file, path, File.stat!(path).size}
  end

  defp run(body, index, before \\ []) do
    pipeline = %{
      id: "00000000-0000-0000-0000-0000000000de",
      name: "Docs",
      tenant_id: nil,
      on_receive: before ++ for(n <- [0, 50, 99, 1000], do: set_step(n, "request_body"))
    }

    pipeline = Map.merge(pipeline, index)
    Runner.run_body([pipeline], :request_body, body, "application/json", Runner.exchange(nil))
  end

  for {name, index} <- [auto: %{}, always: %{request_body_index: "always"}] do
    test "four Set steps scan the body once (#{name})" do
      {result, scans} = scans(fn -> run(body(), unquote(Macro.escape(index))) end)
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

  for {name, index} <- [auto: %{}, always: %{request_body_index: "always"}] do
    test "Set steps that read a spooled body at paths never read the whole file (#{name})" do
      handle = spooled()

      {result, reads} =
        calls({Body, :read, 1}, fn -> run(handle, unquote(Macro.escape(index))) end)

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

  test "a Set step that writes a body field hands the steps after it the edited document" do
    text = " " <> body()
    {result, scans} = scans(fn -> run(text, %{}, [write_step("50.id", "changed")]) end)
    assert result.status == :cont
    # The write scanned the body; the four reads after it used its document.
    assert scans == 1

    # Only the field's bytes changed; the leading space is still there.
    assert result.body == String.replace(text, ~s({"id":50,), ~s({"id":"changed",))
  end

  # A Transform step edits the body through the document the runner keeps
  # for it, and hands the edited one on: the body is scanned once, by
  # whichever step reads it first.
  for {name, first} <- [read_first: true, transform_first: false] do
    test "a Transform step edits through the kept document and hands it on (#{name})" do
      text = ~s({"x":1,"items":) <> body() <> "}"
      edit = transform_step([%{"action" => "json_set", "field" => "x", "value" => "2"}])
      before = if unquote(first), do: [read_step("items.0.id"), edit], else: [edit]

      {result, scans} = scans(fn -> run(text, %{}, before) end)
      assert result.status == :cont
      assert scans == 1
      assert result.body == String.replace(text, ~s({"x":1,), ~s({"x":2,))
    end
  end

  test "a Transform step remembers that a body is not JSON" do
    not_json = "{" <> String.duplicate("x", 70_000)

    edit =
      transform_step([
        %{"action" => "json_set", "field" => "a", "value" => "1"},
        %{"action" => "json_remove", "field" => "b"}
      ])

    {result, scans} = scans(fn -> run(not_json, %{}, [edit]) end)
    assert result.status == :cont
    # The transform's first action scans; its second and the four reads after it do not.
    assert scans == 1
  end
end
