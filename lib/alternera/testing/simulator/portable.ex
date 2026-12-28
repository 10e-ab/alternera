defmodule Alternera.Testing.Simulator.Portable do
  @moduledoc """
  Makes a term that came from another node usable on this one.

  A compiled regular expression holds a reference to its compiled form, which
  lives in the node that compiled it: sent to another node, the `Regex`
  struct arrives and matching with it raises. A run's rules and plan hold
  such expressions (a host pattern with a glob or a `^` expression,
  `Alternera.HostPattern`; a condition), and they go to every node of the
  run. `revive/1` compiles each one again from its source and options, on
  the node that will match with it.
  """

  @doc "`term` with every regular expression in it compiled on this node."
  @spec revive(term()) :: term()
  def revive(%Regex{source: source, opts: opts}), do: Regex.compile!(source, opts)
  def revive(%_struct{} = struct), do: :maps.map(fn _key, value -> revive(value) end, struct)
  def revive(%{} = map), do: Map.new(map, fn {key, value} -> {revive(key), revive(value)} end)
  def revive([head | tail]), do: [revive(head) | revive(tail)]

  def revive(tuple) when is_tuple(tuple) and tuple_size(tuple) > 0,
    do: tuple |> Tuple.to_list() |> Enum.map(&revive/1) |> List.to_tuple()

  def revive(other), do: other
end
