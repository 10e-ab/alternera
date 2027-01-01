defmodule Alternera.Plugins.ScriptRecordMemoryTest do
  @moduledoc """
  What a Full body script run per record (`Script.AutoStream`) holds and
  claims: each record handed to `each` lazily from its text, with the
  bytes an eager decode gives; the state reset by record text as well as
  by count; a body held in a file read from it in chunks and the result
  written to a file of the step's own (`Plugin.Host.open_body_spool/2`),
  released by the runner when the phase does not carry it; a fixed claim
  for that run, a record over the allowance claiming its own run, one
  over the ceiling running the script as written; and the largest record
  on the step's outcome.
  """
  # async: false: the body storage directory is the global
  # `:storage_paths` config, and the held-bytes budget's limit is the
  # instance's.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Alternera.Pipelines.Runner
  alias Alternera.Plugin.Body
  alias Alternera.Plugin.JsonPath
  alias Alternera.Plugin.Provisional.HeapPeak
  alias Alternera.Plugins.Script
  alias Alternera.Plugins.Script.AutoStream
  alias Alternera.Plugins.Script.Lua
  alias Alternera.Proxy.BodySpool
  alias Alternera.Proxy.HeldBytesBudget
  alias Alternera.ScriptStep

  @tenant_id "11111111-2222-4333-8444-555555555555"

  @context %{
    tenant_id: @tenant_id,
    pipeline_id: "00000000-0000-0000-0000-000000000001",
    pipeline_name: "records",
    step: 0,
    phase: :response_body,
    content_type: "application/json"
  }

  @touch """
  local input = json.decode(res.body)
  return json.encode(map(input, function(r) r.seen = true; return r end))
  """

  @pass """
  local input = json.decode(res.body)
  return json.encode(map(input, function(r) return r end))
  """

  setup do
    scratch =
      Path.join(System.tmp_dir!(), "script_record_memory_#{System.unique_integer([:positive])}")

    File.mkdir_p!(scratch)
    prev = Application.get_env(:alternera, :storage_paths, [])

    Application.put_env(
      :alternera,
      :storage_paths,
      Keyword.put(prev, :body_storage_dir, scratch)
    )

    limit = HeldBytesBudget.set_limit(2_000_000_000)

    on_exit(fn ->
      HeldBytesBudget.set_limit(limit)
      Application.put_env(:alternera, :storage_paths, prev)
      _ = File.rm_rf(scratch)
    end)

    {:ok, scratch: scratch}
  end

  defp spool_opts(threshold \\ 1024),
    do: [
      exchange_id: "0192f0aa-0000-7000-8000-0000000#{System.unique_integer([:positive])}",
      side: :response,
      threshold: threshold,
      tenant_id: @tenant_id,
      url: "http://api.example.com/items",
      content_type: "application/json"
    ]

  # The body held in a file, as a codec spools it.
  defp spooled(bytes) do
    {:ok, spool} = spool_opts(1) |> BodySpool.open() |> BodySpool.feed(bytes)
    {:ok, {:file, _path, _size} = file} = BodySpool.to_body(spool)
    file
  end

  defp init!(source) do
    {:ok, opts} =
      ScriptStep.init(%{"direction" => "response", "language" => "lua", "source" => source})

    assert opts.auto_stream
    # Per record whatever the body's size.
    put_in(opts.auto_stream.min_bytes, 0)
  end

  defp record(i),
    do:
      Jason.encode!(%{
        "id" => i,
        "name" => "item #{i}",
        "tags" => ["a", "b"],
        "price" => i * 1.5,
        "meta" => %{"x" => i}
      })

  defp largest(n), do: Enum.max(for i <- 1..n, do: byte_size(record(i)))

  defp records(n, fun \\ &record/1), do: "[" <> Enum.map_join(1..n, ",", fun) <> "]"

  defp edited_files(scratch),
    do: scratch |> Path.join("**/*-edited-*") |> Path.wildcard()

  defp untimed({:ok, out, summary}), do: {:ok, out, Map.delete(summary, :time_us)}

  defp untimed(other), do: other

  # The bytes of a result's body, a file read and released.
  defp bytes_of({:file, path, _size} = file) do
    bytes = File.read!(path)
    BodySpool.release_body(file)
    bytes
  end

  describe "a record handed to each lazily" do
    defp env,
      do: %{
        req: %{method: "GET", url: "http://x/", headers: %{}, body: nil},
        res: %{status: 200, headers: %{}, body: nil},
        vars: %{},
        mode: :string,
        own: :res,
        records: true,
        auto: true
      }

    defp outputs(source, elements) do
      {:ok, derived} = AutoStream.derive(source, "res")
      {:ok, prepared} = Lua.prepare(derived)
      {:ok, records} = Lua.setup_records(prepared, env(), 100_000_000)
      {:ok, outputs, _records} = Lua.call_each(records, elements)
      outputs
    end

    test "gives the bytes an eager decode gives, touched or not" do
      long = String.duplicate("é\\u00e9 \\\"q\\\" ", 120)

      texts = [
        ~s({"a":1.0,"b":1e5,"c":-0,"d":[1,2,{"e":null}],"a":2,"s":"#{long}"}),
        ~s([1, "two", {"three": [3.25, true, false, null]}]),
        ~s({"nested":{"deep":{"deeper":[#{Enum.map_join(1..200, ",", &~s({"k":#{&1}}))}]}}}),
        ~s("just a string"),
        ~s(12345678901234567890),
        ~s({ "spaced" : [ 1 , 2 ] , "u" : "\\ud83d\\ude00" })
      ]

      eager = Enum.map(texts, &(&1 |> JsonPath.decode() |> elem(1)))

      touch = """
      local input = json.decode(res.body)
      return json.encode(map(input, function(r)
        if type(r) == "table" then r.seen = true end
        return r
      end))
      """

      for source <- [touch, @pass] do
        assert outputs(source, Enum.map(texts, &{:text, &1})) == outputs(source, eager)
      end
    end

    test "a record that is no JSON skips the run" do
      {:ok, derived} = AutoStream.derive(@pass, "res")
      {:ok, prepared} = Lua.prepare(derived)
      {:ok, records} = Lua.setup_records(prepared, env(), 100_000_000)
      assert {:skip, :not_json} = Lua.call_each(records, [{:text, "{"}])
    end
  end

  describe "the reset" do
    test "comes after 50 records or 64 KB of their text, whichever is first" do
      assert Lua.reset_bytes() == 64 * 1024
      refute Lua.reset?(49, 65_535)
      assert Lua.reset?(50, 10)
      assert Lua.reset?(1, 65_536)
    end

    test "puts the state back by bytes, and not after the last record" do
      {:ok, derived} = AutoStream.derive(@pass, "res")
      {:ok, prepared} = Lua.prepare(derived)
      {:ok, records} = Lua.setup_records(prepared, env(), 100_000_000)
      {:ok, _out, after_one} = Lua.call_each(records, [{:text, ~s({"a":1})}])

      assert {:ok, %{st: st}, {0, 0}} =
               Lua.after_record(after_one, records.st, {3, 65_000}, 600, true)

      assert st == records.st

      assert {:ok, ^after_one, {4, 65_600}} =
               Lua.after_record(after_one, records.st, {3, 65_000}, 600, false)

      assert {:ok, ^after_one, {4, 1_600}} =
               Lua.after_record(after_one, records.st, {3, 1_000}, 600, true)
    end
  end

  describe "a body held in a file" do
    test "is read from the file and the result written to a file of the step's own", %{
      scratch: scratch
    } do
      body = records(40_000)
      file = spooled(body)
      opts = init!(@touch)
      context = Map.put(@context, :body_spool, spool_opts())

      _ = HeapPeak.take()
      expected = body |> ScriptStep.run(opts, @context) |> untimed()
      %{peak_bytes: memory_peak} = HeapPeak.take()
      assert {:ok, in_memory, summary} = expected

      assert {:ok, {:file, path, size} = out, file_summary} =
               file |> ScriptStep.run(opts, context) |> untimed()

      %{peak_bytes: file_peak} = HeapPeak.take()
      assert path =~ "-held-response-edited-"
      assert size == byte_size(in_memory)
      assert Map.delete(file_summary, :largest_record_bytes) == summary
      assert file_summary.largest_record_bytes == largest(40_000)
      assert bytes_of(out) == in_memory
      # The run holds a chunk and a few records, not the body: under the
      # body's own size, where the same run in memory holds a few times it.
      assert file_peak < byte_size(body), "#{file_peak} for #{byte_size(body)} bytes"
      assert memory_peak > 2 * byte_size(body), "#{memory_peak} for #{byte_size(body)} bytes"
      assert edited_files(scratch) == []
      BodySpool.release_body(file)
    end

    test "a small result stays in memory, an empty array gives one" do
      file = spooled(" [ ] ")
      context = Map.put(@context, :body_spool, spool_opts(1_000_000))

      assert {:ok, "[]", _summary} = ScriptStep.run(file, init!(@touch), context)
      BodySpool.release_body(file)
    end

    test "a body that does not suit the run is read whole and the script runs as written", %{
      scratch: scratch
    } do
      context = Map.put(@context, :body_spool, spool_opts())

      for body <- [~s({"not":"an array"}), "[1, 2", records(3) <> " trailing"] do
        file = spooled(body)
        expected = body |> ScriptStep.run(init!(@touch), @context) |> untimed()

        capture_log(fn ->
          assert file |> ScriptStep.run(init!(@touch), context) |> untimed() == expected
        end)

        BodySpool.release_body(file)
      end

      assert edited_files(scratch) == []
    end

    test "a script error leaves no file behind", %{scratch: scratch} do
      source = """
      local input = json.decode(res.body)
      return json.encode(map(input, function(r) if r.id == 3000 then error("bad") end return r end))
      """

      file = spooled(records(4_000))
      context = Map.put(@context, :body_spool, spool_opts())

      capture_log(fn ->
        assert {:error, :script_error, message} = ScriptStep.run(file, init!(source), context)
        assert message =~ "bad"
      end)

      assert edited_files(scratch) == []
      BodySpool.release_body(file)
    end

    test "outside a body phase that spools, or for a script that reads tenant, it is read whole" do
      body = records(200)
      file = spooled(body)
      expected = body |> ScriptStep.run(init!(@touch), @context) |> untimed()

      assert {:ok, out, _summary} = expected
      assert {:ok, ^out, _summary} = ScriptStep.run(file, init!(@touch), @context)

      tenant = """
      local input = json.decode(res.body)
      return json.encode(map(input, function(r) r.t = tenant ~= nil; return r end))
      """

      context = Map.put(@context, :body_spool, spool_opts())
      assert {:ok, out, _summary} = ScriptStep.run(file, init!(tenant), context)
      assert is_binary(out)
      BodySpool.release_body(file)
    end
  end

  describe "the claim" do
    # The heap limit follows the window of the file the run holds, not the
    # file: on a 4 MB body a limit sized by the file (16 words a byte)
    # would let a record's work build a 20 MB string (a quarter of the
    # limit); the window's limit, 384 KiB at 16 words a byte above a floor
    # of 2 Mi words, caps strings at 12 MiB.
    test "a run from a file gets a heap limit sized by its window, not by the file" do
      before = Application.get_env(:alternera_plugin_sdk, :step_heap)
      Application.put_env(:alternera_plugin_sdk, :step_heap, floor_words: 2 * 1024 * 1024)

      on_exit(fn ->
        if before,
          do: Application.put_env(:alternera_plugin_sdk, :step_heap, before),
          else: Application.delete_env(:alternera_plugin_sdk, :step_heap)
      end)

      source = """
      local input = json.decode(res.body)
      return json.encode(map(input, function(r)
        r.n = #string.rep("x", 20000000)
        return r
      end))
      """

      window_words = 16 * (2 * 64 * 1024 + Lua.record_ceiling_bytes())
      file = spooled(records(50_000))
      assert Body.size(file) > 4_000_000
      context = Map.put(@context, :body_spool, spool_opts())

      capture_log(fn ->
        assert {:error, :script_error, message} = ScriptStep.run(file, init!(source), context)
        assert message =~ "at most #{div(window_words * 8, 4)}"
      end)

      BodySpool.release_body(file)
    end

    test "is a fixed working set, never more than six times the body" do
      fixed = Script.file_claim_bytes(1_000_000_000)

      assert fixed ==
               3 * Lua.file_chunk_bytes() +
                 (Lua.reset_bytes() + Lua.record_allowance_bytes()) * Lua.record_worst_factor()

      assert Script.file_claim_bytes(100_000) == 600_000
    end

    test "lets a body run that six times its size would not fit" do
      body = records(30_000)
      file = spooled(body)
      context = Map.put(@context, :body_spool, spool_opts())
      base = HeldBytesBudget.stats().held_bytes
      # Room for the fixed claim and some, not for six times the body.
      HeldBytesBudget.set_limit(base + Script.file_claim_bytes(10 ** 12) + 2_000_000)
      assert 6 * byte_size(body) > Script.file_claim_bytes(10 ** 12) + 2_000_000

      assert {:ok, {:file, _, _} = out, _summary} = ScriptStep.run(file, init!(@touch), context)

      assert HeldBytesBudget.stats().held_bytes == base
      BodySpool.release_body(out)
      BodySpool.release_body(file)
    end

    test "a record over the allowance claims its own run; one over the ceiling runs as written",
         %{scratch: scratch} do
      big = fn size ->
        fn
          201 -> Jason.encode!(%{"id" => 201, "pad" => String.duplicate("x", size)})
          i -> record(i)
        end
      end

      context = Map.put(@context, :body_spool, spool_opts())
      base = HeldBytesBudget.stats().held_bytes

      # 100 KB: within the ceiling, its own claim is 70 times it.
      file = spooled(records(400, big.(100_000)))
      claim = Script.file_claim_bytes(Body.size(file))
      HeldBytesBudget.set_limit(base + claim + 1_000_000)

      capture_log(fn ->
        assert {:error, "body_too_large", message, %{status: 502}} =
                 ScriptStep.run(file, init!(@touch), context)

        assert message =~ "held-bytes budget"
      end)

      assert HeldBytesBudget.stats().held_bytes == base
      assert edited_files(scratch) == []
      HeldBytesBudget.set_limit(base + claim + 100_100 * Lua.record_worst_factor() + 1_000_000)

      assert {:ok, {:file, _, _} = out, %{largest_record_bytes: largest}} =
               ScriptStep.run(file, init!(@touch), context)

      assert largest > 100_000 and largest < Lua.record_ceiling_bytes()
      assert HeldBytesBudget.stats().held_bytes == base
      BodySpool.release_body(out)
      BodySpool.release_body(file)

      # 300 KB: over the ceiling, the script runs as written, in memory.
      HeldBytesBudget.set_limit(2_000_000_000)
      body = records(400, big.(300_000))
      file = spooled(body)
      expected = body |> ScriptStep.run(init!(@touch), @context) |> untimed()
      assert file |> ScriptStep.run(init!(@touch), context) |> untimed() == expected
      BodySpool.release_body(file)
    end
  end

  describe "in a pipeline" do
    defp script(source),
      do: %{
        "plugin" => "script",
        "settings" => %{"direction" => "response", "language" => "lua", "source" => source}
      }

    defp run_body(sources, body, spool) do
      pipeline =
        Map.merge(
          %{id: "p", name: "records", tenant_id: nil},
          Runner.prepare(Enum.map(sources, &script/1))
        )

      Runner.run_body([pipeline], :response_body, body, "application/json", nil, spool: spool)
    end

    test "the step's file is the result, with its largest record on the outcome", %{
      scratch: scratch
    } do
      file = spooled(records(4_000))
      result = run_body([@touch], file, spool_opts())

      assert {:file, path, _size} = result.body
      assert path =~ "-edited-"
      assert [[%{outcome: :applied, largest_record_bytes: n} = outcome]] = result.outcomes
      assert n == largest(4_000)
      refute Map.has_key?(outcome.summary, :largest_record_bytes)
      assert outcome.memory_factor == 1
      assert outcome.memory_claim_bytes == Script.file_claim_bytes(Body.size(file))
      assert [_one] = edited_files(scratch)
      BodySpool.release_body(result.body)
      BodySpool.release_body(file)
    end

    test "a file a later step replaced is released when the phase ends", %{scratch: scratch} do
      file = spooled(records(4_000))
      result = run_body([@touch, ~s(return "replaced")], file, spool_opts())

      assert result.body == {:inline, "replaced"}
      assert edited_files(scratch) == []
      BodySpool.release_body(file)
    end
  end
end
