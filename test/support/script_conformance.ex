defmodule Alternera.ScriptConformance do
  @moduledoc """
  The Script plugin's behaviour, as one list of cases that every script
  engine must pass: `test/alternera/plugins/script_conformance_test.exs`
  runs each case once per engine in `engines/0`. Only the built-in engine
  (Luerl) ships; the cases also record what a second engine is held to,
  checked against a native Lua 5.4 engine that is parked on the branch
  `claude/script-native-lua-engine-ce1deb`.

  A case is a source, a body and what the step gives back, run through
  `Alternera.ScriptStep` as the runner runs a step, with the engine in
  the script limits (`engine: name`). Most cases return a string the
  script builds, so the expectation is the new body.

  The expectation is what the step gives today on Luerl. Where real Lua
  5.4 gives something else, the case says so under `lua54:` (what 5.4
  gives) and `note:`; those are the differences the native engine has to
  align or the guide has to document.

  Expectations:

  * a binary: the step's new body;
  * `{:ok, body, extras}`: the new body and a map the step's extras
    (`content_type`, `values`) or summary must contain;
  * `{:error, type}` or `{:error, type, message}`: a failed step; a message
    is a prefix the error's must start with, or a `Regex`;
  * `{:skip, reason}`;
  * `{:match, fun}`: `fun` gets the normalised result and answers a boolean.
  """

  use Boundary, top_level?: true, check: [in: false, out: false]

  alias Alternera.ScriptStep

  @context %{
    tenant_id: "00000000-0000-0000-0000-000000000000",
    pipeline_id: "00000000-0000-0000-0000-000000000001",
    pipeline_name: "conformance",
    step: 1,
    phase: :response_body,
    content_type: "application/json"
  }

  @doc """
  The engines every case runs on: the one that ships, as the case is
  written and again with every `json.decode(s)` asking for the lazy
  decode (`lazy_form/1`). Without the option a text up to
  `Script.Lua.eager_default_bytes/0` is built at once, and every case's
  body is that small: the second run holds the lazy decode to the same
  expectations.
  """
  def engines, do: [:luerl, :luerl_lazy]

  @doc """
  `source` with `{lazy = true}` added to every `json.decode` call that
  has one argument, on the same line.
  """
  @spec lazy_form(String.t()) :: String.t()
  def lazy_form(source), do: lazy_form(source, [])

  @call "json.decode("

  defp lazy_form(@call <> rest, done) do
    case one_argument(rest, 0, nil, []) do
      {:ok, argument, rest} ->
        lazy_form(rest, [")", "{lazy = true}", ", ", lazy_form(argument), @call | done])

      :other ->
        lazy_form(rest, [@call | done])
    end
  end

  defp lazy_form(<<byte, rest::binary>>, done), do: lazy_form(rest, [<<byte>> | done])
  defp lazy_form(<<>>, done), do: done |> Enum.reverse() |> IO.iodata_to_binary()

  # The text up to the call's closing bracket, when no comma stands
  # outside brackets and quotes in it: `{:ok, argument, rest}`.
  defp one_argument(<<?\\, byte, rest::binary>>, depth, quote, seen) when quote != nil,
    do: one_argument(rest, depth, quote, [byte, ?\\ | seen])

  defp one_argument(<<quote, rest::binary>>, depth, quote, seen),
    do: one_argument(rest, depth, nil, [quote | seen])

  defp one_argument(<<byte, rest::binary>>, depth, quote, seen) when quote != nil,
    do: one_argument(rest, depth, quote, [byte | seen])

  defp one_argument(<<byte, rest::binary>>, depth, nil, seen) when byte in [?', ?"],
    do: one_argument(rest, depth, byte, [byte | seen])

  defp one_argument(<<byte, rest::binary>>, depth, nil, seen) when byte in [?(, ?{, ?[],
    do: one_argument(rest, depth + 1, nil, [byte | seen])

  defp one_argument(<<?), rest::binary>>, 0, nil, seen),
    do: {:ok, seen |> Enum.reverse() |> IO.iodata_to_binary(), rest}

  defp one_argument(<<byte, rest::binary>>, depth, nil, seen) when byte in [?), ?}, ?]],
    do: one_argument(rest, depth - 1, nil, [byte | seen])

  defp one_argument(<<?,, _rest::binary>>, 0, nil, _seen), do: :other

  defp one_argument(<<byte, rest::binary>>, depth, nil, seen),
    do: one_argument(rest, depth, nil, [byte | seen])

  defp one_argument(<<>>, _depth, _quote, _seen), do: :other

  @doc "Runs one case on `engine`; the normalised result."
  def run(c, :luerl_lazy), do: run(%{c | source: lazy_form(c.source)}, :luerl)

  def run(%{source: source} = c, engine) do
    settings =
      Map.merge(
        %{"direction" => Map.get(c, :direction, "response"), "language" => "lua"},
        Map.get(c, :settings, %{})
      )
      |> Map.put("source", source)

    context = Map.merge(@context, Map.get(c, :context, %{}))
    limits = Keyword.put(Map.get(c, :limits, []), :engine, engine)

    case ScriptStep.init(settings) do
      {:ok, opts} ->
        c |> Map.get(:body, "{}") |> ScriptStep.run(opts, context, limits) |> normalise()

      {:error, reasons} ->
        {:refused, reasons}
    end
  end

  defp normalise({:ok, body, summary}), do: {:ok, body, summary}
  defp normalise({:ok, body, summary, extras}), do: {:ok, body, Map.merge(summary, extras)}
  defp normalise({:error, type, message}), do: {:error, to_string(type), message, %{}}
  defp normalise({:error, type, message, extra}), do: {:error, to_string(type), message, extra}
  defp normalise(other), do: other

  @doc """
  What `engine` must give for case `c`: its `expect` on Luerl; on the
  native engine real Lua 5.4's (`lua54:`) where the case records one,
  except where the case pins the native engine to Luerl's (`native:
  :luerl`, where the native engine's prelude or host copies Luerl:
  `pairs` order, what save refuses) or to a result of its own
  (`native:`, where the host rewrites 5.4's text: error positions).
  """
  def expect(c, engine) when engine in [:luerl, :luerl_lazy], do: c.expect
  def expect(%{native: :luerl} = c, :native), do: c.expect

  def expect(c, :native) do
    case {c.expect, Map.get(c, :native, Map.get(c, :lua54))} do
      {expect, nil} -> expect
      # 5.4's message for an error of the same type.
      {{:error, type, _message}, "line " <> _ = message} -> {:error, type, message}
      {_expect, native} -> native
    end
  end

  @doc "The case at `index` in `group`."
  def case(group, index) do
    {^group, cases} = List.keyfind(groups(), group, 0)
    Enum.at(cases, index)
  end

  @doc "Whether `result` meets the case's expectation."
  def meets?(result, expect)

  def meets?({:ok, body, _summary}, expect) when is_binary(expect), do: body == expect

  def meets?({:ok, body, summary}, {:ok, expect, extras}),
    do: body == expect and Enum.all?(extras, fn {k, v} -> Map.get(summary, k) == v end)

  def meets?({:error, type, _message, _extra}, {:error, expect}), do: type == to_string(expect)

  def meets?({:error, type, message, _extra}, {:error, expect, %Regex{} = pattern}),
    do: type == to_string(expect) and message =~ pattern

  def meets?({:error, type, message, _extra}, {:error, expect, prefix}),
    do: type == to_string(expect) and String.starts_with?(message, prefix)

  def meets?({:error, type, message, extra}, {:error, expect, prefix, extras}),
    do:
      meets?({:error, type, message, extra}, {:error, expect, prefix}) and
        Enum.all?(extras, fn {k, v} -> Map.get(extra, k) == v end)

  def meets?(result, {:skip, reason}), do: result == {:skip, reason}
  def meets?(result, {:match, fun}), do: fun.(result)
  def meets?(_result, _expect), do: false

  # Builds a case: `c(id, source, expect, opts)`.
  defp c(id, source, expect, opts \\ []),
    do: opts |> Map.new() |> Map.merge(%{id: id, source: source, expect: expect})

  # A case whose source returns `string.format(args)`.
  defp fmt(id, args, expect, opts \\ []),
    do: c(id, "return string.format(#{args})", expect, opts)

  # A case whose source returns `json.encode` of an expression.
  defp j(id, expression, expect, opts \\ []),
    do: c(id, "return json.encode(#{expression})", expect, opts)

  @doc "Every case, grouped: `[{group, [case]}]`."
  def groups do
    [
      {"numbers", numbers()},
      {"string.format", format()},
      {"strings", strings()},
      {"patterns", patterns()},
      {"utf8", utf8()},
      {"tables", tables()},
      {"language", language()},
      {"metatables", metatables()},
      {"json", json()},
      {"helpers obj arr map merge blank", builders()},
      {"xml", xml()},
      {"time and random", time_random()},
      {"os", os()},
      {"sandbox", sandbox()},
      {"errors", errors()},
      {"results", results()},
      {"inputs", inputs()},
      {"records", records()},
      {"limits", limits()}
    ]
  end

  defp numbers do
    [
      c("integer tostring", "return tostring(1)", "1"),
      c("float tostring", "return tostring(1.0)", "1.0"),
      c("division is float", "return tostring(10 / 2)", "5.0"),
      c("fraction", "return tostring(3 / 2)", "1.5"),
      c("floor division of integers", "return tostring(7 // 2)", "3"),
      c("floor division of a float", "return tostring(7.0 // 2)", "3.0"),
      c("negative floor division", "return tostring(-7 // 2)", "-4"),
      c(
        "modulo",
        "return tostring(7 % 3) .. ',' .. tostring(-7 % 3) .. ',' .. tostring(7 % -3)",
        "1,2,-2"
      ),
      c("float modulo", "return tostring(7.5 % 2)", "1.5"),
      c("power is float", "return tostring(2 ^ 10)", "1024.0"),
      c("large float", "return tostring(1e15)", "1.0e15",
        lua54: "1e+15",
        note: "as pi, in Erlang's exponent form"
      ),
      c("huge float", "return tostring(1e100)", "1.0e100",
        lua54: "1e+100",
        note: "as large float"
      ),
      c("small float", "return tostring(0.1)", "0.1"),
      c("third", "return tostring(1 / 3)", "0.3333333333333333",
        lua54: "0.33333333333333",
        note: "as pi"
      ),
      c("14 digits", "return tostring(100000000000000)", "100000000000000"),
      c("negative zero", "return tostring(-0.0)", "-0.0"),
      c(
        "inf",
        "return tostring(math.huge) .. ',' .. tostring(-math.huge)",
        "1.7976931348623157e308,-1.7976931348623157e308",
        lua54: "inf,-inf",
        note: "Luerl has no infinity: math.huge is the largest float"
      ),
      c(
        "nan is not itself",
        "local n = 0/0 return tostring(n ~= n)",
        {:error, :script_error, "line 1: bad arithmetic"},
        lua54: "true",
        note: "Luerl has no NaN: 0/0 raises"
      ),
      c("maxinteger", "return tostring(math.maxinteger)", "9223372036854775807"),
      c("mininteger", "return tostring(math.mininteger)", "-9223372036854775808"),
      c(
        "integer wrap past maxinteger",
        "return tostring(math.maxinteger + 1 == math.mininteger)",
        "false",
        lua54: "true",
        note: "Luerl's integers are bignums: no wrap"
      ),
      c(
        "math.type",
        ~S|return tostring(math.type(1)) .. tostring(math.type(1.0)) .. tostring(math.type("1"))|,
        "integerfloatnil"
      ),
      c(
        "math.tointeger",
        "return tostring(math.tointeger(3.0)) .. tostring(math.tointeger(3.5))",
        "3nil"
      ),
      c("integer equals float", "return tostring(1 == 1.0)", "true"),
      c(
        "string coerced in arithmetic",
        ~S|return tostring("10" + 1) .. ',' .. tostring("3.0" + 1)|,
        "11.0,4.0",
        lua54: "11,4.0",
        note: "Luerl coerces a numeric string to a float in arithmetic"
      ),
      c("number concatenated", "return 10 .. '|' .. 1.5 .. '|' .. 2.0", "10|1.5|2.0"),
      c(
        "floor and ceil are integers",
        "return tostring(math.floor(3.7)) .. tostring(math.ceil(3.2))",
        "34"
      ),
      c(
        "abs max min",
        "return tostring(math.abs(-3)) .. tostring(math.max(1, 2.5)) .. tostring(math.min(4, 2))",
        "32.52"
      ),
      c("fmod", "return tostring(math.fmod(7, 3)) .. ',' .. tostring(math.fmod(-7, 3))", "1,-1"),
      c("sqrt", "return tostring(math.sqrt(16))", "4.0"),
      c("pi", "return tostring(math.pi)", "3.141592653589793",
        lua54: "3.1415926535898",
        note: "Luerl writes floats shortest round-trip; 5.4 with %.14g"
      ),
      c(
        "bitwise",
        "return tostring(3 | 4) .. tostring(6 & 3) .. tostring(5 ~ 1) .. tostring(~0)",
        "724-1"
      ),
      c(
        "shifts",
        "return tostring(1 << 62) .. ',' .. tostring(256 >> 4)",
        "4611686018427387904,16"
      ),
      c(
        "float division by zero",
        "return tostring(5 // 0.0) .. ',' .. tostring(-5 / 0)",
        {:error, :script_error, "line 1: bad arithmetic"},
        lua54: "inf,-inf",
        note: "Luerl raises on a float division by zero"
      ),
      c("integer division by zero", "return tostring(5 // 0)", {:error, :script_error}),
      c("modulo by zero", "return tostring(5 % 0)", {:error, :script_error}),
      c(
        "tonumber",
        ~S|return json.encode(arr(tonumber("0x10"), tonumber("10", 2), tonumber("  5  "), tonumber("5e2"), tonumber("1.0"), tonumber("abc") == nil))|,
        ~S|[16,2,5,500.0,1.0,true]|
      ),
      c(
        "tonumber of a number",
        "return tostring(tonumber(7)) .. tostring(tonumber(7.5))",
        "77.5"
      ),
      c(
        "math.ult",
        "return tostring(math.ult(1, -1))",
        {:error, :script_error, "line 1: attempt to call a nil value"},
        lua54: "true",
        note: "Luerl has no math.ult"
      ),
      c(
        "for loop integers",
        "local t = {} for i = 1, 3 do t[#t+1] = tostring(i) end return table.concat(t, ',')",
        "1,2,3"
      ),
      c(
        "for loop float step",
        "local t = {} for i = 1, 2, 0.5 do t[#t+1] = tostring(i) end return table.concat(t, ',')",
        "1,1.5,2.0",
        lua54: "1.0,1.5,2.0",
        note: "Luerl keeps the integer start of a float loop"
      ),
      c(
        "for loop counting down",
        "local t = {} for i = 3, 1, -1 do t[#t+1] = i end return table.concat(t, ',')",
        "3,2,1"
      ),
      c("float key normalised", "local t = {} t[1.0] = 'a' return tostring(t[1])", "a")
    ]
  end

  defp format do
    [
      fmt("%5.2f", ~S|"%5.2f", 3.14159|, " 3.14"),
      fmt("%d of a float with an integer value", ~S|"%d", 3.0|, "3"),
      c("%d of a fraction", ~S|return string.format("%d", 3.5)|, {:error, :script_error}),
      fmt("%05d", ~S|"%05d", 42|, "00042"),
      fmt("%+d", ~S|"%+d", 5|, "+5"),
      fmt("%x %X %o", ~S|"%x %X %o", 255, 255, 8|, "ff FF 10"),
      fmt("%e", ~S|"%e", 12345.678|, "1.234568e+4",
        lua54: "1.234568e+04",
        note: "Luerl writes one exponent digit"
      ),
      fmt("%g large", ~S|"%g", 1e20|, "1.00000e+20", lua54: "1e+20", note: "Luerl's %g is wrong"),
      fmt("%g small", ~S|"%g", 0.0001|, "1.00000e-4",
        lua54: "0.0001",
        note: "Luerl's %g is %e with six digits"
      ),
      fmt("%g integer", ~S|"%g", 100|, "100.000", lua54: "100", note: "Luerl's %g is wrong"),
      fmt("%.3f", ~S|"%.3f", 2/3|, "0.667"),
      fmt("%s of numbers", ~S|"%s %s", 1, 1.0|, "1 1.0"),
      fmt("%s of nil and bools", ~S|"%s %s", nil, true|, "nil true"),
      fmt("%-5s|", ~S{"%-5s|", "ab"}, "ab   |"),
      fmt("%5s", ~S|"%5s", "ab"|, "   ab"),
      fmt("%.2s", ~S|"%.2s", "abc"|, "ab"),
      fmt("%c", ~S|"%c%c", 72, 105|, "Hi"),
      fmt("%%", ~S|"100%%"|, "100%"),
      fmt("%q", ~S|"%q", 'a"b\n'|, "\"a\\\"b\\\n\""),
      fmt("%i", ~S|"%i", 7|, "7"),
      c("too few arguments", ~S|return string.format("%d")|, {:error, :script_error})
    ]
  end

  defp strings do
    [
      c("length in bytes", ~S|return tostring(#"åäö")|, "6"),
      c("upper lower", ~S|return ("Ab"):upper() .. ("Ab"):lower()|, "ABab"),
      c(
        "sub",
        ~S|return string.sub("hello", 2, -2) .. "," .. string.sub("hello", -3) .. "," .. ("hello"):sub(10)|,
        "ell,llo,"
      ),
      c("byte char", ~S|return tostring(string.byte("A")) .. string.char(72, 105)|, "65Hi"),
      c("byte range", ~S|return table.concat({string.byte("abc", 1, -1)}, ",")|, "97,98,99"),
      c("rep", ~S{return string.rep("ab", 3, ",") .. "|" .. string.rep("x", 0)}, "ab,ab,ab|"),
      c("reverse", ~S|return string.reverse("abc")|, "cba"),
      c("len", ~S|return tostring(string.len("abc"))|, "3"),
      c("method on a literal", ~S|return ("%d-%d"):format(1, 2)|, "1-2"),
      c(
        "string metatable index",
        ~S|return tostring(getmetatable("").__index == string)|,
        "true"
      ),
      c(
        "comparison",
        ~S|return tostring("a" < "b") .. tostring("Z" < "a") .. tostring("abc" < "abd")|,
        "truetruetrue"
      ),
      c("bytes survive", "return res.body .. '!'", <<0, 255, ?a, ?!>>, body: <<0, 255, ?a>>),
      c("long string", "return [[a\nb]] .. [==[c]]d]==]", "a\nbc]]d"),
      c("escapes", ~S|return "\65\x42\u{43}"|, "ABC"),
      c("z escape", ~S|return "a\z
         b"|, {:match, &match?({:refused, _}, &1)},
        native: :luerl,
        lua54: "ab",
        note: "Luerl does not compile the \\z escape"
      )
    ]
  end

  defp patterns do
    [
      c("find", ~S|local a, b = string.find("hello", "l") return a .. "," .. b|, "3,3"),
      c("find plain", ~S|return tostring(string.find("a.b", ".", 1, true))|, "2"),
      c("find with init", ~S|return tostring(string.find("abcabc", "b", 3))|, "5"),
      c("find nothing", ~S|return tostring(string.find("abc", "z"))|, "nil"),
      c(
        "find with captures",
        ~S|return table.concat({string.find("key=val", "(%w+)=(%w+)")}, ",")|,
        "1,7,key,val"
      ),
      c("match", ~S|local k, v = string.match("key=val", "(%w+)=(%w+)") return k .. v|, "keyval"),
      c("match position capture", ~S|return tostring(string.match("hello", "()ll"))|, "3"),
      c("gsub count", ~S|local s, n = string.gsub("hello", "l", "L") return s .. n|, "heLLo2"),
      c("gsub limit", ~S|return (string.gsub("aaa", "a", "b", 2))|, "bba"),
      c(
        "gsub with captures",
        ~S|return (string.gsub("a=1, b=2", "(%w+)=(%w+)", "%2=%1"))|,
        "1=a, 2=b"
      ),
      c("gsub whole match", ~S|return (string.gsub("abc", "%w", "<%0>"))|, "<a><b><c>"),
      c("gsub with a table", ~S|return (string.gsub("$a $b", "%$(%w+)", {a = "1"}))|, "1 $b"),
      c(
        "gsub with a function",
        ~S|return (string.gsub("1 2", "%d", function(d) return d * 2 end))|,
        "2.0 4.0",
        lua54: "2 4",
        note: "Luerl coerces a numeric string to a float in arithmetic"
      ),
      c(
        "gsub function returning false keeps",
        ~S|return (string.gsub("ab", "%w", function(c) if c == "a" then return false end return "X" end))|,
        "aX"
      ),
      c("balanced", ~S|return string.match("f(a(b)c)d", "%b()")|, "(a(b)c)"),
      c(
        "frontier",
        ~S|return (string.gsub("THE (quick) fox", "%f[%a]%a+", "W"))|,
        {:error, :script_error, "line 1: malformed pattern"},
        lua54: "W (W) W",
        note: "Luerl has no %f frontier pattern"
      ),
      c(
        "anchors",
        ~S|return tostring(string.match("abc", "^b")) .. string.match("abc", "c$")|,
        "nilc"
      ),
      c(
        "classes",
        ~S|return string.match("  x1_  ", "^%s*(.-)%s*$") .. string.match("a1", "%d")|,
        "x1_1"
      ),
      c("sets", ~S|return (string.gsub("a-b.c", "[%-%.]", "_"))|, "a_b_c"),
      c(
        "lazy and greedy",
        ~S|return string.match("<a><b>", "<(.-)>") .. string.match("<a><b>", "<(.*)>")|,
        "aa><b"
      ),
      c(
        "gmatch",
        ~S|local t = {} for k, v in string.gmatch("a=1, b=2", "(%w+)=(%w+)") do t[#t+1] = k .. v end return table.concat(t, ",")|,
        "a1,b2"
      ),
      c(
        "gmatch empty matches",
        ~S|local t = {} for w in string.gmatch("a,,b", "[^,]*") do t[#t+1] = "<" .. w .. ">" end return table.concat(t)|,
        "<a><><b>"
      ),
      c("malformed pattern", ~S|return string.match("a", "[a")|, {:error, :script_error})
    ]
  end

  defp utf8 do
    [
      c("char", "return utf8.char(229, 8364)", "å€"),
      c("len", ~S|return tostring(utf8.len("åäö"))|, "3"),
      c("codepoint", ~S|return tostring(utf8.codepoint("å"))|, "229"),
      c(
        "codes",
        ~S|local t = {} for p, c in utf8.codes("aå") do t[#t+1] = p .. ":" .. c end return table.concat(t, ",")|,
        "1:97,3:229",
        lua54: "1:97,2:229",
        note: "Luerl's utf8.codes gives the position after the character"
      ),
      c(
        "offset",
        ~S|return tostring(utf8.offset("aåb", 3))|,
        {:error, :script_error, "line 1: {'NYI',offset}"},
        lua54: "4",
        note: "Luerl has no utf8.offset"
      ),
      c("len of invalid", ~S|return tostring(utf8.len("\xff"))|, "nil")
    ]
  end

  defp tables do
    [
      c(
        "insert remove",
        "local t = {1, 2} table.insert(t, 3) table.insert(t, 1, 0) local r = table.remove(t) return table.concat(t, ',') .. '|' .. r",
        "0,1,2|3"
      ),
      c(
        "remove first",
        "local t = {1, 2, 3} table.remove(t, 1) return table.concat(t, ',')",
        "2,3"
      ),
      c("concat numbers", ~S|return table.concat({1, 2.5, "x"}, "-")|, "1-2.5-x"),
      c("concat range", ~S|return table.concat({"a", "b", "c"}, ",", 2, 3)|, "b,c"),
      c("concat of a table value", ~S|return table.concat({{}})|, {:error, :script_error}),
      c("sort", "local t = {3, 1, 2} table.sort(t) return table.concat(t, ',')", "1,2,3"),
      c(
        "sort with a comparator",
        "local t = {3, 1, 2} table.sort(t, function(a, b) return a > b end) return table.concat(t, ',')",
        "3,2,1"
      ),
      c(
        "sort strings",
        ~S|local t = {"b", "a", "C"} table.sort(t) return table.concat(t, ",")|,
        "C,a,b"
      ),
      c("unpack", "return table.concat({table.unpack({1, 2, 3}, 2)}, ',')", "2,3"),
      c("pack", "local p = table.pack(1, nil, 3) return tostring(p.n)", "3"),
      c(
        "move",
        "local t = table.move({1, 2, 3}, 1, 3, 2, {}) return tostring(t[1]) .. t[2] .. t[4]",
        {:error, :script_error, "line 1: attempt to call a nil value"},
        lua54: "nil13",
        note: "Luerl has no table.move"
      ),
      c("length", ~S"return tostring(#{1, 2, 3})", "3"),
      c(
        "ipairs stops at nil",
        "local n = 0 for _ in ipairs({1, 2, nil, 4}) do n = n + 1 end return tostring(n)",
        "2"
      ),
      c("next of empty", "return tostring(next({}))", "nil"),
      c(
        "pairs visits all",
        "local t = {a = 1, b = 2, 10, 20} local s = 0 for _, v in pairs(t) do s = s + v end return tostring(s)",
        "33"
      ),
      c(
        "pairs on an array in order",
        "local t = {} for k, v in pairs({'a', 'b', 'c'}) do t[#t+1] = k .. v end return table.concat(t, ',')",
        "1a,2b,3c"
      )
    ]
  end

  defp language do
    [
      c(
        "varargs",
        "local function f(...) return select('#', ...) end return tostring(f(1, nil, 3))",
        "3.0",
        lua54: "3",
        note: "Luerl's select('#') is a float"
      ),
      c("select negative", "return tostring(select(-1, 'a', 'b'))", "b"),
      c(
        "closures",
        "local function counter() local n = 0 return function() n = n + 1 return n end end local c = counter() c() return tostring(c())",
        "2"
      ),
      c(
        "recursive local function",
        "local function fact(n) if n <= 1 then return 1 end return n * fact(n - 1) end return tostring(fact(10))",
        "3628800"
      ),
      c("multiple assignment", "local a, b = 1, 2 a, b = b, a return a .. b", "21"),
      c(
        "goto",
        "local i = 0 ::top:: i = i + 1 if i < 3 then goto top end return tostring(i)",
        {:match,
         &match?({:refused, ["Script does not compile: line 1: goto and labels" <> _]}, &1)},
        native: :luerl,
        lua54: "3",
        note: "Luerl has no goto: refused at save"
      ),
      c("repeat until", "local i = 0 repeat i = i + 1 until i >= 3 return tostring(i)", "3"),
      c(
        "while break",
        "local i = 0 while true do i = i + 1 if i == 5 then break end end return tostring(i)",
        "5"
      ),
      c(
        "and or",
        "return tostring(nil or 'x') .. tostring(false and 1) .. tostring(1 and 2)",
        "xfalse2"
      ),
      c(
        "integer for with large bound",
        "local n = 0 for i = math.maxinteger - 2, math.maxinteger do n = n + 1 end return tostring(n)",
        "3"
      ),
      c(
        "string to number comparison fails",
        ~S|return tostring(1 < "2")|,
        {:error, :script_error}
      ),
      c(
        "pcall success",
        "local ok, v = pcall(function() return 7 end) return tostring(ok) .. v",
        "true7"
      ),
      c(
        "pcall error value",
        ~S|local ok, e = pcall(error, {code = 1}) return tostring(ok) .. e.code|,
        {:error, :script_error, "line 1: bad argument"},
        lua54: "false1",
        note: "Luerl's pcall(error, t) loses the table"
      ),
      c("pcall error string level 0", ~S|local ok, e = pcall(error, "x", 0) return e|, "x"),
      c(
        "error message carries a position",
        ~S|local ok, e = pcall(function() error("x") end) return e|,
        "x",
        lua54: "[string \"script\"]:1: x",
        native: "script:1: x",
        note:
          "Luerl's error() adds no position to the message a pcall catches; the native engine names its chunk script"
      ),
      c(
        "xpcall handler",
        ~S|return select(2, xpcall(function() error({1}) end, function(e) return "handled" end))|,
        {:error, :script_error, "line 1: attempt to call a nil value"},
        lua54: "handled",
        note: "Luerl has no xpcall"
      ),
      c(
        "type",
        ~S|return type(nil) .. type(1) .. type("") .. type({}) .. type(print or type) .. type(true)|,
        "nilnumberstringtablefunctionboolean"
      ),
      c("tostring of a table", "return tostring({})", {:match, &table_address?/1}),
      c("rawequal rawlen", "return tostring(rawequal('a', 'a')) .. rawlen({1, 2})", "true2"),
      c("_G holds globals", "x_global = 5 return tostring(_G.x_global)", "5"),
      c(
        "integer keys and string keys differ",
        ~S|local t = {} t[1] = "a" t["1"] = "b" return t[1] .. t["1"]|,
        "ab"
      ),
      c(
        "coroutine absent or working",
        ~S|return tostring(coroutine == nil or coroutine.wrap(function() coroutine.yield(1) end)() == 1)|,
        "true"
      )
    ]
  end

  defp metatables do
    [
      c(
        "__index table",
        "local t = setmetatable({}, {__index = {a = 1}}) return tostring(t.a)",
        "1"
      ),
      c(
        "__index function",
        "local t = setmetatable({}, {__index = function(_, k) return k .. '!' end}) return t.x",
        "x!"
      ),
      c(
        "__newindex",
        "local log = {} local t = setmetatable({}, {__newindex = function(_, k, v) log[#log+1] = k end}) t.a = 1 return log[1] .. tostring(rawget(t, 'a'))",
        "anil"
      ),
      c(
        "arithmetic metamethods",
        "local mt = {__add = function(a, b) return a.v + b.v end} local a = setmetatable({v = 1}, mt) local b = setmetatable({v = 2}, mt) return tostring(a + b)",
        "3"
      ),
      c(
        "__eq __lt __le",
        "local mt = {__eq = function() return true end, __lt = function() return true end, __le = function() return false end} local a, b = setmetatable({}, mt), setmetatable({}, mt) return tostring(a == b) .. tostring(a < b) .. tostring(a <= b)",
        "truetruefalse"
      ),
      c(
        "__concat",
        "local t = setmetatable({}, {__concat = function() return 'cat' end}) return t .. 'x'",
        "cat"
      ),
      c(
        "__call",
        "local t = setmetatable({}, {__call = function(_, x) return x * 2 end}) return tostring(t(4))",
        "8"
      ),
      c(
        "__tostring",
        "local t = setmetatable({}, {__tostring = function() return 'T' end}) return tostring(t)",
        "T"
      ),
      c(
        "__len",
        "local t = setmetatable({}, {__len = function() return 9 end}) return tostring(#t)",
        "9"
      ),
      c(
        "__unm",
        "local t = setmetatable({}, {__unm = function() return 'neg' end}) return -t",
        "neg"
      ),
      c(
        "setmetatable returns its table",
        "local t = {} return tostring(setmetatable(t, {}) == t)",
        "true"
      ),
      c(
        "__metatable protects",
        "local t = setmetatable({}, {__metatable = 'locked'}) return getmetatable(t)",
        "locked"
      ),
      c(
        "__pairs",
        "local t = setmetatable({}, {__pairs = function(t) return function(_, k) if not k then return 1, 'one' end end, t, nil end}) local s = '' for k, v in pairs(t) do s = s .. k .. v end return s",
        "1one"
      )
    ]
  end

  defp json do
    [
      j(
        "round trip keeps key order",
        ~S|json.decode('{"b":1,"a":2,"c":{"z":1,"y":2}}')|,
        ~S|{"b":1,"a":2,"c":{"z":1,"y":2}}|
      ),
      j(
        "eager round trip keeps key order",
        ~S|json.decode('{"b":1,"a":2}', {lazy = false})|,
        ~S|{"b":1,"a":2}|
      ),
      j(
        "added keys follow",
        ~S|(function() local o = json.decode('{"b":1}') o.a = 2 return o end)()|,
        ~S|{"b":1,"a":2}|
      ),
      j(
        "removed key",
        ~S|(function() local o = json.decode('{"b":1,"a":2}') o.b = nil return o end)()|,
        ~S|{"a":2}|
      ),
      j(
        "empty object and array survive",
        ~S|json.decode('{"o":{},"a":[]}')|,
        ~S|{"o":{},"a":[]}|
      ),
      j("empty table is", "{}", ~S|{}|,
        lua54: ~S|{}|,
        note: "Script's rule: an empty unmarked table is an object"
      ),
      j("null", ~S|json.decode('{"a":null,"b":[null]}')|, ~S|{"a":null,"b":[null]}|),
      c(
        "null is json.null",
        ~S|return tostring(json.decode('{"a":null}').a == json.null)|,
        "true"
      ),
      c("tostring of null", ~S|return tostring(json.null)|, "null"),
      j(
        "numbers",
        ~S|json.decode('[1, 1.0, 1.5, 1e3, -0, 0.1, -2]')|,
        ~S|[1,1.0,1.5,1.0e3,0,0.1,-2]|
      ),
      j("big integer", ~S|json.decode('[12345678901234567890]')|, ~S|[12345678901234567890]|,
        lua54: ~S|[1.2345678901234567e19]|,
        note: "past int64 a 5.4 integer is a float"
      ),
      j("float written", "arr(2.0, 0.5, 1e20, 1/3)", ~S|[2.0,0.5,1.0e20,0.3333333333333333]|),
      c(
        "decoded number types",
        ~S|local t = json.decode('[1, 1.0]') return math.type(t[1]) .. math.type(t[2])|,
        "integerfloat"
      ),
      j(
        "strings",
        ~S|arr("a\"b", "line\nnext", "tab\t", "\1", "/", "å", "€")|,
        ~S|["a\"b","line\nnext","tab\t","\u0001","/","å","€"]|
      ),
      j("unicode escapes decoded", ~S|json.decode('["\\u00e5\\ud83d\\ude00"]')|, ~S|["å😀"]|),
      j("nested arrays", ~S|json.decode('[[1,[2,[3]]]]')|, ~S|[[1,[2,[3]]]]|),
      j("array from a sequence", "{1, 2, 3}", ~S|[1,2,3]|),
      j("object from string keys", "{a = 1}", ~S|{"a":1}|),
      j("integer keys with a hole", "{[1] = 'a', [3] = 'c'}", {:match, &object_or_array?/1}),
      j("mixed table", "{1, a = 2}", {:match, &object_or_array?/1}),
      c(
        "function cannot be JSON",
        "return json.encode({f = function() end})",
        {:error, :script_error, "line 1: json.encode: "}
      ),
      c(
        "boolean key cannot be JSON",
        "return json.encode({[true] = 1})",
        {:error, :script_error, "line 1: json.encode: "}
      ),
      c(
        "self reference",
        "local t = {} t.t = t return json.encode(t)",
        {:error, :script_error, "line 1: json.encode: "}
      ),
      c(
        "malformed text",
        ~S|return json.decode('{bad')|,
        {:error, :script_error, "line 1: json.decode"}
      ),
      c(
        "text after the value",
        ~S|return json.decode('{} x')|,
        {:error, :script_error, "line 1: json.decode"}
      ),
      c("a scalar decodes", ~S|return tostring(json.decode('5')) .. json.decode('"s"')|, "5s"),
      c(
        "length and ipairs",
        ~S|local t = json.decode('[1,2,3]') local s = 0 for _, v in ipairs(t) do s = s + v end return #t .. "," .. s|,
        "3,6"
      ),
      c(
        "pairs follows key order",
        ~S|local t = {} for k in pairs(json.decode('{"z":1,"a":2,"m":3}')) do t[#t+1] = k end return table.concat(t, ",")|,
        "a,m,z",
        native: :luerl,
        lua54: "z,a,m",
        note:
          "Luerl iterates every table in sorted key order (Erlang map order); 5.4 in hash order",
        note: "5.4 hash order is unspecified; the native engine must give key order"
      ),
      c(
        "pairs follows key order, eager",
        ~S|local t = {} for k in pairs(json.decode('{"z":1,"a":2,"m":3}', {lazy = false})) do t[#t+1] = k end return table.concat(t, ",")|,
        "a,m,z",
        native: :luerl,
        lua54: "z,a,m",
        note: "as above"
      ),
      c(
        "getmetatable answers the marker",
        ~S|local o = json.decode('{"a":{}}') return tostring(getmetatable(o) ~= nil)|,
        "true"
      ),
      c(
        "big body read lazily",
        ~S|local t = json.decode(res.body) return tostring(t[500].id)|,
        "500",
        body:
          "[" <>
            Enum.map_join(1..1000, ",", &~s({"id":#{&1},"pad":"#{String.duplicate("x", 20)}"})) <>
            "]"
      ),
      j(
        "omit nulls",
        ~S|json.decode('{"a":null,"b":[null],"c":1}'), {omit_nulls = "all"}|,
        ~S|{"b":[],"c":1}|
      ),
      j(
        "omit empty",
        ~S|json.decode('{"a":{},"b":[],"c":""}'), {omit_empty = true}|,
        ~S|{"c":""}|,
        lua54: ~S|{"c":""}|,
        note: "an empty string is not empty to omit_empty (Script's rule, both engines)"
      ),
      c(
        "json.encode sets the content type",
        ~S|return json.encode(obj("a", 1))|,
        {:ok, ~S|{"a":1}|, %{content_type: "application/json"}},
        context: %{content_type: "text/plain"}
      ),
      c(
        "json.encode keeps a JSON content type",
        ~S|return json.encode(obj("a", 1))|,
        {:ok, ~S|{"a":1}|, %{}},
        context: %{content_type: "application/vnd.x+json"}
      )
    ]
  end

  defp builders do
    [
      j("obj keeps order", ~S|obj("b", 1, "a", 2)|, ~S|{"b":1,"a":2}|),
      j(
        "obj with nil",
        ~S|obj("a", nil, "b", 1)|,
        {:match, &body_in?(&1, [~S|{"a":null,"b":1}|, ~S|{"b":1}|])}
      ),
      j("empty obj", "obj()", "{}"),
      j("arr", "arr(1, 'x', true)", ~S|[1,"x",true]|),
      j("empty arr", "arr()", "[]"),
      j("arr with nil", "arr(1, nil, 3)", {:match, &body_in?(&1, [~S|[1,null,3]|, ~S|[1,3]|])}),
      j("map", "map({1, 2, 3}, function(x) return x * 2 end)", "[2,4,6]"),
      j(
        "map over decoded records",
        ~S|map(json.decode('[{"a":1},{"a":2}]'), function(r) return obj("b", r.a) end)|,
        ~S|[{"b":1},{"b":2}]|
      ),
      j("map of an empty array", "map(arr(), function(x) return x end)", "[]"),
      j(
        "merge",
        ~S|merge(obj("a", 1, "c", obj("x", 1)), obj("b", 2, "c", obj("y", 2)))|,
        ~S|{"a":1,"c":{"x":1,"y":2},"b":2}|
      ),
      c(
        "blank",
        ~S|return tostring(blank(nil)) .. tostring(blank("")) .. tostring(blank(json.null)) .. tostring(blank(0)) .. tostring(blank("x"))|,
        "truetruetruefalsefalse"
      ),
      j("omit_blank in obj", ~S|obj("a", omit_blank(""), "b", omit_blank("x"))|, ~S|{"b":"x"}|),
      j("omit_blank in arr", ~S|arr(omit_blank(nil), 1)|, "[1]"),
      c("map with a bad argument", "return map(1, 2)", {:error, :script_error, "line 1: map: "})
    ]
  end

  defp xml do
    [
      c("round trip", ~S|return xml.encode(xml.decode(res.body))|, ~S|<a x="1"><b>t</b><c/></a>|,
        body: ~S|<a x="1"><b>t</b><c/></a>|
      ),
      c(
        "find and text",
        ~S|local d = xml.decode(res.body) return xml.text(xml.find(d, "b"))|,
        "t",
        body: ~S|<a><b>t</b></a>|
      ),
      c("findall", ~S|local d = xml.decode(res.body) return tostring(#xml.findall(d, "b"))|, "2",
        body: ~S|<a><b/><b/><c/></a>|
      ),
      c("attr", ~S|return xml.attr(xml.decode(res.body), "x")|, "1", body: ~S|<a x="1"/>|),
      c(
        "element builds",
        ~S|return xml.encode(xml.element("p", obj("k", "v"), {"t & u"}))|,
        ~S|<p k="v">t &amp; u</p>|
      ),
      c("doctype refused", ~S|return xml.encode(xml.decode(res.body))|, {:error, :script_error},
        body: ~S|<!DOCTYPE a [<!ENTITY e "x">]><a>&e;</a>|
      ),
      c(
        "totable",
        ~S|return json.encode(xml.totable(xml.decode(res.body)))|,
        {:match, &ok_body?/1},
        body: ~S|<a><b>1</b></a>|
      )
    ]
  end

  defp time_random do
    [
      c(
        "now is ISO",
        "return now()",
        {:match, &body_matches?(&1, ~r/^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$/)}
      ),
      c("time.add", ~S|return time.add("2026-01-01T00:00:00Z", 3600)|, "2026-01-01T01:00:00Z"),
      c("time.add a number", "return tostring(time.add(1000, 60))", "1060"),
      c(
        "uuid",
        "return uuid()",
        {:match,
         &body_matches?(
           &1,
           ~r/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/
         )}
      ),
      c(
        "seeded random repeats",
        ~S|random.seed("x") local a = random.int(1, 1000000) random.seed("x") return tostring(a == random.int(1, 1000000))|,
        "true"
      ),
      c(
        "seeded sequence is pinned",
        ~S|random.seed("conformance") return json.encode(arr(random.int(1, 1000000), random.string(6), uuid(), random.pick({"a", "b", "c"})))|,
        {:match, &ok_body?/1},
        note:
          "pinned to Luerl's :exsss sequence once recorded; the native engine must give the same"
      ),
      c(
        "random.int range",
        "for _ = 1, 50 do local n = random.int(1, 3) if n < 1 or n > 3 then return 'out' end end return 'in'",
        "in"
      ),
      c(
        "random.string alphabet",
        ~S|return random.string(8, "ab")|,
        {:match, &body_matches?(&1, ~r/^[ab]{8}$/)}
      ),
      c(
        "random.int bad range",
        "return random.int(5, 1)",
        {:error, :script_error, ~r/random\.int/}
      )
    ]
  end

  defp os do
    [
      c(
        "os holds only its date functions",
        "local ks = {} for k in pairs(os) do ks[#ks + 1] = k end table.sort(ks) return table.concat(ks, ',')",
        "clock,date,difftime,time"
      ),
      c("os.date UTC", ~S|return os.date("%Y-%m-%d %H:%M:%S", 86400)|, "1970-01-02 00:00:00"),
      c("os.date !", ~S|return os.date("!%Y", 0)|, "1970"),
      c(
        "os.date table",
        ~S|local t = os.date("*t", 0) return t.year .. "-" .. t.month .. "-" .. t.day .. "-" .. tostring(t.isdst)|,
        "1970-1-1-false"
      ),
      c(
        "os.date week numbers",
        ~S|return os.date("%W %U %j %a %b", 1767225600)|,
        "00 00 001 Thu Jan"
      ),
      c(
        "os.time of a table",
        "return tostring(os.time({year = 2020, month = 1, day = 1, hour = 0}))",
        "1577836800"
      ),
      c(
        "os.time rolls over",
        "return tostring(os.time({year = 2020, month = 13, day = 1, hour = 0}))",
        "1609459200"
      ),
      c("os.time is an integer", "return math.type(os.time())", "integer"),
      c("os.difftime", "return tostring(os.difftime(5, 3))", "2.0"),
      c("os.clock is a number", "return type(os.clock())", "number"),
      c(
        "os.date refuses an unknown conversion",
        ~S|return os.date("%Q", 0)|,
        {:error, :script_error}
      )
    ]
  end

  defp sandbox do
    gone =
      for name <-
            ~w(io file package require load loadfile loadstring dofile print eprint debug collectgarbage) do
        c("#{name} is gone", "return tostring(rawget(_G, '#{name}') == nil)", "true")
      end

    gone ++
      [
        c(
          "string.dump is gone",
          ~S|return tostring(string.dump == nil and ("x").dump == nil)|,
          "true"
        ),
        c(
          "os.execute is gone",
          "return tostring(os.execute == nil and os.getenv == nil and os.exit == nil)",
          "true"
        ),
        c("no state between calls, first", "leak = (leak or 0) + 1 return tostring(leak)", "1"),
        c("no state between calls, again", "leak = (leak or 0) + 1 return tostring(leak)", "1")
      ]
  end

  defp errors do
    [
      c(
        "runtime error line",
        "local a = 1\nlocal t = nil\nreturn t.field",
        {:error, :script_error, ~r/^line 3: .*field/},
        lua54: "line 3: attempt to index a nil value (local 't')"
      ),
      c(
        "call of nil",
        "local a = 1\n\nreturn mapddd(a)",
        {:error, :script_error, "line 3: attempt to call a nil value"},
        lua54: "line 3: attempt to call a nil value (global 'mapddd')"
      ),
      c(
        "error() in a function",
        "local function check(x)\n  if not x then\n    error('no x')\n  end\nend\ncheck(nil)",
        {:error, :script_error, "line 3: no x"}
      ),
      c("error with a table", "error({code = 1})", {:error, :script_error}),
      c(
        "arithmetic on nil",
        "local x\nreturn tostring(x + 1)",
        {:error, :script_error, "line 2: "},
        lua54: "line 2: attempt to perform arithmetic on a nil value (local 'x')"
      ),
      c("concatenating nil", "local x\nreturn 'a' .. x", {:error, :script_error, "line 2: "},
        lua54: "line 2: attempt to concatenate a nil value (local 'x')"
      ),
      c(
        "error in a multi-line statement",
        "return json.encode(\n  obj(\n    'a', nofn()\n  )\n)",
        {:error, :script_error, ~r/^line [13]: /},
        note: "Luerl marks the statement's first line; 5.4 the call's"
      ),
      c(
        "syntax error is refused at save",
        "return )",
        {:match, &match?({:refused, [_ | _]}, &1)}
      ),
      c(
        "fail with a status",
        ~S|fail("bad_input", "no id", 422)|,
        {:error, "bad_input", "no id", %{status: 422, on_purpose: true}}
      ),
      c(
        "fail without a status",
        ~S|fail("bad_input", "no id")|,
        {:error, "bad_input", "no id", %{on_purpose: true}}
      ),
      c(
        "error in a record",
        "function each(r)\n  return r.missing.field\nend",
        {:error, :script_error, "line 2: "},
        body: ~S|[{}]|
      )
    ]
  end

  defp results do
    [
      c("nil skips", "return nil", {:skip, :no_result}),
      c("nothing skips", "local a = 1", {:skip, :no_result}),
      c("string as it is", ~S|return '{"b":2,  "a":1}'|, ~S|{"b":2,  "a":1}|),
      c("a number is not a body", "return 5", {:error, :invalid_result}),
      c("a table is not a body", "return {}", {:error, :invalid_result}),
      c(
        "a second value sets the content type",
        ~S|return "x", "text/plain"|,
        {:ok, "x", %{content_type: "text/plain"}}
      ),
      c(
        "outputs only",
        "outputs.a = 1 outputs.b = 'x'",
        {:ok, "{}", %{values: %{"outputs" => %{"a" => 1, "b" => "x"}}}},
        settings: %{
          "targets" => [
            %{"output" => "outputs", "key" => "a", "to" => %{"in" => "vars", "name" => "a"}}
          ]
        }
      ),
      c("returned body unchanged", "return res.body", ~S|{"a": 1}|, body: ~S|{"a": 1}|),
      c(
        "value target gets a table",
        ~S|return json.decode('{"a":[1,2]}')|,
        {:match, &value_written?(&1, %{"a" => [1, 2]})},
        settings: %{"target" => %{"in" => "vars", "name" => "v"}}
      )
    ]
  end

  defp inputs do
    [
      c("res.content_type", "return res.content_type", "text/csv",
        context: %{content_type: "text/csv"}
      ),
      c("res.body as a string", "return tostring(#res.body)", "3", body: "abc"),
      c(
        "res.headers is a table or absent",
        "return tostring(res.headers == nil or type(res.headers) == 'table')",
        "true"
      ),
      c("req is a table on a response step", "return type(req)", "table"),
      c("no payload global", "return tostring(payload == nil)", "true")
    ]
  end

  defp records do
    each = """
    local tag = "seen"
    function each(record)
      if record.drop then return nil end
      return obj("id", record.Id, "tag", tag)
    end
    """

    [
      c(
        "each maps and drops",
        each,
        {:ok, ~S|[{"id":1,"tag":"seen"},{"id":3,"tag":"seen"}]|, %{records: 3, dropped: 1}},
        body: ~S|[{"Id":1},{"Id":2,"drop":true},{"Id":3}]|
      ),
      c("each on an empty array", each, {:ok, "[]", %{records: 0}}, body: "[]"),
      c("each on an object skips", each, {:skip, :each_not_an_array}, body: ~S|{"Id":1}|),
      c("each on text skips", each, {:skip, :not_json}, body: "nope"),
      c("stream from a path", ~S|stream { from = "items" }
        function each(r) return r * 2 end|, ~S|{"items":[2,4]}|,
        body: ~S|{"meta":1,"items":[1,2]}|
      ),
      c("head and tail", ~S|stream { from = "items" }
        function head(h) return obj("count", h.count) end
        function each(r) return r end
        function tail(t, stats) return obj("seen", stats.records) end|, {:match, &ok_body?/1},
        body: ~S|{"count":2,"items":[1,2],"after":true}|
      ),
      c(
        "xml records",
        "function each(e) return xml.element('r', obj('n', xml.text(e))) end",
        ~S|<root><r n="1"/><r n="2"/></root>|,
        body: ~S|<root><i>1</i><i>2</i></root>|,
        context: %{content_type: "application/xml"}
      )
    ]
  end

  defp limits do
    [
      c("an endless loop times out", "while true do end", {:error, :timeout},
        limits: [timeout_ms: 300]
      ),
      c(
        "a doubling string hits the memory limit",
        "local s = 'x' while true do s = s .. s end",
        {:match, &memory_or_script_error?/1},
        limits: [timeout_ms: 5_000]
      ),
      c("string.rep past the cap", "return string.rep('x', 1e12)", {:error, :script_error}),
      c(
        "deep recursion fails",
        "local function f(n) return 1 + f(n + 1) end return tostring(f(1))",
        {:match, &memory_or_script_error?/1},
        limits: [timeout_ms: 5_000]
      ),
      c(
        "a growing table hits the memory limit",
        "local t = {} local i = 0 while true do i = i + 1 t[i] = {i} end",
        {:match, &memory_or_script_error?/1},
        limits: [timeout_ms: 5_000]
      )
    ]
  end

  # Matchers for `{:match, fun}`.

  defp ok_body?({:ok, body, _}) when is_binary(body), do: true
  defp ok_body?(_result), do: false

  defp body_in?({:ok, body, _}, bodies), do: body in bodies
  defp body_in?(_result, _bodies), do: false

  defp body_matches?({:ok, body, _}, pattern) when is_binary(body), do: body =~ pattern
  defp body_matches?(_result, _pattern), do: false

  defp object_or_array?({:ok, body, _}) when is_binary(body),
    do: match?({:ok, _}, Jason.decode(body))

  defp object_or_array?(_result), do: false

  defp table_address?({:ok, "table: " <> _, _}), do: true
  defp table_address?(_result), do: false

  defp memory_or_script_error?({:error, "script_error", _message, _}), do: true
  defp memory_or_script_error?(_result), do: false

  defp value_written?({:ok, _body, summary}, value),
    do:
      Enum.any?(Map.get(summary, :writes, []), fn {_to, v} ->
        v |> Jason.encode!() |> Jason.decode!() == value
      end)

  defp value_written?(_result, _value), do: false
end
