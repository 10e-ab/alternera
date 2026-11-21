defmodule AlterneraProxy.Pipelines.RunnerSettleBodyTest do
  @moduledoc """
  A body a step leaves in memory over the spool threshold is written out
  to a file of the runner's own when the phase spools (`Runner.run_body/6`'s
  `spool:`, `settle_body/3`): the steps after it read the file through the
  step's document, never a stamped secret reference goes into such a file,
  a full disk budget fails the step, and every file the runner made but
  the result does not carry is gone when the phase ends. A body held in a
  file that a step reads and writes only at paths is edited over the file,
  never read whole, and the edit is written out the same way.
  """
  # async: false — the body storage directory is global config
  # (`BodySpoolHelpers.spool_storage/0`), and the scan count is a global
  # call trace.
  use ExUnit.Case, async: false

  import AlterneraProxy.BodySpoolHelpers

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.WireSecrets
  alias AlterneraProxy.Plugin.Body
  alias AlterneraProxy.Plugin.JsonIndex
  alias AlterneraProxy.Proxy.BodySpool
  alias AlterneraProxy.Proxy.HeldDiskBudget

  @threshold 1_000

  setup do
    storage = spool_storage()
    name = :"settle_budget_#{System.unique_integer([:positive])}"
    start_supervised!({HeldDiskBudget, name: name, limit_bytes: 100_000_000})
    Map.put(storage, :budget, name)
  end

  defp set_step(id, values) do
    settings = %{"direction" => "request", "values" => values}

    step =
      Runner.prepare_with(AlterneraProxy.Plugins.Set, settings, "on_receive/#{id}", %{
        pipeline_name: "Settle"
      })

    %{step | id: id}
  end

  defp write_step(id, path, value),
    do: set_step(id, [%{"to" => %{"in" => "request_body", "path" => path}, "value" => value}])

  defp read_step(id, path) do
    set_step(id, [
      %{
        "to" => %{"in" => "vars", "name" => id},
        "from" => %{"in" => "request_body", "path" => path},
        "default" => ""
      }
    ])
  end

  defp body(extra \\ ""),
    do:
      Jason.encode!(
        for i <- 0..2_000, do: %{"id" => i, "pad" => String.duplicate("x", 64) <> extra}
      )

  defp spool_opts(budget) do
    [
      exchange_id: Uniq.UUID.uuid7(),
      side: :request,
      threshold: @threshold,
      tenant_id: nil,
      url: "settle.test/orders",
      content_type: "application/json",
      disk_budget: budget
    ]
  end

  defp run(body, steps, opts, exchange \\ Runner.exchange(nil)) do
    pipeline = %{
      id: "00000000-0000-0000-0000-0000000000se",
      name: "Settle",
      tenant_id: nil,
      on_receive: steps
    }

    Runner.run_body([pipeline], :request_body, body, "application/json", exchange, opts)
  end

  defp scans(fun), do: calls({JsonIndex, :finish, 1}, fun)

  # How often `mfa` was called, in any process, while `fun` ran.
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

  test "a step's edit over the threshold goes on as a file the steps after read through its document",
       %{scratch: scratch, budget: budget} do
    text = body()
    steps = [write_step("w", "50.id", "changed"), read_step("r", "1000.id")]

    {result, scans} = scans(fn -> run(Body.wrap(text), steps, spool: spool_opts(budget)) end)

    assert result.status == :cont
    assert {:file, path, size} = result.body
    assert File.read!(path) == String.replace(text, ~s({"id":50,), ~s({"id":"changed",))
    assert size == File.stat!(path).size
    assert Path.basename(path) =~ ~r/-held-request-edited-\d+_/
    assert AlterneraProxy.BodyStorage.held_file?(path)
    # The write scanned the body; the read after it used its document,
    # now over the file.
    assert scans == 1
    assert result.exchange.vars["r"] == 1000
    assert HeldDiskBudget.stats(budget).held_bytes == size

    BodySpool.release_body(result.body, budget)
    assert held_files(scratch) == []
  end

  test "a body under the threshold, or a phase without spool options, stays in memory",
       %{scratch: scratch, budget: budget} do
    small = ~s({"a":1})
    opts = spool_opts(budget)

    result = run(Body.wrap(small), [write_step("w", "a", "2")], spool: opts)
    assert result.body == {:inline, ~s({"a":"2"})}

    result = run(Body.wrap(body()), [write_step("w", "50.id", "changed")], [])
    assert {:inline, _} = result.body
    assert held_files(scratch) == []
  end

  test "a body given as a binary comes back as one, and its file is gone",
       %{scratch: scratch, budget: budget} do
    result = run(body(), [write_step("w", "50.id", "changed")], spool: spool_opts(budget))
    assert is_binary(result.body)
    assert result.body =~ ~s({"id":"changed",)
    assert held_files(scratch) == []
    assert HeldDiskBudget.stats(budget).held_bytes == 0
  end

  test "an edit superseded by a later one leaves only the result's file",
       %{scratch: scratch, budget: budget} do
    steps = [write_step("w1", "50.id", "one"), write_step("w2", "60.id", "two")]
    result = run(Body.wrap(body()), steps, spool: spool_opts(budget))

    assert {:file, path, _size} = result.body
    assert held_files(scratch) == [path]
    text = File.read!(path)
    assert text =~ ~s({"id":"one",) and text =~ ~s({"id":"two",)

    BodySpool.release_body(result.body, budget)
    assert HeldDiskBudget.stats(budget).held_bytes == 0
  end

  test "a replaced edit's file goes when the next one is written, not at the phase's end",
       %{scratch: scratch} do
    text = body()
    # Room for two copies of the body on disk (the new file is written
    # before the one it replaces goes), not for the three files three
    # edits would leave if each waited for the phase's end.
    name = :"settle_two_#{System.unique_integer([:positive])}"
    limit = 2 * byte_size(text) + div(byte_size(text), 2)
    start_supervised!({HeldDiskBudget, name: name, limit_bytes: limit}, id: name)

    steps = for n <- 1..3, do: write_step("w#{n}", "#{n * 10}.id", "v#{n}")
    result = run(Body.wrap(text), steps, spool: spool_opts(name))

    assert result.status == :cont
    assert {:file, path, size} = result.body
    assert held_files(scratch) == [path]
    assert HeldDiskBudget.stats(name).held_bytes == size
    BodySpool.release_body(result.body, name)
  end

  test "a body over the cap in a pipeline that bypasses is not written out",
       %{scratch: scratch, budget: budget} do
    pipeline = %{
      id: "00000000-0000-0000-0000-0000000000sf",
      name: "Settle",
      tenant_id: nil,
      over_limit: "bypass",
      on_receive: [write_step("w", "50.id", String.duplicate("y", 5_000))]
    }

    text = body()
    cap = byte_size(text) + 100

    result =
      Runner.run_body([pipeline], :request_body, Body.wrap(text), "application/json", nil,
        spool: spool_opts(budget),
        cap: cap
      )

    assert result.status == :cont
    assert {:inline, bytes} = result.body
    assert byte_size(bytes) > cap
    assert held_files(scratch) == []
  end

  test "a For each iteration's file goes when the iteration ends",
       %{scratch: scratch} do
    tenant = "tenant-#{System.unique_integer([:positive])}"
    on_exit(fn -> :ets.delete(:pipelines_cache, {tenant, :pipelines}) end)

    write = %{
      "id" => "w",
      "plugin" => "set",
      "settings" => %{
        "direction" => "request",
        "values" => [
          %{"to" => %{"in" => "request_body", "path" => "0.pad"}, "value" => "${input.item}"}
        ]
      }
    }

    callee = %{
      id: "each",
      name: "each",
      tenant_id: tenant,
      enabled: true,
      before: [],
      implementation: [
        write,
        %{"id" => "r", "plugin" => "return", "settings" => %{"value" => "ok"}}
      ],
      after: [],
      on_error: []
    }

    :ets.insert(:pipelines_cache, {{tenant, :pipelines}, [callee]})

    loop = %{
      "id" => "loop",
      "type" => "for_each",
      "settings" => %{
        "pipeline_id" => "each",
        "each" => %{"in" => "request_body", "path" => "0.tags"}
      }
    }

    text =
      Jason.encode!([
        %{"id" => 0, "tags" => ["a", "b", "c"], "pad" => ""} | Jason.decode!(body())
      ])

    caller =
      %{id: "caller", name: "caller", tenant_id: tenant}
      |> Map.merge(
        Runner.prepare(%{on_receive: [loop]}, %{tenant_id: tenant, pipeline_id: "caller"})
      )

    # Room for one iteration's file and a half: three iterations each
    # keeping theirs until the phase's end would not fit.
    name = :"settle_loop_#{System.unique_integer([:positive])}"
    limit = byte_size(text) + div(byte_size(text), 2)
    start_supervised!({HeldDiskBudget, name: name, limit_bytes: limit}, id: name)

    exchange = Runner.exchange(nil)

    result =
      Runner.run_body([caller], :request_body, Body.wrap(text), "application/json", exchange,
        spool: spool_opts(name)
      )

    assert result.status == :cont
    entry = Enum.find(List.flatten(result.outcomes), &(&1.id == "loop"))
    assert entry.summary.items == 3
    # Each iteration wrote a file of its own; an iteration's message is
    # dropped, so the body goes on as it came, and no file is left.
    assert result.body == {:inline, text}
    assert held_files(scratch) == []
    assert HeldDiskBudget.stats(name).held_bytes == 0
  end

  describe "secrets" do
    test "an exchange that holds no stamp spools without a search",
         %{budget: budget} do
      # A mark the client wrote is not a stamp: no step had the token.
      text = body("{{secret.API_KEY}}")
      result = run(Body.wrap(text), [write_step("w", "50.id", "c")], spool: spool_opts(budget))
      assert {:file, _path, _size} = result.body
      BodySpool.release_body(result.body, budget)
    end

    test "in an exchange that holds a stamp, a body with a mark stays in memory",
         %{scratch: scratch, budget: budget} do
      exchange = Map.put(Runner.exchange(nil), :secrets, [:request_headers])
      text = body("{{secret.API_KEY.#{WireSecrets.new_token()}}}")

      result =
        run(
          Body.wrap(text),
          [write_step("w", "50.id", "c")],
          [spool: spool_opts(budget)],
          exchange
        )

      assert {:inline, bytes} = result.body
      assert WireSecrets.may_hold_stamp?(bytes)
      assert held_files(scratch) == []
    end

    test "in an exchange that holds a stamp, a body without a mark is spooled",
         %{budget: budget} do
      exchange = Map.put(Runner.exchange(nil), :secrets, [:request_headers])

      result =
        run(
          Body.wrap(body()),
          [write_step("w", "50.id", "c")],
          [spool: spool_opts(budget)],
          exchange
        )

      assert {:file, path, _size} = result.body
      refute WireSecrets.may_hold_stamp?(File.read!(path))
      BodySpool.release_body(result.body, budget)
    end

    test "the marks searched are the raw and the percent-encoded ones" do
      for mark <- ["{{secret.", "%7B%7Bsecret.", "%7b%7bsecret."] do
        assert WireSecrets.may_hold_stamp?("abc" <> mark <> "X.tok}}")
      end

      refute WireSecrets.may_hold_stamp?("{{vars.secret}} secret.")
    end

    test "a mark split across chunks is found as the text passes" do
      text = "abc{{secret.X.tok}}def"

      for cut <- 0..byte_size(text) do
        <<first::binary-size(^cut), rest::binary>> = text
        assert stream_marked?([first, rest]), "cut at #{cut}"
      end

      refute stream_marked?(["{{vars.", "secret}} sec", "ret."])
    end
  end

  defp stream_marked?(chunks) do
    Enum.reduce_while(chunks, <<>>, fn chunk, carry ->
      case WireSecrets.scan_stamp(carry, chunk) do
        :marked -> {:halt, :marked}
        {:clean, carry} -> {:cont, carry}
      end
    end) == :marked
  end

  describe "a body held in a file" do
    setup do
      dir = Path.join(System.tmp_dir!(), "settle_in_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      %{input: dir}
    end

    defp file_of(dir, text) do
      path = Path.join(dir, "client-#{System.unique_integer([:positive])}")
      File.write!(path, text)
      {:file, path, byte_size(text)}
    end

    defp edited(text, n, value),
      do: String.replace(text, ~s({"id":#{n},), ~s({"id":#{Jason.encode!(value)},), global: false)

    test "a path write edits it over the file, never read whole, and goes on as a new file",
         %{scratch: scratch, budget: budget, input: input} do
      text = body()
      file = file_of(input, text)
      steps = [write_step("w1", "50.id", "one"), write_step("w2", "60.id", "two")]
      steps = steps ++ [read_step("r", "60.id")]

      {{result, scans}, reads} =
        calls({Body, :read, 1}, fn ->
          scans(fn -> run(file, steps, spool: spool_opts(budget)) end)
        end)

      assert result.status == :cont
      assert {:file, path, size} = result.body
      assert File.read!(path) == text |> edited(50, "one") |> edited(60, "two")
      assert Path.basename(path) =~ "-held-request-edited-"
      # One scan, of the client's file for the first write; the second
      # write and the read go through the document the first left.
      assert scans == 1
      assert reads == 0
      assert result.exchange.vars["r"] == "two"
      # The first edit's file went when the second replaced it; the
      # client's file is the codec's and stays.
      assert held_files(scratch) == [path]
      assert File.read!(elem(file, 1)) == text
      assert HeldDiskBudget.stats(budget).held_bytes == size

      BodySpool.release_body(result.body, budget)
    end

    test "the runner's own writes edit it over the file too",
         %{budget: budget, input: input} do
      text = body()
      # A Content-Type row after the body's: the step's scratch refuses
      # it, so the step hands back its writes, which the runner writes
      # onto its own view of the handle.
      step =
        set_step("w", [
          %{"to" => %{"in" => "request_body", "path" => "50.id"}, "value" => "c"},
          %{
            "to" => %{"in" => "request_headers", "name" => "content-type"},
            "value" => "application/json"
          }
        ])

      {result, reads} =
        calls({Body, :read, 1}, fn ->
          run(file_of(input, text), [step], spool: spool_opts(budget))
        end)

      assert result.status == :cont
      assert {:file, path, _size} = result.body
      assert File.read!(path) == edited(text, 50, "c")
      assert reads == 0
      BodySpool.release_body(result.body, budget)
    end

    test "a Call's To row edits it over the file", %{budget: budget, input: input} do
      tenant = "tenant-#{System.unique_integer([:positive])}"
      on_exit(fn -> :ets.delete(:pipelines_cache, {tenant, :pipelines}) end)

      callee = %{
        id: "callee",
        name: "callee",
        tenant_id: tenant,
        enabled: true,
        before: [],
        # The read places the callee's steps in the body phase.
        implementation: [
          %{
            "id" => "read",
            "plugin" => "set",
            "settings" => %{
              "direction" => "request",
              "values" => [
                %{
                  "to" => %{"in" => "vars", "name" => "first"},
                  "from" => %{"in" => "request_body", "path" => "0.id"}
                }
              ]
            }
          },
          %{"id" => "r", "plugin" => "return", "settings" => %{"value" => "ok"}}
        ],
        after: [],
        on_error: []
      }

      :ets.insert(:pipelines_cache, {{tenant, :pipelines}, [callee]})

      call = %{
        "id" => "call",
        "plugin" => "call",
        "settings" => %{
          "pipeline_id" => "callee",
          "targets" => [
            %{"output" => "body", "to" => %{"in" => "request_body", "path" => "50.id"}}
          ]
        }
      }

      caller =
        %{id: "caller", name: "caller", tenant_id: tenant}
        |> Map.merge(
          Runner.prepare(%{on_receive: [call]}, %{tenant_id: tenant, pipeline_id: "caller"})
        )

      text = body()

      {result, reads} =
        calls({Body, :read, 1}, fn ->
          Runner.run_body(
            [caller],
            :request_body,
            file_of(input, text),
            "application/json",
            Runner.exchange(nil),
            spool: spool_opts(budget)
          )
        end)

      assert result.status == :cont
      assert {:file, path, _size} = result.body
      assert File.read!(path) == edited(text, 50, "ok")
      assert reads == 0
      BodySpool.release_body(result.body, budget)
    end

    test "with a stamp's mark in an exchange that holds one, it goes on in memory",
         %{scratch: scratch, budget: budget, input: input} do
      exchange = Map.put(Runner.exchange(nil), :secrets, [:request_headers])
      stamp = "{{secret.API_KEY.#{WireSecrets.new_token()}}}"
      text = body()

      result =
        run(
          file_of(input, text),
          [write_step("w", "50.id", stamp)],
          [spool: spool_opts(budget)],
          exchange
        )

      assert result.body == {:inline, edited(text, 50, stamp)}
      assert held_files(scratch) == []
    end

    test "a mark the file held, in an exchange that holds a stamp, keeps it in memory",
         %{scratch: scratch, budget: budget, input: input} do
      exchange = Map.put(Runner.exchange(nil), :secrets, [:request_headers])
      text = body("{{secret.API_KEY.#{WireSecrets.new_token()}}}")

      result =
        run(
          file_of(input, text),
          [write_step("w", "50.id", "c")],
          [spool: spool_opts(budget)],
          exchange
        )

      assert {:inline, bytes} = result.body
      assert bytes == edited(text, 50, "c")
      assert held_files(scratch) == []
    end

    test "a full disk budget fails the step and leaves the client's file",
         %{scratch: scratch, input: input} do
      name = :"settle_full_file_#{System.unique_integer([:positive])}"
      start_supervised!({HeldDiskBudget, name: name, limit_bytes: 100}, id: name)
      file = file_of(input, body())

      result = run(file, [write_step("w", "50.id", "changed")], spool: spool_opts(name))

      assert [[%{outcome: :failed, error_type: "body_unavailable"}]] = result.outcomes
      assert result.body == file
      assert held_files(scratch) == []
    end

    test "without spool options the edit is read into memory",
         %{scratch: scratch, input: input} do
      text = body()
      result = run(file_of(input, text), [write_step("w", "50.id", "c")], [])
      assert result.body == {:inline, edited(text, 50, "c")}
      assert held_files(scratch) == []
    end
  end

  test "a full disk budget fails the step and leaves the body as it was",
       %{scratch: scratch} do
    name = :"settle_full_#{System.unique_integer([:positive])}"
    start_supervised!({HeldDiskBudget, name: name, limit_bytes: 100}, id: name)
    text = body()

    result =
      run(Body.wrap(text), [write_step("w", "50.id", "changed")], spool: spool_opts(name))

    assert result.status != :cont
    assert [[outcome]] = result.outcomes
    assert outcome.outcome == :failed
    assert outcome.error_type == "body_unavailable"
    assert outcome.error =~ "could not be written to disk"
    # The answer a hold that cannot spool gives: 503 with Retry-After.
    assert %{status: 503, headers: headers} = result.exchange.stop.fail_closed_answer
    assert {"Retry-After", "2"} in headers
    assert result.body == {:inline, text}
    assert held_files(scratch) == []
    assert HeldDiskBudget.stats(name).held_bytes == 0
  end
end
