defmodule Alternera.Pipelines.RunnerSettleBodyTest do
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

  import Alternera.BodySpoolHelpers

  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.WireSecrets
  alias Alternera.Plugin.Body
  alias Alternera.Plugin.JsonIndex
  alias Alternera.Proxy.BodySpool
  alias Alternera.Proxy.HeldBytesBudget
  alias Alternera.Proxy.HeldDiskBudget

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
      Runner.prepare_with(Alternera.Plugins.Set, settings, "on_receive/#{id}", %{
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

  defp suspend_openers do
    receive do
      {:trace, pid, :call, {BodySpool, :open, _args}} ->
        :erlang.suspend_process(pid)
        suspend_openers()
    end
  end

  # How often `mfa` was called, in any process, while `fun` ran.
  defp calls({module, name, _arity} = mfa, fun) do
    :erlang.trace_pattern(mfa, true, [:local])
    :erlang.trace(:all, true, [:call, {:tracer, self()}])

    try do
      result = fun.()
      :erlang.trace(:all, false, [:call])
      # Every trace message of the calls made so far is in the mailbox once
      # this marker is: the count needs no quiet window.
      delivered = :erlang.trace_delivered(:all)

      receive do
        {:trace_delivered, :all, ^delivered} -> :ok
      end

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
    assert Alternera.BodyStorage.held_file?(path)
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

    # Transform's JSON actions alone (`json_doc: true`, `json_doc?/1`):
    # handed the file, edited over it through `Inputs.edit_json/3`.
    test "a Transform of JSON actions edits it over the file",
         %{budget: budget, input: input} do
      text = Jason.encode!(%{"items" => Jason.decode!(body()), "meta" => %{"n" => 1}})
      file = file_of(input, text)

      step =
        Runner.prepare_with(
          Alternera.Plugins.Transform,
          %{
            "direction" => "request",
            "actions" => [
              %{"action" => "json_set", "field" => "meta.n", "value" => "2"},
              %{"action" => "json_rename", "field" => "meta", "to" => "info"}
            ]
          },
          "on_receive/t",
          %{pipeline_name: "Settle"}
        )

      assert step.json_doc?

      {result, reads} =
        calls({Body, :read, 1}, fn ->
          run(file, [%{step | id: "t"}], spool: spool_opts(budget))
        end)

      assert result.status == :cont
      assert {:file, path, _size} = result.body
      assert reads == 0

      assert Jason.decode!(File.read!(path)) ==
               %{"items" => Jason.decode!(body()), "info" => %{"n" => 2}}

      assert File.read!(elem(file, 1)) == text
      BodySpool.release_body(result.body, budget)
    end

    # Map with `each` inside the body (`json_doc?/1`): the array walked an
    # element at a time from the file, the mapped one put in its place over
    # the file.
    test "a Map of an array inside it maps it over the file",
         %{budget: budget, input: input} do
      items = Jason.decode!(body())
      text = Jason.encode!(%{"meta" => %{"n" => 1}, "items" => items})
      file = file_of(input, text)

      step =
        Runner.prepare_with(
          Alternera.Plugins.Map,
          %{
            "direction" => "request",
            "each" => "items",
            "output" => "in_place",
            "fields" => [%{"to" => "key", "from" => "id"}]
          },
          "on_receive/m",
          %{pipeline_name: "Settle"}
        )

      assert step.json_doc?

      {result, reads} =
        calls({Body, :read, 1}, fn ->
          run(file, [%{step | id: "m"}], spool: spool_opts(budget))
        end)

      assert result.status == :cont
      assert {:file, path, _size} = result.body
      assert reads == 0

      assert Jason.decode!(File.read!(path)) ==
               %{"meta" => %{"n" => 1}, "items" => Enum.map(items, &%{"key" => &1["id"]})}

      BodySpool.release_body(result.body, budget)
    end

    # Validate JSON (`json_doc: true`): the schema split over the array's
    # elements, each decoded on its own from the file.
    test "a Validate of it checks it piece by piece from the file",
         %{budget: budget, input: input} do
      validate = fn schema ->
        Runner.prepare_with(
          Alternera.Plugins.Validate,
          %{"direction" => "request", "schema" => schema},
          "on_receive/v",
          %{pipeline_name: "Settle"}
        )
      end

      item = %{
        "type" => "object",
        "required" => ["id"],
        "properties" => %{"id" => %{"type" => "integer", "maximum" => 2000}}
      }

      good = validate.(%{"type" => "array", "items" => item})
      assert good.json_doc?

      {result, reads} =
        calls({Body, :read, 1}, fn ->
          run(file_of(input, body()), [%{good | id: "v"}], spool: spool_opts(budget))
        end)

      assert result.status == :cont
      assert reads == 0
      BodySpool.release_body(result.body, budget)

      bad =
        validate.(%{
          "type" => "array",
          "items" => put_in(item["properties"]["id"]["maximum"], 1999)
        })

      {result, reads} =
        calls({Body, :read, 1}, fn ->
          run(file_of(input, body()), [%{bad | id: "v"}], spool: spool_opts(budget))
        end)

      assert reads == 0
      assert result.status != :cont
      assert inspect(result) =~ "$[2000].id: maximum 1999"

      # A schema it cannot split at the root: the body read whole.
      unique = validate.(%{"type" => "array", "uniqueItems" => true})

      {result, reads} =
        calls({Body, :read, 1}, fn ->
          run(file_of(input, body()), [%{unique | id: "v"}], spool: spool_opts(budget))
        end)

      assert result.status == :cont, inspect(Map.drop(result, [:body]), limit: :infinity)
      assert reads == 1
      BodySpool.release_body(result.body, budget)
    end

    # Validate API definition (`json_doc?/1` when it checks the body): the
    # operation's body schema split over the file the same way.
    defp validate_api_step(schema) do
      definition = %{
        "name" => "Shop",
        "revision" => 1,
        "base_path" => "",
        "operations" => [
          %{
            "method" => "POST",
            "path" => "/orders",
            "parameters" => [],
            "request_body" => %{
              "required" => true,
              "content" => %{"application/json" => schema}
            },
            "responses" => %{}
          }
        ]
      }

      step =
        Runner.prepare_with(
          Alternera.Plugins.ValidateApi,
          %{"direction" => "request", "api_definition" => definition},
          "on_receive/va",
          %{pipeline_name: "Settle"}
        )

      %{step | id: "va"}
    end

    defp post_exchange,
      do:
        Runner.exchange(%{
          id: "exch-va",
          method: "POST",
          host: "h",
          url: "http://h/orders",
          path: "/orders",
          headers: %{"content-type" => "application/json"},
          tenant_id: nil
        })

    defp validate_step(schema) do
      step =
        Runner.prepare_with(
          Alternera.Plugins.Validate,
          %{"direction" => "request", "schema" => schema},
          "on_receive/v",
          %{pipeline_name: "Settle"}
        )

      %{step | id: "v"}
    end

    defp with_budget_limit(limit, fun) do
      before = HeldBytesBudget.set_limit(limit)

      try do
        fun.()
      after
        HeldBytesBudget.set_limit(before)
      end
    end

    # A schema that does not split reads the body whole, claimed: with no
    # room for it the step answers as the application answers its own,
    # and does not crash.
    test "a whole read with no room is refused, not a crash",
         %{budget: budget, input: input} do
      unique = %{"type" => "array", "uniqueItems" => true}

      for {step, exchange} <- [
            {validate_step(unique), Runner.exchange(nil)},
            {validate_api_step(unique), post_exchange()}
          ] do
        result =
          with_budget_limit(1, fn ->
            run(file_of(input, body()), [step], [spool: spool_opts(budget)], exchange)
          end)

        assert result.status == :error
        assert result.error.type == "body_too_large"
        assert result.error.message =~ "could not be checked"
        BodySpool.release_body(result.body, budget)
      end
    end

    test "a Validate API definition reads no body that is not JSON",
         %{budget: budget, input: input} do
      step = validate_api_step(%{"type" => "array"})

      {result, reads} =
        calls({Body, :read, 1}, fn ->
          run(
            file_of(input, "<" <> String.duplicate("x", 5_000) <> ">"),
            [step],
            [spool: spool_opts(budget)],
            post_exchange()
          )
        end)

      assert reads == 0
      assert result.status != :cont
      assert inspect(result) =~ "the request body is not JSON"
    end

    # Map builds the mapped array from the file in a process of its own,
    # the array's size claimed: with no room, refused.
    test "a Map over the file with no room is refused",
         %{budget: budget, input: input} do
      text = Jason.encode!(%{"items" => Jason.decode!(body())})

      step =
        Runner.prepare_with(
          Alternera.Plugins.Map,
          %{
            "direction" => "request",
            "each" => "items",
            "output" => "in_place",
            "fields" => [%{"to" => "key", "from" => "id"}]
          },
          "on_receive/m",
          %{pipeline_name: "Settle"}
        )

      result =
        with_budget_limit(1, fn ->
          run(file_of(input, text), [%{step | id: "m"}], spool: spool_opts(budget))
        end)

      assert result.status == :error
      assert result.error.type == "body_too_large"
      BodySpool.release_body(result.body, budget)
    end

    # The Content-Type write refused (no request in the view here) keeps
    # the edit and says so in the log, not as skipped actions.
    test "a Transform keeps its JSON edit when its content type is refused",
         %{budget: budget, input: input} do
      text = Jason.encode!(%{"meta" => %{"n" => 1}, "items" => Jason.decode!(body())})

      step =
        Runner.prepare_with(
          Alternera.Plugins.Transform,
          %{
            "direction" => "request",
            "content_type" => "application/vnd.x+json",
            "actions" => [%{"action" => "json_set", "field" => "meta.n", "value" => "2"}]
          },
          "on_receive/t",
          %{pipeline_name: "Settle"}
        )

      # The test config silences the logger; this module's warning is
      # what the test looks for.
      Logger.put_module_level(Alternera.Plugins.Transform, :warning)
      on_exit(fn -> Logger.delete_module_level(Alternera.Plugins.Transform) end)

      {result, log} =
        ExUnit.CaptureLog.with_log(fn ->
          run(file_of(input, text), [%{step | id: "t"}], spool: spool_opts(budget))
        end)

      assert result.status == :cont
      assert {:file, path, _size} = result.body
      assert %{"meta" => %{"n" => 2}} = Jason.decode!(File.read!(path))
      assert [%{summary: %{skipped: []}}] = List.flatten(result.outcomes)
      assert log =~ "Transform could not write"
      BodySpool.release_body(result.body, budget)
    end

    test "a Validate API definition checks it piece by piece from the file",
         %{budget: budget, input: input} do
      validate_api = fn maximum ->
        definition = %{
          "name" => "Shop",
          "revision" => 1,
          "base_path" => "",
          "operations" => [
            %{
              "method" => "POST",
              "path" => "/orders",
              "parameters" => [],
              "request_body" => %{
                "required" => true,
                "content" => %{
                  "application/json" => %{
                    "$schema" => "https://json-schema.org/draft/2020-12/schema",
                    "$defs" => %{
                      "openapi:Order" => %{
                        "$id" => "openapi:Order",
                        "type" => "object",
                        "required" => ["id"],
                        "properties" => %{"id" => %{"type" => "integer", "maximum" => maximum}}
                      }
                    },
                    "type" => "array",
                    "items" => %{"$ref" => "openapi:Order"}
                  }
                }
              },
              "responses" => %{}
            }
          ]
        }

        step =
          Runner.prepare_with(
            Alternera.Plugins.ValidateApi,
            %{"direction" => "request", "api_definition" => definition},
            "on_receive/va",
            %{pipeline_name: "Settle"}
          )

        %{step | id: "va"}
      end

      exchange =
        Runner.exchange(%{
          id: "exch-va",
          method: "POST",
          host: "h",
          url: "http://h/orders",
          path: "/orders",
          headers: %{"content-type" => "application/json"},
          tenant_id: nil
        })

      good = validate_api.(2000)
      assert good.json_doc?

      {result, reads} =
        calls({Body, :read, 1}, fn ->
          run(file_of(input, body()), [good], [spool: spool_opts(budget)], exchange)
        end)

      assert result.status == :cont
      assert reads == 0
      BodySpool.release_body(result.body, budget)

      {result, reads} =
        calls({Body, :read, 1}, fn ->
          run(
            file_of(input, body()),
            [validate_api.(1999)],
            [spool: spool_opts(budget)],
            exchange
          )
        end)

      assert reads == 0
      assert result.status != :cont
      assert inspect(result) =~ "body[2000].id"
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

    # Without spool options an edited file is read into memory under a
    # claim for its size: with no room the step fails as a refused read
    # does, and the client's file goes on as it was.
    test "an edit read into memory with no room for it is refused",
         %{scratch: scratch, input: input} do
      file = file_of(input, body())

      result =
        with_budget_limit(1, fn -> run(file, [write_step("w", "50.id", "c")], []) end)

      assert [[%{outcome: :failed, error_type: "body_too_large"}]] = result.outcomes
      assert result.body == file
      assert held_files(scratch) == []
    end

    # A step whose `body` output is its result reads the edited document's
    # text under a claim (`output_body/1`): with no room the output is left
    # out and said in the log, and the edit itself goes on.
    test "a body output with no room for the edit's text is left out, the edit goes on",
         %{budget: budget, input: input} do
      text = body()
      step = Map.put(write_step("w", "50.id", "c"), :result?, true)

      Logger.put_module_level(Runner, :warning)
      on_exit(fn -> Logger.delete_module_level(Runner) end)

      {result, log} =
        ExUnit.CaptureLog.with_log(fn ->
          with_budget_limit(1, fn ->
            run(file_of(input, text), [step], spool: spool_opts(budget))
          end)
        end)

      assert result.status == :cont
      assert {:file, path, _size} = result.body
      assert File.read!(path) == edited(text, 50, "c")
      assert log =~ "A step's body output was left out"
      BodySpool.release_body(result.body, budget)
    end

    # The request body a response step sees (`view_handed?/3`) is handed
    # as its file when the step reads it at paths alone: never read whole.
    test "a response step reads the request body's file at a path, never whole",
         %{input: input} do
      file = file_of(input, body())

      step =
        Runner.prepare_with(
          Alternera.Plugins.Set,
          %{
            "direction" => "response",
            "values" => [
              %{
                "to" => %{"in" => "vars", "name" => "seen"},
                "from" => %{"in" => "request_body", "path" => "1500.id"}
              },
              # A write to its own body runs it in the response body phase.
              %{"to" => %{"in" => "response_body", "path" => "ok"}, "value" => "yes"}
            ]
          },
          "on_send/r",
          %{pipeline_name: "Settle"}
        )

      pipeline = %{
        id: "00000000-0000-0000-0000-0000000000se",
        name: "Settle",
        tenant_id: nil,
        on_send: [%{step | id: "r"}]
      }

      exchange = %{Runner.exchange(nil) | request_body: file}

      {result, reads} =
        calls({Body, :read, 1}, fn ->
          Runner.run_body(
            [pipeline],
            :response_body,
            ~s({"ok":true}),
            "application/json",
            exchange,
            []
          )
        end)

      assert result.status == :cont
      assert result.exchange.vars["seen"] == 1500
      assert result.body == ~s({"ok":"yes"})
      assert reads == 0
      assert result.exchange.request_body == file
    end

    test "without spool options the edit is read into memory",
         %{scratch: scratch, input: input} do
      text = body()
      result = run(file_of(input, text), [write_step("w", "50.id", "c")], [])
      assert result.body == {:inline, edited(text, 50, "c")}
      assert held_files(scratch) == []
    end
  end

  # The write runs in a task stopped at the step's time left: a step that
  # used all of it fails `timeout`, and the partial file and its claim go.
  test "a write past the step's time left fails the step and leaves no file",
       %{scratch: scratch, budget: budget} do
    step = Map.put(write_step("w", "50.id", "changed"), :timeout_ms, 120)

    # The write's task is held still as it opens its spool, so the step's
    # time left runs out while it writes.
    holder = spawn_link(fn -> suspend_openers() end)
    :erlang.trace_pattern({BodySpool, :open, 1}, true, [:global])
    :erlang.trace(:new_processes, true, [:call, {:tracer, holder}])

    result =
      try do
        run(Body.wrap(body()), [step], spool: spool_opts(budget))
      after
        :erlang.trace(:new_processes, false, [:call])
        :erlang.trace_pattern({BodySpool, :open, 1}, false, [:global])
      end

    assert [[outcome]] = result.outcomes
    assert outcome.outcome == :failed
    assert outcome.error_type == "timeout"
    assert outcome.error =~ "writing the request body it left to disk"
    assert held_files(scratch) == []
    assert HeldDiskBudget.stats(budget).held_bytes == 0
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
