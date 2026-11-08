defmodule AlterneraProxy.Email.DeliveryError do
  @moduledoc """
  Raised by `AlterneraProxy.Email.deliver!/2` when a mail could not be sent.

  A Splode error rather than a `RuntimeError` because the senders that call
  `deliver!/2` run inside an Ash action (an `AshAuthentication.Sender` is
  called from the action's `after_action` hook, whose return value is
  ignored, so raising is the only way to abort it). Ash turns a raise in a
  hook into `Ash.Error.Unknown`; a plain exception arrives there only as its
  formatted text, while a Splode error keeps its struct in `errors`, so a
  caller such as `AlterneraProxyWeb.Settings.SecurityTab` can tell "the mail
  could not be sent" from any other failure and say so.

  `description` names the mail (as passed to `deliver!/2`); `reason` is what
  `AlterneraProxy.Email.deliver/1` returned in its `{:error, reason}`.
  """
  use Splode.Error, fields: [:description, :reason], class: :unknown

  def message(%{description: description, reason: reason}) do
    "Failed to send #{description}: #{inspect(reason)}"
  end
end
