defmodule Alternera.Accounts.Errors.SignInThrottled do
  @moduledoc """
  Returned by `:sign_in_with_password` when `Accounts.SignInThrottle` holds
  the attempt back, and by the actions that ask for the current password
  (`Validations.CurrentPassword`, `of: "wrong passwords"`). The password was
  not checked.

  The message is deliberately distinct from "incorrect username or
  password": a legitimate user who types the right password during the wait
  must not be told it is wrong. It reveals nothing about which accounts
  exist, since unknown identities are counted and delayed the same way.
  """
  use Splode.Error,
    fields: [retry_after_ms: 0, of: "sign-in attempts"],
    class: :forbidden

  def message(%{retry_after_ms: ms, of: what}) do
    "Too many #{what}. Try again in #{describe_wait(ms)}."
  end

  defp describe_wait(ms) when ms <= 60_000 do
    case max(div(ms + 999, 1000), 1) do
      1 -> "a second"
      seconds -> "#{seconds} seconds"
    end
  end

  defp describe_wait(ms) do
    "#{div(ms + 59_999, 60_000)} minutes"
  end

  @doc "Whether `error` is, or wraps, a throttled sign-in."
  @spec throttled?(term()) :: boolean()
  def throttled?(%__MODULE__{}), do: true
  def throttled?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &throttled?/1)
  def throttled?(%{caused_by: caused_by}), do: throttled?(caused_by)
  def throttled?(errors) when is_list(errors), do: Enum.any?(errors, &throttled?/1)
  def throttled?(_other), do: false

  @doc """
  What to tell the person when `error` is, or wraps, a throttled password;
  nil otherwise. `ErrorMessage.human/1` renders every refusal the same.
  """
  @spec text(term()) :: String.t() | nil
  def text(%__MODULE__{} = error), do: message(error)
  def text(%{errors: errors}) when is_list(errors), do: Enum.find_value(errors, &text/1)
  def text(_other), do: nil
end
