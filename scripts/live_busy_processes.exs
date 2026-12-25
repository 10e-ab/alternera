# Which processes are running or runnable on a LIVE proxy node while it is
# under load, bucketed by name. A quick "where is the node's demand going?"
# for a running server, over distribution, without touching its code:
#
#     elixir --name "busy_$$@127.0.0.1" --cookie alternera_secret --erl "-kernel inet_dist_use_interface {127,0,0,1}" \
#       scripts/live_busy_processes.exs
#
# Start it, then start the load (`./load_test/run_load_test.sh http2 -s 3 -m 5 -n`).
#
#   SAMPLE_SECS       how long to sample (default 40)
#   MIN_CONNECTIONS   only sample while the proxy holds at least this many
#                     connections (default 50). Without the gate the idle
#                     stretches between load phases drown the signal, which is
#                     how a first attempt at this reported "99% idle".
#   PROXY_NODE        default alternera@127.0.0.1
#
# READ THE RESULT WITH CARE. A process counts as busy when it is RUNNING *or
# RUNNABLE*, so on a saturated node this is demand, not cost: a process that
# spends its time queued for a scheduler scores as high as one that burns CPU.
# It shows where work is being asked for. It does NOT rank what would speed the
# proxy up — two items that scored 7% and 13% here turned out to be worth 1 to
# 2% of the work per request. Rank fixes on reductions per request instead
# (load_test/LOAD_TEST.md, "CPU per request").
#
# A full process scan takes a few hundred milliseconds on a saturated node, so
# expect roughly two rounds per second of load; lengthen the load phase (`-m 5`)
# rather than the interval to get more of them.
#
# Naming: a registered name; else the OTP initial call; else, for a connection
# handler (started with a bare `spawn`), the innermost frame of this
# application on its stack, which is the code it is running right now.

node = String.to_atom(System.get_env("PROXY_NODE", "alternera@127.0.0.1"))
secs = String.to_integer(System.get_env("SAMPLE_SECS", "40"))
min_connections = String.to_integer(System.get_env("MIN_CONNECTIONS", "50"))

true = Node.connect(node) || raise "cannot connect to #{node} (is it running with --name and the same cookie?)"

# A closure from an .exs cannot run on a remote node, so the sampler travels as
# source and is evaluated there.
remote = """
app? = fn m -> String.starts_with?(Atom.to_string(m), "Elixir.Alternera") end
fmt = fn {m, f, a, _} -> a = if is_list(a), do: length(a), else: a; Exception.format_mfa(m, f, a) end

name = fn pid ->
  case Process.info(pid, [:registered_name, :dictionary, :current_stacktrace]) do
    nil ->
      "exited"

    info ->
      st = info[:current_stacktrace] || []
      app = Enum.find(st, fn {m, _, _, _} -> app?.(m) end)
      initial = Keyword.get(info[:dictionary] || [], :"$initial_call")

      cond do
        is_atom(info[:registered_name]) -> inspect(info[:registered_name])
        is_tuple(initial) -> fmt.(Tuple.insert_at(initial, 3, []))
        app -> "handler in " <> fmt.(app)
        true -> case st do [f | _] -> "anon at " <> fmt.(f); _ -> "anon" end
      end
  end
end

# `System.monotonic_time/1` can be NEGATIVE: compute a deadline from it, never
# compare it with a literal.
deadline = System.monotonic_time(:millisecond) + #{secs * 1000}

loop = fn loop, acc ->
  if System.monotonic_time(:millisecond) >= deadline do
    acc
  else
    conns = Alternera.Proxy.ConnectionTracker.count()

    acc =
      if conns >= #{min_connections} do
        busy =
          for pid <- Process.list(),
              pid != self(),
              {:status, s} <- [Process.info(pid, :status)],
              s in [:running, :runnable],
              do: pid

        %{
          acc
          | rounds: acc.rounds + 1,
            busy_total: acc.busy_total + length(busy),
            by_name: Enum.reduce(busy, acc.by_name, fn pid, m -> Map.update(m, name.(pid), 1, &(&1 + 1)) end),
            run_queue_max: max(acc.run_queue_max, :erlang.statistics(:total_run_queue_lengths_all)),
            conns_max: max(acc.conns_max, conns)
        }
      else
        acc
      end

    Process.sleep(25)
    loop.(loop, acc)
  end
end

loop.(loop, %{rounds: 0, busy_total: 0, by_name: %{}, run_queue_max: 0, conns_max: 0})
"""

{acc, _} = :rpc.call(node, Code, :eval_string, [remote], (secs + 30) * 1000)
schedulers = :rpc.call(node, :erlang, :system_info, [:schedulers_online])

IO.puts(
  "\n#{acc.rounds} rounds with >= #{min_connections} connections (max #{acc.conns_max}), " <>
    "#{schedulers} schedulers online"
)

if acc.rounds == 0 do
  IO.puts("No round qualified: was the load running, and did it reach MIN_CONNECTIONS?")
else
  avg = Float.round(acc.busy_total / acc.rounds, 1)
  IO.puts("avg #{avg} running+runnable processes per round, max run queue #{acc.run_queue_max}\n")

  acc.by_name
  |> Enum.sort_by(fn {_name, count} -> -count end)
  |> Enum.take(20)
  |> Enum.each(fn {name, count} ->
    share = Float.round(count * 100 / max(acc.busy_total, 1), 1)
    per_round = Float.round(count / acc.rounds, 2)
    IO.puts("#{String.pad_leading("#{share}%", 6)}  #{String.pad_leading("#{per_round}", 6)} avg  #{name}")
  end)
end
