# The licensed sign-in page is AshAuthentication's stock component, which
# shows an action error only through this protocol: on the password field,
# where it shows "Email or password was incorrect" for a wrong password.
defimpl AshPhoenix.FormData.Error, for: AlterneraProxy.Accounts.Errors.SignInThrottled do
  def to_form_error(error) do
    [{:password, Exception.message(error), []}]
  end
end
