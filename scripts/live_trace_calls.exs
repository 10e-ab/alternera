# Count calls to chosen functions on a LIVE proxy node, by caller and,
# optionally, by return value. For answering "does this path ever run, and who
# calls it?" on a running server instead of inferring it from a log line:
#
#     elixir --name "trace_$$@127.0.0.1" --cookie alternera_secret --erl "-kernel inet_dist_use_interface {127,0,0,1}" \
#       scripts/live_trace_calls.exs \
#       Alternera.Proxy.Streaming.H2HolderCodec.kill_bridge_translator/1 \
#       Alternera.Proxy.Streaming.H2ConnectionHolder.open_stream/3:return
#
# Each argument is `Module.function/arity`. Private functions work (the trace
# is local). Append `:return` to also count return values, reduced to their
# tag: `{:ok, _}` counts as `:ok`, `{:error, reason}` as `{:error, reason}`.
#
#   TRACE_SECS    how long to trace (default 30). Start it, then start the load.
#   PROXY_NODE    default alternera@127.0.0.1
#
# This is how a warning that claimed thousands of "killed" processes was shown
# to be false: the kill sites were traced during a run and were never called.
#
# Safe-use notes, all learned the hard way:
#
#   * The `:arity` trace flag is set, so a trace message carries `{m, f, arity}`
#     and never the arguments. A codec's state is a large map; tracing a hot
#     function with its arguments copies that map to the tracer on every call.
#   * Tracing is switched off and every pattern cleared before the script
#     returns, including when it is interrupted after the sleep. If the script
#     is killed mid-run, clear by hand on the node:
#       :erlang.trace(:all, false, [:call]); :erlang.trace_pattern({:_, :_, :_}, false, [:local])
#   * Trace a HOT function (one called per frame or per request) for seconds,
#     not minutes: every call becomes a message to one collector process.
#   * A `:return` trace disables tail-call optimisation for that function while
#     the trace is on. Do not use it on a recursive loop function.

node = String.to_atom(System.get_env("PROXY_NODE", "alternera@127.0.0.1"))
secs = String.to_integer(System.get_env("TRACE_SECS", "30"))

specs =
  for arg <- System.argv() do
    {mfa, return?} =
      case String.split(arg, ":return") do
        [mfa, ""] -> {mfa, true}
        [mfa] -> {mfa, false}
      end

    case Regex.run(~r/^(.+)\.([^.\/]+)\/(\d+)$/, mfa) do
      [_, mod, fun, arity] -> {mod, fun, String.to_integer(arity), return?}
      _ -> raise "cannot parse #{inspect(arg)} — expected Module.function/arity[:return]"
    end
  end

if specs == [], do: raise("give at least one Module.function/arity to trace")

true = Node.connect(node) || raise "cannot connect to #{node} (is it running with --name and the same cookie?)"

# A closure from an .exs cannot run on a remote node, so the tracer travels as
# source and is evaluated there.
patterns =
  Enum.map_join(specs, "\n", fn {mod, fun, arity, return?} ->
    body = if return?, do: "[{:message, {:caller}}, {:return_trace}]", else: "[{:message, {:caller}}]"
    ":erlang.trace_pattern({#{mod}, :#{fun}, #{arity}}, [{:_, [], #{body}}], [:local])"
  end)

clears =
  Enum.map_join(specs, "\n", fn {mod, fun, arity, _} ->
    ":erlang.trace_pattern({#{mod}, :#{fun}, #{arity}}, false, [:local])"
  end)

remote = """
short = fn m -> m |> Atom.to_string() |> String.replace_prefix("Elixir.", "") |> String.split(".") |> List.last() end
tag = fn
  {:ok, _} -> :ok
  {:ok, _, extra} when is_atom(extra) -> {:ok, extra}
  {:error, reason} -> {:error, reason}
  value when is_atom(value) or is_number(value) -> value
  value when is_tuple(value) -> {elem(value, 0), :...}
  _ -> :other
end

collector = fn collector, acc ->
  receive do
    {:trace, _pid, :call, {m, f, a}, caller} ->
      from = case caller do {cm, cf, ca} -> "\#{short.(cm)}.\#{cf}/\#{ca}"; _ -> "(top of stack)" end
      collector.(collector, Map.update(acc, {:call, "\#{short.(m)}.\#{f}/\#{a}", from}, 1, &(&1 + 1)))

    {:trace, _pid, :return_from, {m, f, a}, value} ->
      collector.(collector, Map.update(acc, {:return, "\#{short.(m)}.\#{f}/\#{a}", tag.(value)}, 1, &(&1 + 1)))

    {:report, to} ->
      send(to, {:trace_report, acc})

    _ ->
      collector.(collector, acc)
  end
end

tracer = spawn(fn -> collector.(collector, %{}) end)
#{patterns}
:erlang.trace(:all, true, [:call, :arity, {:tracer, tracer}])

try do
  Process.sleep(#{secs * 1000})
after
  :erlang.trace(:all, false, [:call])
  #{clears}
end

Process.sleep(500)
send(tracer, {:report, self()})
receive do {:trace_report, acc} -> acc after 10_000 -> :no_report end
"""

IO.puts("tracing #{length(specs)} function(s) on #{node} for #{secs}s — start the load now")
{result, _} = :rpc.call(node, Code, :eval_string, [remote], (secs + 30) * 1000)

case result do
  acc when acc == %{} ->
    IO.puts("\nNo call was seen. Either the path never ran, or the function is inlined / the name is wrong.")

  acc when is_map(acc) ->
    IO.puts("")

    acc
    |> Enum.sort_by(fn {key, count} -> {elem(key, 1), elem(key, 0), -count} end)
    |> Enum.each(fn
      {{:call, mfa, from}, count} ->
        IO.puts("#{String.pad_leading("#{count}", 8)}  call    #{mfa}  <- #{from}")

      {{:return, mfa, value}, count} ->
        IO.puts("#{String.pad_leading("#{count}", 8)}  return  #{mfa}  => #{inspect(value)}")
    end)

  other ->
    IO.puts("tracer did not report: #{inspect(other)}")
end
