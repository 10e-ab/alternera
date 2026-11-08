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

  describe "os date functions" do
    # 2026-11-08T13:05:09Z, a Sunday: day 312, ISO week 45.
    @t 1_794_143_109

    test "os.date formats Unix seconds in UTC, with or without the leading !" do
      assert value(~s|return os.date("%Y-%m-%d", #{@t})|) == "2026-11-08"
      assert value(~s|return os.date("!%F %T", #{@t})|) == "2026-11-08 13:05:09"
      assert value(~s|return os.date("%c", #{@t})|) == "Sun Nov  8 13:05:09 2026"
      assert value(~s|return os.date("!%c", #{@t})|) == "Sun Nov  8 13:05:09 2026"
      assert value(~s|return os.date("%a %A %b %B %h", #{@t})|) == "Sun Sunday Nov November Nov"

      assert value(~s|return os.date("%j %u %w %U %W %V %G %g", #{@t})|) ==
               "312 7 0 45 44 45 2026 26"

      assert value(~s[return os.date("%I:%M %p|%r|%R|%D|%x|%X", #{@t})]) ==
               "01:05 PM|01:05:09 PM|13:05|11/08/26|11/08/26|13:05:09"

      assert value(~s|return os.date("%C %y %e %z %Z %% %Ey %Od", #{@t})|) ==
               "20 26  8 +0000 UTC % 26 08"
    end

    test "os.date defaults to now and %c, and rounds a fractional time down" do
      assert value(~s|return os.date("%F")|) == Date.to_iso8601(Date.utc_today())
      assert value("return os.date()") =~ ~r/^\w{3} \w{3} [ \d]\d \d\d:\d\d:\d\d \d{4}$/
      assert value(~s|return os.date("%T", #{@t}.999)|) == "13:05:09"

      assert value(~s|return os.date("%F", now("ms") / 1000)|) ==
               Date.to_iso8601(Date.utc_today())

      assert value(~s|return os.date("%F", 0)|) == "1970-01-01"
    end

    test "os.date(\"*t\") is a table of the fields" do
      assert value(~s|return os.date("!*t", #{@t})|) == %{
               "year" => 2026,
               "month" => 11,
               "day" => 8,
               "hour" => 13,
               "min" => 5,
               "sec" => 9,
               "wday" => 1,
               "yday" => 312,
               "isdst" => false
             }
    end

    test "os.date refuses an unknown conversion and a time that is not a number" do
      for {source, message} <- [
            {~s|os.date("%Q", 0)|, "invalid conversion specifier '%Q'"},
            {~s|os.date("%Ez", 0)|, "invalid conversion specifier '%Ez'"},
            {~s|os.date("%", 0)|, "invalid conversion specifier '%'"},
            {~s|os.date("%\\255", 0)|, "invalid conversion specifier '%' followed by byte 255"},
            {~s|os.date("%F", "today")|, "the time must be a number of Unix seconds"},
            {~s|os.date({})|, "the format must be text"},
            {~s|os.date("%F", 1e15)|, "1000000000000000 is out of range for a date"}
          ] do
        assert {500, body} = run("return " <> source)
        assert body =~ "os.date: " <> message
      end
    end

    test "os.time is Unix seconds now, or of a date table read as UTC" do
      assert_in_delta value("return os.time()"), System.system_time(:second), 5
      assert is_integer(value("return os.time()"))

      assert value(
               "return os.time({year = 2026, month = 11, day = 8, hour = 13, min = 5, sec = 9})"
             ) ==
               @t

      # hour defaults to 12, as in Lua.
      assert value("return os.time({year = 1970, month = 1, day = 1})") == 43_200
      # Integer text is read, as Lua reads it.
      assert value(~s|return os.time({year = "2026", month = "11", day = "8", hour = 0})|) ==
               1_794_096_000

      # Out-of-range fields roll over: month 13, day 0, hour 24.
      assert value("return os.date('%F', os.time({year = 2026, month = 13, day = 1}))") ==
               "2027-01-01"

      assert value("return os.date('%F', os.time({year = 2026, month = 3, day = 0}))") ==
               "2026-02-28"

      assert value(
               "return os.date('%F %T', os.time({year = 2026, month = 12, day = 31, hour = 24}))"
             ) ==
               "2027-01-01 00:00:00"

      # A date read from text and back.
      assert value(~s"""
             local y, m, d = string.match("2026-11-08", "(%d+)-(%d+)-(%d+)")
             return os.date("%d/%m/%Y", os.time({year = y, month = m, day = d}))
             """) == "08/11/2026"
    end

    test "os.time refuses a table without its date fields or with a non-integer one" do
      for {source, message} <- [
            {"os.time({year = 2026, month = 1})", "field 'day' missing in date table"},
            {"os.time({year = 2026, month = 1, day = 1.5})", "field 'day' is not an integer"},
            {~s|os.time({year = 2026, month = "x", day = 1})|, "field 'month' is not an integer"},
            {"os.time({year = 10000, month = 1, day = 1})", "the year must be within 0..9999"},
            {~s|os.time("2026-11-08")|, "expects nothing or a date table"}
          ] do
        assert {500, body} = run("return " <> source)
        assert body =~ "os.time: " <> message
      end
    end

    test "os.difftime and os.clock" do
      assert value("return os.difftime(#{@t + 90}, #{@t})") == 90.0
      assert value("return os.difftime(30)") == 30.0
      assert {500, body} = run(~s|return os.difftime("a", 1)|)
      assert body =~ "os.difftime: expects two numbers of seconds"

      assert value("local a = os.clock() local b = os.clock() return b >= a and a > 0") == true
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
