defmodule AlterneraProxy.Plugins.Transform.Filter do
  @moduledoc """
  A Transform step's body filter (`AlterneraProxy.Plugin.BodyFilter`), for a
  step on its own whole body.

  Actions that are all `replace`, `append` and `prepend` (`:pass`) fold
  into one `Transform.Body.filter/1`: its prefix is the stream's first
  piece, the body passes as it comes (or is dropped after a `replace`), and
  the suffix ends it. Any other action (`:whole`) needs the whole body:
  the filter gathers it and applies the actions at the finish
  (`Transform.Body.apply/2`); such a step always holds
  (`Plugins.Transform.stream_hold/1`). Held or streamed, it is the same
  filter, fed the same pieces.

  The actions arrive resolved: `call/3` resolves their values before the
  body starts.
  """

  @behaviour AlterneraProxy.Plugin.BodyFilter

  alias AlterneraProxy.Plugins.Transform.Body

  @doc """
  The filter and the piece it sends first, for resolved `actions`:
  `{first, state}`.
  """
  @spec new([map()]) :: {binary(), map()}
  def new(actions) do
    if Enum.all?(actions, &(Body.action_name(&1) in Body.streaming_actions())) do
      %{prefix: prefix, keep?: keep?, suffix: suffix} = Body.filter(actions)
      {prefix, %{mode: :pass, keep?: keep?, suffix: suffix}}
    else
      {"", %{mode: :whole, actions: actions, body: []}}
    end
  end

  @impl true
  def chunk(bytes, %{mode: :pass, keep?: true} = state), do: {:ok, bytes, state}
  def chunk(_bytes, %{mode: :pass} = state), do: {:ok, [], state}

  def chunk(bytes, %{mode: :whole} = state),
    do: {:ok, [], %{state | body: [state.body, bytes]}}

  @impl true
  def finish(%{mode: :pass, suffix: suffix}), do: {:ok, suffix, %{skipped: []}}

  def finish(%{mode: :whole, actions: actions, body: body}) do
    {new_body, skipped} = Body.apply(IO.iodata_to_binary(body), actions)
    {:ok, new_body, %{skipped: skipped}}
  end
end
