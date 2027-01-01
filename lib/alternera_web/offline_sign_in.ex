defmodule AlterneraWeb.OfflineSignIn do
  @moduledoc """
  Signing in to Alternera itself while the database is away, from the copy in
  memory (`Alternera.Proxy.SignInCopy`): the same password, the same limits on
  wrong ones, and a session that is as good when the database is back.

  It takes the steps the sign-in with the database takes. The page checks the
  password (`sign_in/3`) and gets a code that is good once, for a minute, which
  a form posts to a controller that can set the session (`exchange/1`). The
  session's token is made with the same claims and signature as any other.
  That it was made is kept in `SignInCopy.Pending`, which every node has and
  which writes it to the database later.

  Who cannot sign in here: a user who is turned off, a guest (a guest's pages
  all need the database), and one who has to choose a password first.
  """

  require Logger

  alias Alternera.Accounts.SignInThrottle
  alias Alternera.Accounts.User
  alias Alternera.Admin
  alias Alternera.EndpointConfig
  alias Alternera.Licensing
  alias Alternera.Proxy.SignInCopy
  alias Alternera.Proxy.SignInCopy.Pending
  alias Alternera.SystemActor
  alias AshAuthentication.Info
  alias AshAuthentication.Jwt

  @salt "offline sign-in"
  @code_ttl_s 60

  @doc "Whether people are signed in from the copy now."
  @spec active?() :: boolean()
  defdelegate active?, to: SignInCopy, as: :answers?

  @doc """
  Whether a sign-in and a sign-out go this way: also with a database that
  answers and cannot save, since both write.
  """
  @spec signs_in?() :: boolean()
  defdelegate signs_in?, to: SignInCopy, as: :keeps_decisions?

  @doc """
  Checks an address (or `admin`) and a password from `ip`. `{:ok, code}` is for
  `exchange/1`. Any refusal but the throttle's and `:password_change` is
  `:refused`, whatever the reason.
  """
  @spec sign_in(String.t(), String.t(), :inet.ip_address() | nil) ::
          {:ok, String.t()}
          | {:error, :refused | :password_change | {:throttled, pos_integer()}}
  def sign_in(login, password, ip) when is_binary(login) and is_binary(password) do
    user = find(login |> String.trim() |> String.downcase())
    # The account that is looked up is counted, as with the database.
    identity = if user, do: to_string(user.email), else: login
    config = SignInThrottle.config()

    if SignInThrottle.enabled?(config),
      do: throttled(user, password, ip, identity, config),
      else: check(user, password)
  end

  def sign_in(_login, _password, _ip), do: {:error, :refused}

  defp throttled(user, password, ip, identity, config) do
    attempt = make_ref()

    case SignInThrottle.begin(attempt, ip, identity, config) do
      :ok ->
        result = check(user, password)
        outcome = if match?({:error, :refused}, result), do: :failure, else: :success
        SignInThrottle.finish(attempt, outcome, config)
        result

      {:throttled, retry_after_ms} ->
        {:error, {:throttled, retry_after_ms}}
    end
  end

  # `Preparations.FreeModeAdminSignIn`, answered by the copy.
  defp find("admin") do
    admin = SignInCopy.super_admin()

    if admin && (not Licensing.feature_enabled?(:multi_user) or seeded?(admin)),
      do: admin,
      else: nil
  end

  defp find(email) do
    if Licensing.feature_enabled?(:multi_user), do: SignInCopy.user_by_email(email)
  end

  defp seeded?(admin) do
    String.downcase(to_string(admin.email)) == String.downcase(Admin.seeded_email())
  end

  # A login that is nobody's takes as long as a wrong password.
  defp check(%User{hashed_password: hash} = user, password) when is_binary(hash) do
    cond do
      not hash_provider().valid?(password, hash) -> {:error, :refused}
      not may?(user) -> {:error, :refused}
      user.must_change_password or user.setup_pending -> {:error, :password_change}
      true -> {:ok, code(user)}
    end
  end

  defp check(_nobody, _password) do
    hash_provider().simulate()
    {:error, :refused}
  end

  defp may?(user), do: user.disabled != true and not SignInCopy.guest_only?(user)

  defp hash_provider, do: Info.strategy!(User, :password).hash_provider

  defp code(user) do
    password = Pending.password_mark(user.hashed_password)
    data = {user.id, password, Ash.UUID.generate()}
    Phoenix.Token.encrypt(secret(), @salt, data, max_age: @code_ttl_s)
  end

  # Not the endpoint itself: the router depends on this module as it compiles.
  defp secret, do: Keyword.fetch!(EndpointConfig.env([]), :secret_key_base)

  @doc """
  The user a code of `sign_in/3` was given for, and a session token for them,
  once. The user is looked up again: they may have been turned off since, or have
  another password.
  """
  @spec exchange(term()) :: {:ok, User.t(), String.t()} | :error
  def exchange(code) when is_binary(code) do
    with {:ok, {user_id, password, id}} <-
           Phoenix.Token.decrypt(secret(), @salt, code, max_age: @code_ttl_s),
         %User{} = user <- SignInCopy.user(user_id),
         true <- may?(user),
         true <- Pending.password_mark(user.hashed_password) == password,
         true <- Pending.use_once(id, @code_ttl_s * 1_000),
         {:ok, token, claims} <- session_token(user) do
      Pending.add(:session, claims |> details(user.id) |> Map.put(:password, password))
      Logger.info("User #{user.id} signed in while the database is away")
      {:ok, user, token}
    else
      refused ->
        Logger.warning("An offline sign-in's code was refused: #{inspect(refused, limit: 3)}")
        :error
    end
  end

  def exchange(_code), do: :error

  # `Jwt.token_for_user/4` stores what it makes, and there is nowhere to now.
  defp session_token(user) do
    Joken.generate_and_sign(
      Jwt.Config.default_claims(User),
      %{"sub" => SignInCopy.subject(user.id)},
      Jwt.Config.token_signer(User)
    )
  end

  defp details(%{"jti" => jti, "exp" => exp}, user_id),
    do: %{jti: jti, user_id: user_id, expires_at: DateTime.from_unix!(exp)}

  @doc """
  The user of a session's token, or nil when it is not a good one. The copy
  judges the session; the user is read whole from a database that can be read,
  since the copy has only some of their fields.
  """
  @spec user(term()) :: User.t() | nil
  def user(token) do
    with {:ok, %{"jti" => jti, "sub" => "user?id=" <> user_id}} <- claims(token),
         true <- SignInCopy.session?(jti, user_id),
         %User{} = user <- SignInCopy.user(user_id),
         true <- may?(user) do
      if SignInCopy.away?(), do: user, else: whole(user)
    else
      _not_good -> nil
    end
  end

  defp whole(user) do
    case Ash.get(User, user.id, actor: SystemActor.new()) do
      {:ok, whole} ->
        whole

      {:error, error} ->
        Logger.warning("User #{user.id} is taken from the copy, not read: #{inspect(error)}")
        user
    end
  end

  @doc "Ends the session of a token, on every node."
  @spec sign_out(term()) :: :ok
  def sign_out(token) do
    case claims(token) do
      {:ok, %{"sub" => "user?id=" <> user_id} = claims} ->
        Pending.add(:signed_out, details(claims, user_id))

      _not_ours ->
        :ok
    end
  end

  @doc """
  What a session's token says, when it is signed by this installation, has not
  run out and is for a session. Whether the session was ended is not asked.
  """
  @spec claims(term()) :: {:ok, map()} | :error
  def claims(token) when is_binary(token) do
    with {:ok, User} <- Jwt.token_to_resource(token, :alternera),
         {:ok, claims} <- Joken.verify(token, Jwt.Config.token_signer(User)),
         # Without the library's look for a revocation, which asks the database.
         checks = User |> Jwt.Config.default_claims() |> Map.delete("jti"),
         {:ok, claims} when not is_map_key(claims, "act") <-
           Joken.validate(checks, claims, User) do
      {:ok, claims}
    else
      _not_ours -> :error
    end
  end

  def claims(_no_token), do: :error
end
