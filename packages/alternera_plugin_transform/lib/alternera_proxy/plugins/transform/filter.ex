defmodule AlterneraProxy.Plugins.Transform.Filter do
  @moduledoc """
  A Transform step's body filter (`AlterneraProxy.Plugin.BodyFilter`), for a
  step on its own whole body.

  Actions that are all `replace`, `append` and `prepend` (`:pass`) fold
  into one `Transform.Body.filter/1`: its prefix is the stream's first
  piece, the body passes as it comes (or is dropped after a `replace`), and
  the suffix ends it. Any other action (`:whole`) needs the whole body:
  the filter gathers it and applies the actions at the finish
  (`Transform.Body.apply_with_doc/3`, from the JSON document the exchange
  keeps for the body when there is one); such a step always holds
  (`Plugins.Transform.stream_hold/1`). Held or streamed, it is the same
  filter, fed the same pieces.

  The actions arrive resolved: `call/3` resolves their values before the
  body starts.
  """

  @behaviour AlterneraProxy.Plugin.BodyFilter

  alias AlterneraProxy.Plugin.Inputs
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugins.Transform.Body

  @doc """
  The filter and the piece it sends first, for resolved `actions`:
  `{first, state}`. `inputs` and `body` (the step's inputs and its own
  body's location) let the `:whole` filter edit through the JSON document
  the steps before kept for that body, and note the one it leaves
  (`Inputs.kept_doc/3`, `Inputs.note_doc/3`); without them it opens its
  own.
  """
  @spec new([map()], Inputs.t() | nil, Location.t() | nil) :: {binary(), map()}
  def new(actions, inputs \\ nil, body \\ nil) do
    if Enum.all?(actions, &(Body.action_name(&1) in Body.streaming_actions())) do
      %{prefix: prefix, keep?: keep?, suffix: suffix} = Body.filter(actions)
      {prefix, %{mode: :pass, keep?: keep?, suffix: suffix}}
    else
      {"", %{mode: :whole, actions: actions, body: [], inputs: inputs, location: body}}
    end
  end

  @impl true
  def chunk(bytes, %{mode: :pass, keep?: true} = state), do: {:ok, bytes, state}
  def chunk(_bytes, %{mode: :pass} = state), do: {:ok, [], state}

  def chunk(bytes, %{mode: :whole} = state),
    do: {:ok, [], %{state | body: [state.body, bytes]}}

  @impl true
  def finish(%{mode: :pass, suffix: suffix}), do: {:ok, suffix, %{skipped: []}}

  def finish(%{mode: :whole, actions: actions, body: body, inputs: nil}) do
    {new_body, skipped} = Body.apply(IO.iodata_to_binary(body), actions)
    {:ok, new_body, %{skipped: skipped}}
  end

  def finish(%{mode: :whole, actions: actions, body: body, inputs: inputs, location: at}) do
    body = IO.iodata_to_binary(body)

    {new_body, doc, skipped} =
      Body.apply_with_doc(body, actions, Inputs.kept_doc(inputs, at, body))

    if doc != nil, do: Inputs.note_doc(inputs, at, doc)
    {:ok, new_body, %{skipped: skipped}}
  end
end
