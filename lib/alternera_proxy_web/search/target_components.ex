defmodule AlterneraProxyWeb.Search.TargetComponents do
  @moduledoc """
  Renders a `AlterneraProxyWeb.Search.Target` function component chosen at
  runtime.

  HEEx names the component it calls at compile time (`<.simple_fields>`),
  so a template cannot switch modules on an assign. This is the one place
  that does: `target_component/1` captures `fun/1` on the target and hands
  the remaining assigns to it. Every other template stays literal.
  """
  use Phoenix.Component

  alias Phoenix.LiveView.TagEngine

  @doc """
  Calls `target.fun(assigns)` with every assign except `target` and `fun`.

  No `attr` declarations on purpose: the compiler would then drop every
  undeclared assign, and the whole point is to pass the caller's assigns
  through untouched. `__changed__` is kept as the caller computed it, so
  change tracking inside the target's template works as it would for a
  literal call.
  """
  def target_component(assigns) do
    %{target: target, fun: fun} = assigns
    inner = Map.drop(assigns, [:target, :fun, :__given__])

    TagEngine.component(
      Function.capture(target, fun, 1),
      inner,
      {__MODULE__, {:target_component, 1}, __ENV__.file, __ENV__.line}
    )
  end
end
