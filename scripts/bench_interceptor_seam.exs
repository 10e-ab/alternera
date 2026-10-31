# What a call through a proxy hook costs over calling the module directly.
#
#     MIX_ENV=test mix run --no-start scripts/bench_interceptor_seam.exs
#
# Runs in one process with nothing else started, so the numbers are the
# dispatch alone: `:persistent_term.get/1`, the dynamic call and the delegate.
# Each pair runs the same function both ways; the difference is the seam.

alias AlterneraProxy.Pipelines.Runner
alias AlterneraProxy.Pipelines.WireSecrets
alias AlterneraProxy.Proxy.Interceptors
alias AlterneraProxy.Proxy.Interceptors.PipelineHook
alias AlterneraProxy.Testing.TestMatcher

defmodule SeamBench do
  @iterations 5_000_000
  @rounds 11

  def run(label, direct, hook) do
    direct_ns = median_ns(direct)
    hook_ns = median_ns(hook)

    IO.puts(
      String.pad_trailing(label, 28) <>
        String.pad_leading(ns(direct_ns), 12) <>
        String.pad_leading(ns(hook_ns), 12) <>
        String.pad_leading(ns(hook_ns - direct_ns), 12)
    )
  end

  defp ns(value), do: :erlang.float_to_binary(value, decimals: 1)

  defp median_ns(fun) do
    Enum.at(Enum.sort(for _ <- 1..@rounds, do: once(fun)), div(@rounds, 2))
  end

  defp once(fun) do
    :erlang.garbage_collect()
    {us, :ok} = :timer.tc(fn -> loop(fun, @iterations) end)
    us * 1000 / @iterations
  end

  defp loop(_fun, 0), do: :ok

  defp loop(fun, left) do
    fun.()
    loop(fun, left - 1)
  end
end

Interceptors.load!()

exchange = Runner.exchange(nil)

IO.puts(
  String.pad_trailing("ns per call", 28) <>
    String.pad_leading("direct", 12) <>
    String.pad_leading("hook", 12) <>
    String.pad_leading("seam", 12)
)

SeamBench.run(
  "needs_phase?([], :response)",
  fn -> Runner.needs_phase?([], :response) end,
  fn -> PipelineHook.needs_phase?([], :response) end
)

SeamBench.run(
  "stream_chunk([], chunk)",
  fn -> Runner.stream_chunk([], "chunk") end,
  fn -> PipelineHook.stream_chunk([], "chunk") end
)

SeamBench.run(
  "exchange(nil)",
  fn -> Runner.exchange(nil) end,
  fn -> PipelineHook.exchange(nil) end
)

SeamBench.run(
  "new_token()",
  fn -> WireSecrets.new_token() end,
  fn -> PipelineHook.new_token() end
)

SeamBench.run(
  "stop(exchange), answered here",
  fn -> Runner.stop(exchange) end,
  fn -> PipelineHook.stop(exchange) end
)

SeamBench.run(
  "feed_fill(nil, bytes)",
  fn -> AlterneraProxy.Pipelines.Store.ResponseFill.feed(nil, "bytes") end,
  fn -> PipelineHook.feed_fill(nil, "bytes") end
)

SeamBench.run(
  "control_header_key?",
  fn -> TestMatcher.control_header_key?("content-type") end,
  fn -> AlterneraProxy.Proxy.Interceptors.TestHook.control_header_key?("content-type") end
)
