defmodule AlterneraWeb.EditingTextMarks do
  @moduledoc """
  The Text layouts' counterpart of a card's chips and pills
  (`PipelinesLive.EditingPresence`), in the pipeline editor and the tests
  editor alike: where the others in the draft are and what an agent changed,
  on the lines of the YAML. The session names places (`{node, field}`); the
  editor's text module finds their lines (`PipelineText.place_line/2`,
  `TestText.place_line/2`), and a mark for a place the text does not show is
  left out.

  `push/3` sends `"<events>:marks"` `{id, marks}` to the `YamlText` hook,
  which draws each as a tinted line and a flag at its end. A mark is
  `%{line, kind, name, color, recent, keys, title}`: `kind` `"here"` for a
  participant, `"changed"` for what an agent changed and this page's user has not
  seen (`keys`, what its flag's Seen sends as `editing_mark_seen`). A mark's
  title names the place and never its values: Text shows masked values
  masked, and the before and after are the *Changes in this draft* panel's.

  The socket keeps the marks last sent (`:text_marks`), so a presence message
  that moves nothing sends nothing.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [push_event: 3]

  alias AlterneraWeb.EditingFeedback
  alias AlterneraWeb.PipelinesLive.EditingPresence

  @doc """
  Sends the marks of `collab` (`EditingFeedback.collab/7`) when they changed.
  `opts`: `id`, the hook element's; `events`, its events' prefix; `text`, a
  function for the text as the browser holds it, read only when there is a
  mark to place; `line`, the place's line in a text.
  """
  @spec push(Phoenix.LiveView.Socket.t(), map(), keyword()) :: Phoenix.LiveView.Socket.t()
  def push(socket, collab, opts) do
    marks = marks(collab, opts[:text], opts[:line])

    if marks == (socket.assigns[:text_marks] || []) do
      socket
    else
      socket
      |> push_event("#{opts[:events]}:marks", %{id: opts[:id], marks: marks})
      |> assign(:text_marks, marks)
    end
  end

  @doc "The marks of `collab` on the lines of the text `text` gives."
  @spec marks(map(), (-> String.t() | nil), (String.t(), tuple() -> pos_integer() | nil)) ::
          [map()]
  def marks(collab, text, line) do
    others = Enum.filter(collab.participants, &(&1.id != collab.me and is_binary(&1.focus)))

    case {others, collab.marks} do
      {[], []} ->
        []

      {others, changes} ->
        text = text.() || ""

        Enum.flat_map(changes, &changed(&1, text, line)) ++
          Enum.flat_map(others, &here(&1, text, line))
    end
  end

  defp changed(mark, text, line) do
    place(line.(text, {mark.node, mark.field}), %{
      kind: "changed",
      name: mark.agent,
      color: mark.color,
      recent: mark.recent,
      keys: mark.keys,
      title:
        "#{mark.agent} changed " <>
          EditingFeedback.label({mark.node, mark.field}, %{}) <> ". Click when seen."
    })
  end

  defp here(participant, text, line) do
    place(line.(text, {participant.focus, participant[:field]}), %{
      kind: "here",
      name: participant.name,
      color: EditingPresence.solid_color(participant.id),
      recent: false,
      keys: [],
      title: here_title(participant)
    })
  end

  defp here_title(%{note: note, name: name}) when is_binary(note) and note != "",
    do: "#{name} is working here: #{note}"

  defp here_title(participant), do: "#{participant.name} is here"

  defp place(nil, _mark), do: []
  defp place(line, mark), do: [Map.put(mark, :line, line)]
end
