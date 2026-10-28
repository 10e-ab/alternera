defmodule AlterneraProxyWeb.AuthOverrides.EmailDisabled do
  @moduledoc """
  The one override that differs while the installation sends no email
  (`AlterneraProxy.SystemSettings.email_enabled?/0` false): no "Forgot your
  password?" toggle on the sign-in page.

  Overrides are compile-time modules, but the LIST of override modules is a
  plain runtime assign, and `Components.Password` decides whether to render
  the toggle AND the reset-request form from one expression:

      reset_enabled? = strategy.resettable && override_for(overrides, :reset_toggle_text)

  `override_for/2` walks the list and stops at the first module that sets the
  key — including one that sets it to `nil` — so
  `AlterneraProxyWeb.SignInLive` puts this module in FRONT of
  `AlterneraProxyWeb.AuthOverrides` when email is off. Every other override
  still comes from the modules behind it. That is the library's own switch
  ("or `nil` to disable" in the component's override docs), not a CSS hide:
  the form is absent from the DOM, not merely invisible.
  """
  use AshAuthentication.Phoenix.Overrides

  alias AshAuthentication.Phoenix.Components

  override Components.Password do
    set :reset_toggle_text, nil
  end
end
