defmodule Alternera.Plugins.Script.MemoryLimitTest do
  @moduledoc """
  A Script step's Memory limit (`Plugins.Script.MemoryLimit`): what it takes
  and refuses, the limit it gives a call, the error of a script stopped at
  it, in Full body and Stream mode, and its way through a save over MCP, an
  export and an import. Its reservation on the held-bytes budget, which is
  the instance's, is in `Alternera.Plugins.ScriptHeldBytesTest`.
  """
  use Alternera.DataCase, async: true

  import ExUnit.CaptureLog

  alias Alternera.ExportImport.Exporter
  alias Alternera.ExportImport.Importer
  alias Alternera.Mcp.PipelinesTools
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Plugin.JsonDoc
  alias Alternera.Plugin.Settings
  alias Alternera.Plugins.Script
  alias Alternera.Plugins.Script.MemoryLimit
  alias Alternera.Plugins.Script.Sandbox
  alias Alternera.ScriptStep
  alias Alternera.TestHelpers

  @mib 1_048_576

  @context %{
    tenant_id: "00000000-0000-0000-0000-000000000000",
    pipeline_id: "00000000-0000-0000-0000-000000000001",
    pipeline_name: "script",
    step: 0,
    phase: :response_body,
    content_type: "application/json",
    time_left_ms: 30_000
  }

  @table_bomb "local t = {} local i = 0 while true do i = i + 1 t[i] = {i, i, i} end"

  # One record is enough to fill any limit.
  @hoarder """
  function each(r)
    local t = {}
    for i = 1, 10000000 do t[i] = {i} end
    return #t
  end
  """

  defp settings(memory_limit, source \\ "return res.body") do
    base = %{"direction" => "response", "language" => "lua", "source" => source}
    if memory_limit, do: Map.put(base, "memory_limit", memory_limit), else: base
  end

  defp flat(mib), do: %{"mode" => "flat", "mib" => mib}
  defp body(factor), do: %{"mode" => "body", "factor" => factor}

  defp errors(memory_limit, source \\ "return res.body"),
    do:
      Script |> Settings.errors(settings(memory_limit, source)) |> Enum.map(&{&1.key, &1.message})

  # The limit a call on `body` runs under.
  defp limit_bytes(memory_limit, body) do
    env = %{own: :res, res: %{body: body}, vars: %{}}
    {:ok, opts} = Script.init(settings(memory_limit))
    Sandbox.limit_bytes(env, memory_limit: opts.memory_limit)
  end

  defp run(memory_limit, source, body \\ "{}") do
    opts = ScriptStep.init!(settings(memory_limit, source))
    capture(fn -> ScriptStep.run(body, opts, @context) end)
  end

  defp capture(fun) do
    with_log(fun) |> elem(0)
  end

  describe "the setting" do
    test "absent, the limit is the automatic one: 128 MiB, or 128 bytes a byte" do
      assert {:ok, %{memory_limit: nil}} = Script.init(settings(nil))
      assert limit_bytes(nil, "x") == 128 * @mib

      large = String.duplicate("x", 3 * @mib)
      assert limit_bytes(nil, large) == 3 * 128 * @mib
    end

    test "Flat gives its MiB, whatever the body; 128 without a number" do
      assert limit_bytes(flat(16), "x") == 16 * @mib
      assert limit_bytes(flat(16), String.duplicate("x", 3 * @mib)) == 16 * @mib
      assert limit_bytes(%{"mode" => "flat"}, "x") == 128 * @mib
    end

    test "Body × gives a multiple of the body, never under 8 MiB; 64 without a number" do
      assert limit_bytes(body(10), "x") == 8 * @mib
      assert limit_bytes(body(10), String.duplicate("x", 2 * @mib)) == 20 * @mib
      assert limit_bytes(%{"mode" => "body"}, String.duplicate("x", 2 * @mib)) == 128 * @mib
    end

    test "Body × counts both bodies a response script gets, whichever it reads" do
      env = fn req, res -> %{own: :res, req: %{body: req}, res: %{body: res}, vars: %{}} end
      large = String.duplicate("x", 2 * @mib)
      limits = [memory_limit: {:body, 10}]

      assert Sandbox.limit_bytes(env.(large, nil), limits) == 20 * @mib
      assert Sandbox.limit_bytes(env.(large, large), limits) == 40 * @mib
    end

    test "Body × counts a body read through its JSON document at its whole size" do
      path = Path.join(System.tmp_dir!(), "memory-limit-#{System.unique_integer([:positive])}")
      text = Jason.encode!(%{"pad" => String.duplicate("x", 3 * @mib)})
      File.write!(path, text)
      on_exit(fn -> File.rm(path) end)

      {:ok, doc} = JsonDoc.open({:file, path, byte_size(text)})
      env = %{own: :res, res: %{body: nil, json: doc}, vars: %{}}
      limit = Sandbox.limit_bytes(env, memory_limit: {:body, 100})
      assert_in_delta limit, 300 * @mib, @mib
    end

    test "run per record from a file, Body × lowers by the file and raises by the window" do
      env = %{own: :res, res: %{body: {:file, "/nowhere", 100 * @mib}}, vars: %{}}
      automatic = [held_body_bytes: @mib, max_heap_words: div(128 * @mib, 8)]
      limit = &Sandbox.limit_bytes(env, [memory_limit: {:body, &1}] ++ automatic)

      assert limit.(1) == 100 * @mib
      assert limit.(20) == 128 * @mib
      assert limit.(200) == 200 * @mib
    end

    test "Body × goes over the ceiling as far as Automatic does, Flat does not" do
      large = String.duplicate("x", 6 * @mib)
      assert limit_bytes(body(200), large) == limit_bytes(nil, large)
      assert limit_bytes(body(100), large) == 600 * @mib
      assert limit_bytes(flat(512), large) == 512 * @mib
    end

    test "neither goes over the node's ceiling" do
      assert MemoryLimit.ceiling_mib() == 512
      assert MemoryLimit.bytes({:flat, 600}, 0) == 512 * @mib
      assert MemoryLimit.bytes({:body, 1_000}, 10 * @mib) == 512 * @mib
      assert limit_bytes(flat(512), "x") == 512 * @mib
    end
  end

  describe "a value it cannot take is refused at its key" do
    test "over the ceiling, zero, no whole number" do
      for mib <- [513, 0, -1, "lots"] do
        assert [{["memory_limit", "mib"], message}] = errors(flat(mib))
        assert message =~ "must be"
      end

      assert [{["memory_limit", "factor"], _}] = errors(body(0))
      assert [{["memory_limit", "factor"], _}] = errors(body(1_001))
    end

    test "no mode, an unknown one, the other mode's number, no map" do
      assert [{["memory_limit", "mode"], _}] = errors(%{"mib" => 4})
      assert [{["memory_limit", "mode"], _}] = errors(%{"mode" => "automatic"})
      assert [{["memory_limit", "factor"], _}] = errors(Map.put(flat(4), "factor", 2))
      assert [{["memory_limit", "mib"], _}] = errors(Map.put(body(4), "mib", 2))
      assert [{["memory_limit" | _], _}] = errors("64")
    end

    test "Body × in Stream mode, which holds no body" do
      source = "function each(r) return r end"
      assert [{["memory_limit", "mode"], message}] = errors(body(4), source)
      assert message =~ "Stream mode does not"
      assert errors(flat(4), source) == []
    end
  end

  describe "a script over it" do
    test "is stopped, the error naming the setting and the limit" do
      assert {:error, :script_error, message} = run(flat(16), @table_bomb)

      assert message ==
               "the script went over its memory limit (Flat 16 MiB) and was stopped; " <>
                 "raise the step's Memory limit, or pick Body × so the limit grows with the body"

      assert {:error, :script_error, message} = run(body(4), @table_bomb)
      assert message =~ "(Body × 4, 8 MiB on this body)"
      assert message =~ "raise the step's Memory limit"
    end

    test "a low limit stops a script the automatic one lets run" do
      source = "local t = {} for i = 1, 20000 do t[i] = {i} end return tostring(#t)"

      assert {:ok, "20000", _summary} = run(nil, source)

      assert {:error, :script_error, "the script went over its memory limit (Flat 4 MiB)" <> _} =
               run(flat(4), source)
    end

    test "a script run per record from a large body says its limit too" do
      records = for id <- 1..20_000, do: %{"id" => id, "name" => "name #{id}"}

      source = """
      local records = json.decode(res.body)
      return json.encode(map(records, function(r) r.seen = true return r end))
      """

      assert {:error, :script_error, "the script went over its memory limit (Flat 2 MiB)" <> _} =
               run(flat(2), source, Jason.encode!(records))
    end

    test "in Stream mode the record worker has the limit" do
      limits = [timeout_ms: 30_000, memory_limit: {:flat, 16}]
      assert Sandbox.records_limit_bytes(limits) == 16 * @mib
      assert Sandbox.records_limit_bytes([]) == 128 * @mib

      env = %{
        req: %{headers: %{}, body: nil, content_type: nil},
        res: %{headers: %{}, body: nil, content_type: "application/json"},
        own: :res,
        vars: %{},
        mode: :value,
        error: nil,
        tenant_vars: nil,
        allow_secret?: true
      }

      {:ok, worker} = Sandbox.start_records(@hoarder, "hoarder", env, limits)
      assert :memory_limit = Sandbox.records(worker, [%{}])
    end

    test "a streamed body's error names the setting, without Body ×" do
      opts = ScriptStep.init!(settings(flat(16), @hoarder))
      assert {:ok, [], {filter, state}} = ScriptStep.stream_init(opts, @context)

      assert {{:error, :script_error, message}, _log} =
               with_log(fn -> filter.chunk(~s([{"id": 1}]), state) end)

      assert message ==
               "the script went over its memory limit (Flat 16 MiB) and was stopped; " <>
                 "raise the step's Memory limit"
    end
  end

  test "at the ceiling the error does not say to raise it" do
    assert MemoryLimit.stopped({:flat, 512}, 512 * @mib, :full_body) =~
             "cannot give it more on this node"

    assert MemoryLimit.stopped({:flat, 600}, 512 * @mib, :full_body) =~
             "(Flat 600 MiB, 512 MiB on this node)"

    assert MemoryLimit.stopped({:flat, 512}, 512 * @mib, :full_body, 768 * @mib) =~
             "Automatic, which gives 768 MiB here"
  end

  test "it is saved over MCP, refused there as in the editor, exported and imported" do
    tenant = TestHelpers.create_tenant()
    actor = TestHelpers.member_with_key(tenant, :tenant_admin)

    create = fn memory_limit ->
      step = %{
        "id" => "map",
        "plugin" => "script",
        "settings" => Map.delete(settings(memory_limit), "direction")
      }

      PipelinesTools
      |> Ash.ActionInput.for_action(
        :create_pipeline,
        %{
          name: "limited",
          host_pattern: "api.example.com",
          implementation: [%{"id" => "upstream", "type" => "upstream"}],
          after: [step]
        },
        actor: actor,
        tenant: tenant.id
      )
      |> Ash.run_action()
    end

    assert {{:error, error}, _log} = with_log(fn -> create.(flat(100_000)) end)
    assert Exception.message(error) =~ "memory_limit.mib"

    assert {:ok, %{id: id}} = create.(flat(64))
    pipeline = Ash.get!(Pipeline, id, authorize?: false, tenant: tenant.id)
    exported = Exporter.export_pipeline(pipeline)

    assert [%{"configuration" => %{"memory_limit" => %{"mode" => "flat", "mib" => 64}}}] =
             exported["after"]

    target = TestHelpers.create_tenant()
    document = exported |> Map.delete("id") |> Exporter.to_yaml()
    assert {:ok, _result} = Importer.apply_import(document, target.id, :create_only)

    assert [%{after: [%{"settings" => %{"memory_limit" => %{"mode" => "flat", "mib" => 64}}}]}] =
             Ash.read!(Pipeline, authorize?: false, tenant: target.id)
  end
end
