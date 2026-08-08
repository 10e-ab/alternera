defmodule ReactiveProxyWeb.AuthOverrides do
  @moduledoc """
  Overrides for AshAuthentication.Phoenix components.
  """
  use AshAuthentication.Phoenix.Overrides

  alias AshAuthentication.Phoenix.{
    Components,
    ConfirmLive,
    MagicSignInLive,
    ResetLive,
    SignInLive
  }

  # Root container with light/dark mode support
  override SignInLive do
    set :root_class, "min-h-screen bg-gray-100 dark:bg-slate-900 flex flex-col"
  end

  override ResetLive do
    set :root_class, "min-h-screen bg-gray-100 dark:bg-slate-900 flex flex-col"
  end

  override ConfirmLive do
    set :root_class, "min-h-screen bg-gray-100 dark:bg-slate-900 flex flex-col"
  end

  override MagicSignInLive do
    set :root_class, "min-h-screen bg-gray-100 dark:bg-slate-900 flex flex-col"
  end

  # Sign-in container styling
  override Components.SignIn do
    set :root_class, """
    flex-1 flex flex-col justify-center py-12 px-4 sm:px-6 lg:flex-none lg:px-20 xl:px-24
    """

    set :strategy_class, "mx-auto w-full max-w-md"

    set :authentication_error_container_class,
        "bg-red-100 dark:bg-red-900/50 border border-red-400 dark:border-red-500 rounded-lg p-4 mb-4 text-center"

    set :authentication_error_text_class, "text-red-700 dark:text-red-200 text-sm"
  end

  # Custom banner with Reactive Proxy branding
  override Components.Banner do
    set :root_class, "w-full py-6 mb-6 flex items-center justify-center gap-3"
    set :href_class, nil
    set :href_url, nil
    set :image_url, "/images/reactive-proxy-logo.svg"
    set :dark_image_url, nil
    set :image_class, "w-10 h-10"
    set :dark_image_class, "hidden"
    set :text_class, "text-2xl font-bold text-gray-900 dark:text-white"
    set :text, "Reactive Proxy"
  end

  # Password form styling
  override Components.Password do
    set :root_class,
        "bg-white dark:bg-slate-800 rounded-xl shadow-2xl border border-gray-200 dark:border-slate-700 p-8"

    set :interstitial_class,
        "flex flex-row justify-between content-between text-sm font-medium mt-4"

    set :toggler_class,
        "text-blue-600 dark:text-blue-400 hover:text-blue-700 dark:hover:text-blue-300 transition-colors"

    set :sign_in_toggle_text, "Already have an account?"
    set :register_toggle_text, "Need an account?"
    set :reset_toggle_text, "Forgot your password?"

    # The stock ResetForm renders its <form> without a DOM id, which breaks
    # LiveView form recovery. See ReactiveProxyWeb.AuthResetForm — drop this
    # once we're on ash_authentication_phoenix 3.x.
    set :reset_form_module, ReactiveProxyWeb.AuthResetForm
  end

  override Components.Password.SignInForm do
    set :label_class, "text-2xl font-bold text-gray-900 dark:text-white mb-6"
    set :form_class, "space-y-4"
    set :slot_class, "my-4"
    set :button_text, "Sign in"
    set :disable_button_text, "Signing in..."
  end

  override Components.Password.RegisterForm do
    set :label_class, "text-2xl font-bold text-gray-900 dark:text-white mb-6"
    set :form_class, "space-y-4"
    set :slot_class, "my-4"
    set :button_text, "Register"
    set :disable_button_text, "Registering..."
  end

  override Components.Password.ResetForm do
    set :label_class, "text-2xl font-bold text-gray-900 dark:text-white mb-6"
    set :form_class, "space-y-4"
    set :slot_class, "my-4"
    set :button_text, "Request reset link"
    set :disable_button_text, "Requesting..."
  end

  # Input styling with light/dark mode support
  override Components.Password.Input do
    set :field_class, "mb-4"
    set :label_class, "block text-sm font-medium text-gray-700 dark:text-slate-300 mb-2"

    set :input_class, """
    w-full px-4 py-3 bg-gray-50 dark:bg-slate-700 border border-gray-300 dark:border-slate-600
    rounded-lg text-gray-900 dark:text-white placeholder-gray-400 dark:placeholder-slate-400
    focus:outline-none focus:ring-2 focus:ring-blue-500 focus:border-blue-500 transition-colors
    """

    set :input_class_with_error, """
    w-full px-4 py-3 bg-gray-50 dark:bg-slate-700 border border-red-500 rounded-lg
    text-gray-900 dark:text-white placeholder-gray-400 dark:placeholder-slate-400
    focus:outline-none focus:ring-2 focus:ring-red-500 focus:border-red-500 transition-colors
    """

    set :submit_class, """
    w-full py-3 px-4 bg-blue-600 hover:bg-blue-500 text-white font-semibold
    rounded-lg shadow-lg transition-all duration-200 focus:outline-none
    focus:ring-2 focus:ring-blue-500 focus:ring-offset-2 focus:ring-offset-white dark:focus:ring-offset-slate-800
    disabled:opacity-50 disabled:cursor-not-allowed mt-6
    """

    set :error_ul, "text-red-600 dark:text-red-400 text-sm mt-2 space-y-1"
    set :error_li, "flex items-center gap-1"
    set :remember_me_class, "flex items-center gap-2 mt-4 text-gray-700 dark:text-slate-300"

    set :checkbox_class,
        "w-4 h-4 rounded border-gray-300 dark:border-slate-600 bg-gray-50 dark:bg-slate-700 text-blue-600 focus:ring-blue-500 focus:ring-offset-white dark:focus:ring-offset-slate-800"

    set :checkbox_label_class, "text-sm text-gray-700 dark:text-slate-300"
  end

  # Hide the horizontal rule divider
  override Components.HorizontalRule do
    set :root_class, "hidden"
    set :hr_outer_class, "hidden"
    set :hr_inner_class, "hidden"
    set :text_outer_class, "hidden"
    set :text_inner_class, "hidden"
    set :text, nil
  end

  # Magic link styling
  override Components.MagicLink do
    set :root_class,
        "bg-white dark:bg-slate-800 rounded-xl shadow-2xl border border-gray-200 dark:border-slate-700 p-8 mt-4"

    set :label_class, "text-2xl font-bold text-gray-900 dark:text-white mb-6"
    set :form_class, "space-y-4"
  end

  override Components.MagicLink.Input do
    set :submit_class, """
    w-full py-3 px-4 bg-blue-600 hover:bg-blue-500 text-white font-semibold
    rounded-lg shadow-lg transition-all duration-200 focus:outline-none
    focus:ring-2 focus:ring-blue-500 focus:ring-offset-2 focus:ring-offset-white dark:focus:ring-offset-slate-800
    disabled:opacity-50 disabled:cursor-not-allowed mt-4
    """

    set :submit_label, "Send magic link"
  end

  # Reset form container
  override Components.Reset do
    set :root_class, """
    flex-1 flex flex-col justify-center py-12 px-4 sm:px-6 lg:flex-none lg:px-20 xl:px-24
    """

    set :strategy_class, "mx-auto w-full max-w-md"
  end

  override Components.Reset.Form do
    set :label_class, "text-2xl font-bold text-gray-900 dark:text-white mb-6"

    set :form_class,
        "bg-white dark:bg-slate-800 rounded-xl shadow-2xl border border-gray-200 dark:border-slate-700 p-8"

    set :spacer_class, "py-2"
    set :button_text, "Change password"
    set :disable_button_text, "Changing..."
  end

  # Confirm container
  override Components.Confirm do
    set :root_class, """
    flex-1 flex flex-col justify-center py-12 px-4 sm:px-6 lg:flex-none lg:px-20 xl:px-24
    """

    set :strategy_class, "mx-auto w-full max-w-md"
  end

  override Components.Confirm.Input do
    set :submit_class, """
    w-full py-3 px-4 bg-blue-600 hover:bg-blue-500 text-white font-semibold
    rounded-lg shadow-lg transition-all duration-200 focus:outline-none
    focus:ring-2 focus:ring-blue-500 focus:ring-offset-2 focus:ring-offset-white dark:focus:ring-offset-slate-800
    disabled:opacity-50 disabled:cursor-not-allowed mt-4
    """
  end

  # OAuth2 button styling
  override Components.OAuth2 do
    set :root_class, "w-full mt-4"

    set :link_class, """
    w-full flex justify-center items-center py-3 px-4 bg-gray-100 dark:bg-slate-700
    hover:bg-gray-200 dark:hover:bg-slate-600 text-gray-900 dark:text-white font-medium
    rounded-lg border border-gray-300 dark:border-slate-600 transition-all duration-200
    focus:outline-none focus:ring-2 focus:ring-gray-400 dark:focus:ring-slate-500
    focus:ring-offset-2 focus:ring-offset-white dark:focus:ring-offset-slate-800
    """

    set :icon_class, "mr-3 h-5 w-5"
  end
end
