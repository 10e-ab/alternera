defmodule Alternera.Accounts.Validations.CurrentPassword do
  @moduledoc """
  The current password a signed-in user gives before `:change_password` and
  `:change_email`: AshAuthentication's `PasswordValidation`, with the wrong
  ones counted by `Accounts.SignInThrottle`.

  Without the count, whoever holds a session but not the password (an open
  browser, a stolen cookie) could try passwords here as fast as the server
  hashes them, past the limits of the sign-in page.

  The count is the user's own, under an identity no sign-in uses: strangers
  failing sign-ins do not hold the owner back here, and a success here
  forgets no failure there. Both actions share it. No address is counted:
  the attempts of one user all come from sessions of that user.
  """
  use Ash.Resource.Validation

  require Logger

  alias Alternera.Accounts.Errors.SignInThrottled
  alias Alternera.Accounts.SignInThrottle
  alias AshAuthentication.Strategy.Password.PasswordValidation

  @options [strategy_name: :password, password_argument: :current_password]

  @impl true
  def validate(changeset, _opts, context) do
    config = SignInThrottle.config()

    if SignInThrottle.enabled?(config),
      do: throttled(changeset, context, config),
      else: PasswordValidation.validate(changeset, @options, context)
  end

  defp throttled(changeset, context, config) do
    user_id = changeset.data.id
    attempt = make_ref()

    case SignInThrottle.begin(attempt, nil, "current_password:#{user_id}", config) do
      :ok ->
        result = PasswordValidation.validate(changeset, @options, context)
        SignInThrottle.finish(attempt, if(result == :ok, do: :success, else: :failure), config)
        result

      {:throttled, retry_after_ms} ->
        Logger.warning(
          "Refused #{inspect(changeset.action.name)} for user #{user_id}: too many wrong " <>
            "current passwords, #{retry_after_ms} ms left"
        )

        {:error, SignInThrottled.exception(retry_after_ms: retry_after_ms, of: "wrong passwords")}
    end
  end
end
