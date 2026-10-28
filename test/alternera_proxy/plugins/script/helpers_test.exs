defmodule AlterneraProxy.Plugins.Script.HelpersTest do
  @moduledoc """
  The clock, ID and random helpers (`Script.Helpers`) and the `tonumber`
  fix, run as a script runs them: through the sandbox, here by way of a
  mock's response script, whose returned string is the body.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.MockScript

  defp run(source) do
    response = %{status_code: 200, headers: %{}, body: ""}
    request = %{method: "GET", path: "/", headers: %{}}

    result =
      MockScript.apply(
        response,
        %{id: "t", response_script: source},
        request,
        Ecto.UUID.generate()
      )

    {result.status_code, result.body}
  end

  defp value(source) do
    {200, body} = run("return json.encode(obj(\"v\", (function() #{source} end)()))")
    Jason.decode!(body)["v"]
  end

  describe "tonumber" do
    test "integer text is an integer, so json.encode writes no .0" do
      {200, body} =
        run(
          ~s|return json.encode(arr(tonumber("42"), tonumber(" -7 "), tonumber("0x1F"), tonumber("ff", 16)))|
        )

      assert body == "[42,-7,31,255]"
    end

    test "decimal and exponent text stays a float, and a non-number is nil" do
      {200, body} =
        run(~s|return json.encode(arr(tonumber("4.5"), tonumber("1e3"), tonumber("x") == nil))|)

      assert [4.5, thousand, true] = Jason.decode!(body)
      assert is_float(thousand) and thousand == 1000.0
    end
  end

  describe "now and time.add" do
    test "now() is ISO 8601 UTC in whole seconds; ms and unix are integers" do
      iso = value("return now()")
      assert {:ok, datetime, 0} = DateTime.from_iso8601(iso)
      assert iso =~ ~r/^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$/
      assert abs(DateTime.diff(datetime, DateTime.utc_now())) < 5

      assert_in_delta value(~s|return now("ms")|), System.system_time(:millisecond), 5_000
      assert_in_delta value(~s|return now("unix")|), System.system_time(:second), 5
      assert {500, body} = run(~s|return now("days")|)
      assert body =~ "now: the format"
    end

    test "time.add moves ISO text and Unix numbers" do
      assert value(~s|return time.add("2026-01-01T00:00:00Z", 3600)|) == "2026-01-01T01:00:00Z"
      assert value(~s|return time.add("2026-01-01T00:00:00Z", -86400)|) == "2025-12-31T00:00:00Z"
      assert value(~s|return time.add(1000, 60)|) == 1060
      assert {500, body} = run(~s|return time.add("yesterday", 1)|)
      assert body =~ "not an ISO 8601 time"
    end
  end

  describe "uuid and random" do
    test "uuid() is a version 4 UUID, different each call" do
      {200, body} = run("return json.encode(arr(uuid(), uuid()))")
      [a, b] = Jason.decode!(body)

      for id <- [a, b] do
        assert id =~ ~r/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/
      end

      assert a != b
    end

    test "random.int stays in its range, random.pick in its list" do
      {200, body} =
        run("""
        local out = {}
        for i = 1, 200 do
          out[#out + 1] = random.int(1, 3)
          out[#out + 1] = random.pick({ 10, 20 })
        end
        return json.encode(out)
        """)

      values = Jason.decode!(body)
      assert Enum.all?(values, &(&1 in [1, 2, 3, 10, 20]))
      assert Enum.sort(Enum.uniq(values)) == [1, 2, 3, 10, 20]
    end

    test "random.string has its length and alphabet" do
      assert value("return random.string(12)") =~ ~r/^[A-Za-z0-9]{12}$/
      assert value(~s|return random.string(8, "ab")|) =~ ~r/^[ab]{8}$/
      assert value("return random.string(0)") == ""
    end

    test "random.seed makes the random helpers, uuid included, repeat per seed" do
      source = """
      random.seed(req.path)
      return json.encode(arr(uuid(), random.int(1, 1000000), random.string(6)))
      """

      assert run(source) == run(source)

      {200, other} =
        run(String.replace(source, "random.seed(req.path)", ~s|random.seed("other")|))

      refute {200, other} == run(source)
    end

    test "bad arguments fail the script with the helper's name" do
      for {source, message} <- [
            {"return random.int(5, 1)", "random.int"},
            {"return random.pick({})", "random.pick"},
            {"return random.string(-1)", "random.string"},
            {"random.seed({}) return 'x'", "random.seed"}
          ] do
        assert {500, body} = run(source)
        assert body =~ message
      end
    end
  end
end
