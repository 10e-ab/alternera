defmodule AlterneraProxy.Resources.Finance.UI.ActiveCell do
  @moduledoc "A VAT code's Active column: a badge that says Active or Inactive in words."

  use AlterneraProxy.Resource.UI, :slot

  def render(assigns) do
    ~H"""
    <.badge color={if @value, do: "green", else: "gray"} variant="small">
      {if @value, do: "Active", else: "Inactive"}
    </.badge>
    """
  end
end
