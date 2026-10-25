defmodule ReactiveProxyWeb.Components.ReactiveModalStackTest do
  @moduledoc """
  A modal with a `stack_key` joins the browser tab's modal stack: it carries
  the strip the `ModalStack` hook draws (assets/js/hooks/modal_stack.js),
  with what the hook reads. A modal without one has no strip.
  """

  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest, only: [rendered_to_string: 1]
  import ReactiveProxyWeb.ReactiveCoreComponents, only: [reactive_modal: 1]

  defp attribute(doc, selector, name) do
    doc |> LazyHTML.query(selector) |> LazyHTML.attribute(name) |> List.first()
  end

  defp present?(doc, selector), do: not Enum.empty?(LazyHTML.query(doc, selector))

  test "a modal without a stack_key has no strip" do
    assigns = %{}

    doc =
      ~H"""
      <.reactive_modal id="m" title="Plain" on_cancel="close">
        <:body>
          <p>Body</p>
        </:body>
      </.reactive_modal>
      """
      |> rendered_to_string()
      |> LazyHTML.from_fragment()

    refute present?(doc, "#m-stack")
    refute present?(doc, "[phx-hook='ModalStack']")
  end

  test "a modal with a stack_key carries the strip and what the hook reads" do
    assigns = %{}

    doc =
      ~H"""
      <.reactive_modal
        id="m"
        title="Edit"
        on_cancel="close_editor"
        stack_key="pipeline:1"
        stack_title="Edit · one"
        stack_base="/pipelines?view=table"
      >
        <:body>
          <p>Body</p>
        </:body>
      </.reactive_modal>
      """
      |> rendered_to_string()
      |> LazyHTML.from_fragment()

    assert present?(doc, "#m-panel #m-stack[phx-hook='ModalStack'][phx-update='ignore']")
    assert attribute(doc, "#m-stack", "data-stack-key") == "pipeline:1"
    assert attribute(doc, "#m-stack", "data-stack-title") == "Edit · one"
    assert attribute(doc, "#m-stack", "data-stack-base") == "/pipelines?view=table"
    assert attribute(doc, "#m-stack", "data-stack-modal") == "m"
    assert attribute(doc, "#m-stack", "data-stack-cancel") == "close_editor"
    # Hidden until the hook finds more than this modal on the stack.
    assert attribute(doc, "#m-stack", "class") =~ "hidden"
  end

  test "a viewer modal names its parameter, and the key stands in for a missing title" do
    assigns = %{}

    doc =
      ~H"""
      <.reactive_modal
        id="m"
        title="Trace"
        on_cancel="close"
        stack_key="trace:abc"
        stack_param="trace"
      >
        <:body>
          <p>Body</p>
        </:body>
      </.reactive_modal>
      """
      |> rendered_to_string()
      |> LazyHTML.from_fragment()

    assert attribute(doc, "#m-stack", "data-stack-param") == "trace"
    assert attribute(doc, "#m-stack", "data-stack-title") == "trace:abc"
    assert attribute(doc, "#m-stack", "data-stack-base") == nil
  end
end
