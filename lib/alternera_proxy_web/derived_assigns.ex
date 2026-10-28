defmodule AlterneraProxyWeb.DerivedAssigns do
  @moduledoc """
  Values computed from other assigns at render time, change-tracked by their
  inputs.

  A template cannot compute these as `<% x = ... %>` locals: HEEx does not
  change-track a dynamic that reads a local, so every one is re-sent on every
  render — and a component call given a local re-renders whole, every
  attribute included. Plain `assign/3` at render time does not help either:
  the value is not on the socket, so `assign/3` never finds the key and always
  marks it changed.

  `derive/4` computes the value on every render, so an expression that
  re-renders for another reason still reads the current one, but marks it
  changed only when one of the named inputs changed. The list of inputs must
  be complete: a missing one means a stale value is never re-sent.
  """

  @doc """
  Puts `fun.(assigns)` under `key`, marked changed only if any of `deps`
  changed (always on the first render, where nothing is tracked yet).
  """
  def derive(assigns, key, deps, fun) when is_list(deps) and is_function(fun, 1) do
    value = fun.(assigns)

    if Enum.any?(deps, &Phoenix.Component.changed?(assigns, &1)) do
      Phoenix.Component.assign(assigns, key, value)
    else
      Map.put(assigns, key, value)
    end
  end
end
