defmodule AlterneraWeb.Components.StageLine do
  @moduledoc """
  A numbered line of the stages something goes through: those behind are
  ticked, the one it is at is filled and bold (`aria-current="step"`), the
  later ones are plain. It says where things stand and is not a control.
  A migration's place and a request's page draw it.
  """

  use Phoenix.Component

  import AlterneraWeb.Components.Icon, only: [icon: 1]

  attr :id, :string, default: nil
  attr :label, :string, required: true, doc: "what the line is about, for a screen reader"
  attr :names, :list, required: true, doc: "the stages' names, in order"

  attr :at, :any,
    required: true,
    doc: "the index of the stage it is at, or `:done` when all are behind"

  attr :ticked, :boolean, default: false, doc: "tick the current stage too: it is the end"
  attr :class, :any, default: nil

  def stage_line(assigns) do
    at = if assigns.at == :done, do: length(assigns.names), else: assigns.at
    assigns = assign(assigns, at: at, stages: Enum.with_index(assigns.names))

    ~H"""
    <ol id={@id} class={["flex", @class]} aria-label={@label}>
      <li
        :for={{name, index} <- @stages}
        aria-current={index == @at && "step"}
        data-stage={
          cond do
            index < @at -> "done"
            index == @at -> "current"
            true -> "later"
          end
        }
        class={[
          "relative flex-1 pt-8 text-center text-xs",
          if(index == @at,
            do: "font-semibold text-gray-900 dark:text-white",
            else: "text-gray-600 dark:text-gray-300"
          )
        ]}
      >
        <span
          :if={index > 0}
          aria-hidden="true"
          class={[
            "absolute right-1/2 top-3 h-0.5 w-full",
            if(index <= @at, do: "bg-sky-600", else: "bg-gray-300 dark:bg-gray-600")
          ]}
        />
        <span class={[
          "absolute left-1/2 top-0 z-[1] -ml-[13px] flex h-[26px] w-[26px] items-center justify-center rounded-full border-2 font-semibold",
          cond do
            index < @at ->
              "border-sky-600 bg-sky-100 text-sky-800 dark:bg-sky-900 dark:text-sky-100"

            index == @at ->
              "border-blue-600 bg-blue-600 text-white"

            true ->
              "border-gray-300 bg-white text-gray-600 dark:border-gray-600 dark:bg-gray-800 dark:text-gray-300"
          end
        ]}>
          <.icon
            :if={index < @at or (@ticked and index == @at)}
            name="hero-check"
            class="h-3.5 w-3.5"
          />
          <span :if={index < @at} class="sr-only">Behind you:</span>
          {if index > @at or (index == @at and not @ticked), do: index + 1}
        </span>
        {name}
      </li>
    </ol>
    """
  end
end
