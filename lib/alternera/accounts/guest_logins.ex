defmodule Alternera.Accounts.GuestLogins do
  @moduledoc """
  Guest logins (plan 072 phase 9): an admin invites a person, the person
  opens the invitation, chooses how they sign in, and comes in; the admin
  can send the invitation again, withdraw it, sign the guest out
  everywhere, or take the login away.

  A login for someone other than the admin is gated: inviting needs the
  licensed feature `:multi_user`. Taking a login away and signing a guest
  out stay possible without the licence, like removing a member.

  Without mail the invitation and the links are passed on by the admin
  instead of sent: `invite/3` and `send_again/3` return the invitation's
  address (`{:ok, login, url}`), and a password is then the only way in
  an invitation offers, since a link by mail could never arrive. A guest
  who signs in with a link is given one by the admin
  (`sign_in_link/2`): the same link the mail carries, once and for 15
  minutes, made only for a user whose only login is this one, so an
  admin never holds a way into what another tenant shows that user.

  The functions that change a login take the admin as `actor`, check that
  they are a tenant admin (or a super admin), and write as the system:
  `Accounts.GuestLogin` refuses every other write.

  The invitation's token is AshAuthentication's: the `:invitation` magic
  link strategy on `User` makes it (good for seven days), `Accounts.Token`
  stores it, `AshAuthentication.Jwt.verify/2` checks it (its signature,
  its expiry and that it is not revoked) and the strategy's sign-in route
  uses it once. The login keeps only its jti, to know which token is the
  current one and to revoke it when the invitation is sent again or
  withdrawn. Nothing here makes, hashes or checks a secret of its own.

  The user behind a login is found by address, or made with
  `User.create_guest` when nobody has the address (`made_for_guest`).
  A tenant admin changes only what belongs to their tenant:

    * Taking the login away removes the record and the guest membership.
      A user made for it with no other login and no membership anywhere is
      turned off (`:disable_guest`), which ends every session; a new
      invitation turns it on again. A user the installation turned off
      stays off, and an invitation to it is refused.
    * Every session of the user ends (on taking away, or "sign out
      everywhere") only when this login is all the user has. Anyone else
      keeps their sessions: their open guest pages in this tenant close
      (`{:guest_access_removed, tenant_id}` on `"user_status:<id>"`), and
      their other tenants are not touched.
    * An account that existed before the invitation (a member of another
      tenant) accepts it by signing in as it already does
      (`accept_signed_in/2`): it never sets a password or a name through
      the invitation, never signs in with the invitation's token, and is
      never sent a link by mail.
  """

  require Ash.Query
  require Logger

  import Swoosh.Email

  alias Alternera.Accounts.{
    Errors.SignInThrottled,
    GuestLogin,
    TenantRole,
    Token,
    User,
    UserTenantMembership
  }

  alias Alternera.{Email, EndpointConfig, Licensing, SystemActor, SystemSettings}
  alias AshAuthentication.{Jwt, TokenResource}
  alias AshAuthentication.Strategy.MagicLink

  @invitation_days 7
  @invitation_action "sign_in_with_invitation"

  @doc "How many days an invitation is good for."
  def invitation_days, do: @invitation_days

  @typedoc "What the invitation is for and what it says."
  @type invitation :: %{
          required(:person_id) => Ash.UUID.t(),
          required(:name) => String.t(),
          required(:email) => String.t(),
          required(:sign_in_with) => :link | :password,
          required(:text) => String.t(),
          required(:subject) => String.t(),
          optional(:finds) => [String.t()]
        }

  # ── reading ─────────────────────────────────────────────────────────

  @doc "The guest logins of `tenant_id` by person id."
  @spec by_person(Ash.UUID.t()) :: %{Ash.UUID.t() => GuestLogin.t()}
  def by_person(tenant_id) do
    case read(GuestLogin |> Ash.Query.filter(tenant_id == ^tenant_id)) do
      {:ok, logins} -> Map.new(logins, &{&1.person_id, &1})
      {:error, _} -> %{}
    end
  end

  @doc "The login of `person_id` in `tenant_id`, or nil."
  @spec of_person(Ash.UUID.t(), Ash.UUID.t()) :: GuestLogin.t() | nil
  def of_person(tenant_id, person_id) do
    query = GuestLogin |> Ash.Query.filter(tenant_id == ^tenant_id and person_id == ^person_id)

    case read(query) do
      {:ok, [login]} -> login
      _ -> nil
    end
  end

  @doc """
  The opened guest logins of a user, in every tenant, oldest first. A read
  that fails is logged and gives none, which only ever takes away: no login
  found lets nobody in (`of_user_in/2`) and sends no link
  (`link_allowed?/1`). A question whose answer a missing login would turn
  into a yes reads `opened_of_user/1` instead and refuses on its error.
  """
  @spec of_user(Ash.UUID.t()) :: [GuestLogin.t()]
  def of_user(user_id) do
    case opened_of_user(user_id) do
      {:ok, logins} -> logins
      {:error, _logged} -> []
    end
  end

  defp opened_of_user(user_id) do
    with {:ok, logins} <- all_of_user(user_id),
         do: {:ok, Enum.filter(logins, & &1.opened_at)}
  end

  # Every login of the user, invitations not opened yet included; a failed
  # read is logged by `read/1` and returned, never taken for "none".
  defp all_of_user(user_id) do
    GuestLogin
    |> Ash.Query.filter(user_id == ^user_id)
    |> Ash.Query.sort(inserted_at: :asc)
    |> read()
  end

  @doc """
  Whether the user is a guest somewhere and a member nowhere: such a user
  has no API and no member pages. When either read fails the answer is
  yes, so a failure refuses (the router's `refuse_guest_actor`,
  `Plugs.ApiSessionAuth`) instead of letting a guest through; the failure
  is logged by the read.
  """
  @spec guest_only?(User.t()) :: boolean()
  def guest_only?(%User{is_super_admin: true}), do: false

  def guest_only?(%User{id: user_id}) do
    with {:ok, guest} <- guest_memberships(user_id),
         {:ok, member} <- read_memberships(user_id) do
      guest != [] and member == []
    else
      {:error, _logged} -> true
    end
  end

  @doc """
  The user's guest memberships (role `:guest`), enabled ones in enabled
  tenants, oldest first: the tenants the user may enter as a guest. A
  failed read is logged and returned as `{:error, message}`: callers
  refuse then, never take it for "a guest nowhere".
  """
  @spec guest_memberships(Ash.UUID.t()) ::
          {:ok, [UserTenantMembership.t()]} | {:error, String.t()}
  def guest_memberships(user_id) do
    UserTenantMembership
    |> Ash.Query.set_context(%{include_guests: true})
    |> Ash.Query.filter(
      user_id == ^user_id and role == :guest and disabled == false and tenant.disabled == false
    )
    |> Ash.Query.sort(joined_at: :asc)
    |> Ash.Query.load(:tenant)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, rows} ->
        {:ok, rows}

      {:error, error} ->
        Logger.error(
          "Guest logins: reading the guest memberships of #{user_id} failed: #{inspect(error)}"
        )

        {:error, "Whether you are a guest could not be read."}
    end
  end

  @doc "The opened login of `user_id` in `tenant_id`, or nil."
  @spec of_user_in(Ash.UUID.t(), Ash.UUID.t()) :: GuestLogin.t() | nil
  def of_user_in(user_id, tenant_id),
    do: Enum.find(of_user(user_id), &(&1.tenant_id == tenant_id))

  @doc """
  The invitation `token` opens, or `{:error, :not_found | :expired}`.

  AshAuthentication checks the token without using it up (a mail scanner
  that opens the link changes nothing); the login is the one whose
  current invitation it is. A token past its seven days that is still the
  login's current one has run out; any other refused token is unknown, and
  so is the token of a login already opened: between "Go to my view" and
  the sign-in it makes, the login holds the welcome page's own token,
  which must never open the welcome page a second time.
  """
  @spec by_invitation(String.t()) :: {:ok, GuestLogin.t()} | {:error, :not_found | :expired}
  def by_invitation(token) when is_binary(token) do
    case Jwt.verify(token, User) do
      {:ok, %{"act" => @invitation_action, "jti" => jti}, _resource} ->
        case current_invitation(jti) do
          %GuestLogin{opened_at: nil} = login ->
            {:ok, login}

          %GuestLogin{} = login ->
            Logger.warning("Guest logins: the opened invitation of #{login.id} was opened again")
            {:error, :not_found}

          nil ->
            {:error, :not_found}
        end

      _refused ->
        with {:ok, %{"act" => @invitation_action, "jti" => jti}} <- Jwt.peek(token),
             %GuestLogin{opened_at: nil} <- current_invitation(jti) do
          {:error, :expired}
        else
          _ -> {:error, :not_found}
        end
    end
  end

  def by_invitation(_token), do: {:error, :not_found}

  @doc false
  # The login whose current invitation has the jti, with its user, or nil.
  def current_invitation(jti) do
    query = GuestLogin |> Ash.Query.filter(invitation_jti == ^jti) |> Ash.Query.load(:user)

    case read(query) do
      {:ok, [login]} -> login
      _ -> nil
    end
  end

  @doc "How many browsers the user is signed in on: sessions not yet expired or revoked."
  @spec devices(Ash.UUID.t()) :: non_neg_integer()
  def devices(user_id) do
    subject = "user?id=#{user_id}"
    now = DateTime.utc_now()

    Token
    |> Ash.Query.filter(subject == ^subject and purpose == "user" and expires_at > ^now)
    |> Ash.count(authorize?: false)
    |> case do
      {:ok, count} ->
        count

      {:error, error} ->
        Logger.error(
          "Guest logins: counting the sessions of #{user_id} failed: #{inspect(error)}"
        )

        0
    end
  end

  # ── inviting ────────────────────────────────────────────────────────

  @doc """
  Invites a person: finds or makes their user, keeps the login with a new
  invitation, and mails it; without mail, returns the invitation's
  address for the admin to pass on (`{:ok, login, url}`).
  `{:error, message}` says in words why not.
  """
  @spec invite(Ash.UUID.t(), User.t(), invitation()) ::
          {:ok, GuestLogin.t()} | {:ok, GuestLogin.t(), String.t()} | {:error, String.t()}
  def invite(tenant_id, actor, invitation) do
    # Read once: the event, the mail and the answer agree on it.
    mail? = SystemSettings.email_enabled?()

    with :ok <- may_invite(tenant_id, actor),
         :ok <- way_in_without_mail(invitation.sign_in_with, mail?),
         {:ok, email} <- address(invitation.email),
         {:ok, user} <- guest_user(tenant_id, email, invitation.name),
         {:ok, token, attrs} <- invitation_attrs(user, actor, invitation),
         {:ok, login} <-
           create(
             Map.merge(attrs, %{
               tenant_id: tenant_id,
               user_id: user.id,
               person_id: invitation.person_id,
               events: [event(handed_over("invited by #{name_of(actor)}", actor, mail?))]
             })
           ),
         :ok <- mail_or_forget(login, user, actor, invitation, token, mail?) do
      passed_on(login, token, mail?)
    end
  end

  # Without mail the admin is handed the invitation's address to pass on,
  # and the login's events say who held it.
  defp handed_over(what, _actor, true), do: what

  defp handed_over(what, actor, false),
    do: "#{what}, not mailed: its link was given to #{name_of(actor)} to pass on"

  # Without mail, a link by mail could never arrive.
  defp way_in_without_mail(:link, false),
    do:
      {:error,
       "Mail is not set up, so a link by mail cannot be the way in. Choose a password, and pass the invitation on yourself."}

  defp way_in_without_mail(_way, _mail?), do: :ok

  defp renewed_way(%{sign_in_with: :link} = invitation, false),
    do: %{invitation | sign_in_with: :password}

  defp renewed_way(invitation, _mail?), do: invitation

  # Mailed: the login. Not mailed: the login and the invitation's address,
  # for the admin to pass on.
  defp passed_on(login, _token, true), do: {:ok, login}
  defp passed_on(login, token, false), do: {:ok, login, EndpointConfig.url(["welcome", token])}

  # An invitation that could not be mailed is not kept: nobody can open it,
  # and the admin tries again once mail works. Without mail there is
  # nothing to send: the admin passes it on. A user a login taken away
  # turned off is turned on again only after that, so an invitation that
  # did not go out leaves it off.
  defp mail_or_forget(login, user, actor, invitation, token, mail?) do
    case maybe_mail(login, user, actor, invitation, token, mail?) do
      :ok ->
        case enabled(user) do
          :ok -> :ok
          {:error, _logged} -> forget(login, "its login could not be turned on again")
        end

      {:error, _logged} ->
        forget(login, "the mail did not go out")
    end
  end

  defp forget(login, why) do
    # Once the login is gone its link finds nobody, revoked or not; a
    # failed revoke is logged by `revoke_invitation/1`.
    _ = revoke_invitation(login)

    case destroy(login) do
      :ok ->
        {:error,
         "The invitation could not be sent: #{why}. Nothing was kept; try again in a moment."}

      {:error, _} ->
        {:error,
         "The invitation could not be sent: #{why}, and the login it made could not be removed. Take the login away, then try again."}
    end
  end

  @doc """
  Sends the invitation again with a new link, good for seven days from
  now; the link sent before is revoked. Without mail, returns the new
  address for the admin to pass on, as `invite/3` does, and an invitation
  made for a link offers a password instead: a link by mail could never
  arrive.
  """
  @spec send_again(GuestLogin.t(), User.t(), invitation()) ::
          {:ok, GuestLogin.t()} | {:ok, GuestLogin.t(), String.t()} | {:error, String.t()}
  def send_again(%GuestLogin{} = login, actor, invitation) do
    mail? = SystemSettings.email_enabled?()
    invitation = renewed_way(invitation, mail?)

    with :ok <- may_invite(login.tenant_id, actor),
         {:ok, user} <- user(login.user_id),
         {:ok, token, attrs} <- invitation_attrs(user, actor, invitation),
         {:ok, renewed} <-
           update(
             login,
             add_event(attrs, login, handed_over("invitation sent again", actor, mail?))
           ) do
      # The link sent before is revoked only once the login holds the new
      # one: a step that fails leaves the old link working. From here the
      # old link finds no login (`current_invitation/1`) whether or not the
      # revoke goes through; a failed one is logged by `revoke_invitation/1`.
      _ = revoke_invitation(login)

      with :ok <- maybe_mail(renewed, user, actor, invitation, token, mail?),
           do: passed_on(renewed, token, mail?)
    end
  end

  @doc """
  A link that signs in the guest of `login` once, within 15 minutes: the
  link the mail carries, for the admin to pass on when mail is not set
  up. Only without mail (with mail the guest asks for their own link on
  the sign-in page, and nobody else needs to hold one), for an opened
  login that signs in with a link, and only when it is all the user has
  (`only_here?/2`): the link signs in as the user, so an admin never gets
  one for someone who also logs in elsewhere.
  """
  @spec sign_in_link(GuestLogin.t(), User.t()) :: {:ok, String.t()} | {:error, String.t()}
  def sign_in_link(%GuestLogin{} = login, actor) do
    strategy = AshAuthentication.Info.strategy!(User, :magic_link)

    with :ok <- admin(login.tenant_id, actor),
         :ok <- no_mail_for_links(),
         :ok <- link_login(login),
         {:ok, user} <- user(login.user_id),
         :ok <- only_here(user, login, "a sign-in link is not made for them here"),
         # The event first: no link exists that the login does not record.
         {:ok, _login} <-
           update(login, add_event(%{}, login, "sign-in link made by #{name_of(actor)}")),
         {:ok, token} <- link_token(strategy, user) do
      {:ok, EndpointConfig.url(["sign-in", "link", token])}
    end
  end

  defp no_mail_for_links do
    if SystemSettings.email_enabled?(),
      do:
        {:error,
         "Mail is set up, so the guest asks for a link on the sign-in page; no link is made here."},
      else: :ok
  end

  defp link_login(%GuestLogin{opened_at: nil}),
    do: {:error, "The invitation is not opened yet: pass the invitation on instead."}

  defp link_login(%GuestLogin{sign_in_with: :link}), do: :ok

  defp link_login(_login),
    do: {:error, "This guest signs in with a password, not a link."}

  defp link_token(strategy, user) do
    case MagicLink.request_token_for(strategy, user) do
      {:ok, token} ->
        {:ok, token}

      error ->
        Logger.error("Guest logins: no sign-in link for #{user.id}: #{inspect(error)}")
        {:error, "The link could not be made."}
    end
  end

  @doc """
  Withdraws an invitation not opened yet, or takes an opened login away:
  the invitation's token is revoked, the record goes, every session of the
  user ends, and a user that has no other login is disabled.
  """
  @spec take_away(GuestLogin.t(), User.t()) :: :ok | {:error, String.t()}
  def take_away(%GuestLogin{} = login, actor) do
    with :ok <- admin(login.tenant_id, actor),
         {:ok, user} <- user(login.user_id),
         only_here? = only_here?(user, login),
         :ok <- revoke_invitation(login),
         :ok <- remove_guest_membership(login),
         :ok <- destroy(login) do
      if only_here?, do: disable(user), else: leave_tenant(user, login.tenant_id)
    end
  end

  @doc """
  Ends every session of the guest; the login stays. Refused when the user
  has more than this login (a member somewhere, or a guest of another
  tenant): those sessions are not this tenant's to end.
  """
  @spec sign_out_everywhere(GuestLogin.t(), User.t()) ::
          {:ok, GuestLogin.t()} | {:error, String.t()}
  def sign_out_everywhere(%GuestLogin{} = login, actor) do
    with :ok <- admin(login.tenant_id, actor),
         {:ok, user} <- user(login.user_id),
         :ok <- only_here(user, login),
         :ok <- sign_out_user(user) do
      update(login, add_event(%{}, login, "signed out everywhere by #{name_of(actor)}"))
    end
  end

  @doc """
  Whether this login is all the user has: made for a guest login, no
  membership, no guest membership elsewhere and no other login, opened or
  not. Only then may the tenant's admin end the user's sessions or turn
  it off. A read that fails answers no: the admin is refused, and a login
  taken away leaves the tenant instead of turning the user off.
  """
  @spec only_here?(User.t(), GuestLogin.t()) :: boolean()
  def only_here?(%User{} = user, %GuestLogin{} = login) do
    with true <- user.made_for_guest == true and not user.is_super_admin,
         {:ok, []} <- read_memberships(user.id),
         {:ok, guest} <- guest_memberships(user.id),
         {:ok, logins} <- all_of_user(user.id) do
      Enum.all?(guest, &(&1.tenant_id == login.tenant_id)) and
        Enum.all?(logins, &(&1.id == login.id))
    else
      _not_only_or_unread -> false
    end
  end

  @doc """
  The users with the address `email` that have an opened login signing in
  with a link (`Preparations.OnlyLinkGuests`): only they are made a
  sign-in link token when one is asked for.
  """
  @spec link_user_ids(term()) :: [Ash.UUID.t()]
  def link_user_ids(email) when is_binary(email) or is_struct(email) do
    query =
      GuestLogin
      |> Ash.Query.filter(
        user.email == ^email and sign_in_with == :link and not is_nil(opened_at)
      )
      |> Ash.Query.select([:user_id])

    case read(query) do
      {:ok, logins} -> logins |> Enum.map(& &1.user_id) |> Enum.uniq()
      {:error, _logged} -> []
    end
  end

  def link_user_ids(_email), do: []

  @doc "`only_here?/2` for the user of `login`, read now; false when it is gone."
  @spec only_here?(GuestLogin.t()) :: boolean()
  def only_here?(%GuestLogin{} = login) do
    case user(login.user_id) do
      {:ok, user} -> only_here?(user, login)
      _gone -> false
    end
  end

  defp only_here(user, login),
    do:
      only_here(
        user,
        login,
        "their sessions are not ended from here. Taking the login away ends their access to this tenant at once"
      )

  defp only_here(user, login, so) do
    if only_here?(user, login),
      do: :ok,
      else: {:error, "#{name_of(user)} also logs in elsewhere, so #{so}."}
  end

  # The guest pages of `tenant_id` that the user has open close; the rest
  # of what the user has is not touched.
  defp leave_tenant(user, tenant_id) do
    Phoenix.PubSub.broadcast(
      Alternera.PubSub,
      "user_status:#{user.id}",
      {:guest_access_removed, tenant_id}
    )

    :ok
  end

  @doc """
  Tells the guest pages of `person_id` in `tenant_id` that what they show
  changed (a part given, changed or taken away): they read it again
  (`AlterneraWeb.GuestAuth`). A person without a login has no pages; a
  failed read is logged by `read/1`, and the page still reads the person
  again before it writes (`GuestAuth.current_person/1`).
  """
  @spec view_changed(Ash.UUID.t(), Ash.UUID.t()) :: :ok
  def view_changed(tenant_id, person_id) do
    case of_person(tenant_id, person_id) do
      %GuestLogin{user_id: user_id} ->
        Phoenix.PubSub.broadcast(
          Alternera.PubSub,
          "user_status:#{user_id}",
          {:guest_view_changed, tenant_id}
        )

      nil ->
        :ok
    end

    :ok
  end

  # ── the guest's side ────────────────────────────────────────────────

  @doc """
  The guest opens the invitation: their name, how they sign in (and the
  password, when they chose one). `AlterneraWeb.WelcomeLive` then posts
  the invitation's token to the `:invitation` strategy's sign-in route,
  which uses it up and signs the guest in.
  """
  @spec accept(GuestLogin.t(), map()) :: {:ok, User.t(), String.t()} | {:error, String.t()}
  def accept(%GuestLogin{} = login, params) do
    way = if params["sign_in_with"] == "password", do: :password, else: :link

    with {:ok, login} <- still_open(login),
         :ok <- first_way_in(login),
         {:ok, user} <- user(login.user_id),
         {:ok, user} <- rename(user, params["name"]),
         {:ok, user} <- set_password(user, way, params),
         {:ok, token, jti} <- sign_in_token(user, way),
         :ok <- add_guest_membership(login),
         {:ok, _login} <-
           update(
             login,
             add_event(
               Map.merge(%{sign_in_with: way, opened_at: DateTime.utc_now()}, jti),
               login,
               "opened the invitation and signed in for the first time"
             )
           ) do
      stop_mailed_token(login, way)
      {:ok, user, token}
    end
  end

  # The welcome page signs the guest in with a new invitation token, which
  # the login keeps as its jti until it is used. The token in the mail is
  # stopped: setting a password revokes every token of the user
  # (`Changes.RevokeTokensOnPasswordChange`), and a guest who chose a link
  # has it revoked once the login is opened (`stop_mailed_token/2`), so a
  # mail that is forwarded or opened again never signs anyone in once the
  # invitation is accepted. Until then the mailed token stays good: a step
  # that fails leaves the guest an invitation they can open again.
  defp sign_in_token(user, way) do
    strategy = AshAuthentication.Info.strategy!(User, :invitation)

    with {:ok, token} <- MagicLink.request_token_for(strategy, user),
         {:ok, %{"jti" => jti}} <- Jwt.peek(token) do
      {:ok, token, %{invitation_jti: jti}}
    else
      error ->
        Logger.error("Guest logins: no sign-in token for #{user.id}: #{inspect(error)}")

        {:error,
         if(way == :password,
           do: "Your password is set, but you could not be signed in. Sign in with it.",
           else: "You could not be signed in. Open the invitation again."
         )}
    end
  end

  # The login now holds the new token's jti, so `Preparations.AcceptedInvitation`
  # finds nobody through the mailed token whether or not this revoke goes
  # through; a failure is logged by `revoke_invitation/1` and does not stop
  # the sign-in.
  # `accept/2` sets `way` to :link or :password only; :own comes from
  # `accept_signed_in/2`, which revokes on its own.
  defp stop_mailed_token(login, :link), do: revoke_invitation(login)
  defp stop_mailed_token(_login, :password), do: :ok

  @doc """
  Whether the invitation is the user's first way in: an invitation not
  opened yet, of a user made for a guest login, no member anywhere, with
  no login opened yet. Only then does the welcome page set a name and a
  way to sign in, and the token sign the user in. Anyone who can already
  sign in accepts while signed in as themselves (`accept_signed_in/2`), so
  the link alone never changes their password; an invitation already
  opened is never opened again, so the token the welcome page holds
  between accepting and signing in cannot set a password a second time. A
  read that fails answers no.
  """
  @spec first_way_in?(GuestLogin.t()) :: boolean()
  def first_way_in?(%GuestLogin{opened_at: %DateTime{}}), do: false

  def first_way_in?(%GuestLogin{} = login) do
    with {:ok, %User{made_for_guest: true, is_super_admin: false} = user} <- user(login.user_id),
         {:ok, []} <- read_memberships(user.id),
         {:ok, []} <- opened_of_user(user.id) do
      true
    else
      _not_first_or_unread -> false
    end
  end

  # The login as it is now, when `login` still holds the invitation that is
  # good: one sent again, withdrawn or opened since a welcome page read it
  # lets nobody in.
  defp still_open(%GuestLogin{id: id, invitation_jti: jti}) do
    case read(GuestLogin |> Ash.Query.filter(id == ^id) |> Ash.Query.load(:user)) do
      {:ok, [%GuestLogin{invitation_jti: ^jti, opened_at: nil} = login]} when is_binary(jti) ->
        {:ok, login}

      {:ok, _another_or_none} ->
        Logger.warning("Guest logins: an invitation of #{id} that no longer holds was accepted")
        {:error, "This invitation no longer works. Open the newest one you were sent."}

      {:error, _logged} ->
        {:error, "The invitation could not be read. Try again."}
    end
  end

  defp first_way_in(login) do
    if first_way_in?(login),
      do: :ok,
      else:
        {:error,
         "You already have a login: sign in as you always do, then open the invitation again."}
  end

  @doc """
  An account that existed before the invitation accepts it while signed in
  as itself: it keeps the way it signs in, its name and its password; the
  invitation's token is revoked, never used to sign in.
  """
  @spec accept_signed_in(GuestLogin.t(), User.t()) :: :ok | {:error, String.t()}
  # The membership comes first and the login is opened after it: a failure
  # leaves the invitation as it was, to be opened again (adding the
  # membership twice adds it once). Opening clears the jti, so the mailed
  # token finds no login whether or not the revoke after it goes through; a
  # failed revoke is logged by `revoke_invitation/1`.
  def accept_signed_in(%GuestLogin{opened_at: %DateTime{}} = login, %User{}) do
    Logger.warning("Guest logins: the opened invitation of #{login.id} was accepted again")
    {:error, "This invitation was opened already."}
  end

  def accept_signed_in(%GuestLogin{user_id: user_id} = login, %User{id: user_id}) do
    with {:ok, login} <- still_open(login),
         :ok <- add_guest_membership(login),
         {:ok, _login} <-
           update(
             login,
             add_event(
               %{sign_in_with: :own, opened_at: DateTime.utc_now(), invitation_jti: nil},
               login,
               "opened the invitation, signed in with the login they already had"
             )
           ) do
      _ = revoke_invitation(login)
      :ok
    end
  end

  def accept_signed_in(%GuestLogin{} = login, %User{} = user) do
    Logger.warning("Guest logins: #{user.id} tried to accept the invitation of #{login.id}")
    {:error, "This invitation is for someone else."}
  end

  @doc false
  # The invitation's token signed the guest in (`Preparations.AcceptedInvitation`):
  # it is used up, so the login lets go of its jti. A failed write is
  # logged by `update/2`; the stale jti is harmless, since the token itself
  # was used and AshAuthentication refuses it again.
  def invitation_used(%GuestLogin{} = login) do
    _ = update(login, %{invitation_jti: nil})
    :ok
  end

  @doc "The guest closed the \"This is your view\" card."
  @spec tour_done(GuestLogin.t()) :: {:ok, GuestLogin.t()} | {:error, String.t()}
  def tour_done(%GuestLogin{} = login), do: update(login, %{tour_done_at: DateTime.utc_now()})

  @doc "Notes a sign-in of a guest: when, and how."
  @spec signed_in(User.t(), String.t()) :: :ok
  def signed_in(%User{id: user_id}, how) do
    now = DateTime.utc_now()

    for login <- of_user(user_id) do
      # Coming in from the invitation is one event, not two.
      just_opened? = DateTime.diff(now, login.opened_at) < 120
      attrs = %{last_seen_at: now}

      update(
        login,
        if(just_opened?, do: attrs, else: add_event(attrs, login, "signed in #{how}"))
      )
    end

    :ok
  end

  # ── the guest's own sign-in settings ────────────────────────────────

  @doc """
  Whether the guest chooses how they sign in on their own page
  (`GuestLive.SignIn`): a user made for guest logins who is a member
  nowhere and not a super admin. Anyone else signs in with the login
  they had before the invitation and changes it where they always do.
  """
  @spec own_way?(User.t()) :: boolean()
  def own_way?(%User{} = user) do
    # A failed read is not "a member nowhere": `memberships/1` answers []
    # then, which would hand a member these controls.
    user.made_for_guest == true and not user.is_super_admin and
      read_memberships(user.id) == {:ok, []}
  end

  @doc "Whether a link by mail can reach a guest here: the licence and mail are on."
  @spec link_possible?() :: boolean()
  def link_possible? do
    Licensing.feature_enabled?(:multi_user) and SystemSettings.email_enabled?()
  end

  @doc """
  The guest's way in, from a link by mail to a password they choose.
  Refused when the user already has a password: a new one goes through
  `change_password/2`, which asks for the current one. Setting the
  password ends every session of the user, this one too
  (`Changes.RevokeTokensOnPasswordChange`), so the page sends them to sign
  in with it, and the guest is told by mail (`tell_by_mail/2`), so a
  password set from a browser left open does not go unnoticed. The
  password is set before the logins say so: a login that cannot be
  updated after it is logged and leaves both ways working, never neither.
  """
  @spec use_password(User.t(), map()) :: :ok | {:error, String.t()}
  def use_password(%User{} = user, params) do
    with :ok <- own_way(user),
         {:ok, user} <- user(user.id),
         :ok <- no_password_yet(user),
         {:ok, user} <- set_password(user, :password, params) do
      broadcast_signed_out(user)
      _ = set_way(user, :password, "chose a password instead of a link")
      tell_by_mail(user, :password_set)
    end
  end

  defp no_password_yet(%User{hashed_password: nil}), do: :ok

  defp no_password_yet(user) do
    Logger.warning("Guest logins: #{user.id} has a password; a new one needs the current one")
    {:error, "You already have a password: change it with the current one."}
  end

  @doc """
  A new password in place of the one the guest has, checked against the
  current one as for a member (`User` action `:change_password`). Every
  session ends, as above.
  """
  @spec change_password(User.t(), map()) :: :ok | {:error, String.t()}
  def change_password(%User{} = user, params) do
    with :ok <- own_way(user),
         {:ok, user} <- user(user.id) do
      user
      |> Ash.Changeset.for_update(
        :change_password,
        %{
          current_password: params["current_password"] || "",
          password: params["password"] || "",
          password_confirmation: params["password_confirmation"] || ""
        },
        actor: user
      )
      |> Ash.update(actor: user)
      |> case do
        {:ok, user} ->
          broadcast_signed_out(user)
          _ = set_way(user, :password, "changed their password")
          tell_by_mail(user, :password_changed)

        {:error, error} ->
          Logger.warning(
            "Guest logins: the new password of #{user.id} was refused: #{inspect(error)}"
          )

          {:error, password_refused(error)}
      end
    end
  end

  defp password_refused(error) do
    SignInThrottled.text(error) ||
      "The current password is wrong, or the new one is shorter than 8 characters or not typed the same twice."
  end

  @doc """
  The guest's way in, from a password to a link by mail: the logins say
  so first, then the password is removed, which ends every session of
  the user (`Changes.RevokeTokensOnPasswordChange`). Refused when no link
  can reach them (`link_possible?/0`).
  """
  @spec use_link(User.t()) :: :ok | {:error, String.t()}
  def use_link(%User{} = user) do
    with :ok <- own_way(user),
         :ok <- link_reaches(),
         :ok <- set_way(user, :link, "chose a link by mail instead of a password") do
      user
      |> Ash.Changeset.for_update(:clear_guest_password, %{})
      |> Ash.update(actor: SystemActor.new())
      |> case do
        {:ok, user} ->
          tell_by_mail(user, :link)

        {:error, error} ->
          Logger.error(
            "Guest logins: removing the password of #{user.id} failed: #{inspect(error)}"
          )

          {:error, "Your password could not be removed. It still works; try again."}
      end
    end
  end

  @doc """
  Ends every session of the guest, the one asking included; the logins
  record that they did it themselves.
  """
  @spec sign_out_own(User.t()) :: :ok | {:error, String.t()}
  def sign_out_own(%User{} = user) do
    with :ok <- sign_out_user(user) do
      for login <- of_user(user.id),
          do: update(login, add_event(%{}, login, "signed out everywhere themselves"))

      :ok
    end
  end

  @doc """
  When the guest signed in: the latest sign-in and the one before it, from
  what the login records. Either may be nil.
  """
  @spec sign_ins(GuestLogin.t()) :: {DateTime.t() | nil, DateTime.t() | nil}
  def sign_ins(%GuestLogin{} = login) do
    earlier =
      login.events
      |> Enum.filter(&String.starts_with?(&1["what"] || "", "signed in"))
      |> Enum.map(&parse_at(&1["at"]))
      |> Enum.reject(&(is_nil(&1) or not earlier?(&1, login.last_seen_at)))

    {login.last_seen_at, List.first(earlier)}
  end

  # The latest sign-in's own event is written a moment after `last_seen_at`.
  defp earlier?(_at, nil), do: true
  defp earlier?(at, last), do: DateTime.compare(at, last) == :lt

  defp parse_at(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _offset} -> at
      _ -> nil
    end
  end

  defp parse_at(_at), do: nil

  @doc "The name of whoever invited the guest into `login`'s tenant, or nil."
  @spec invited_by_name(GuestLogin.t()) :: String.t() | nil
  def invited_by_name(%GuestLogin{invited_by_id: nil}), do: nil

  def invited_by_name(%GuestLogin{invited_by_id: id}) do
    case user(id) do
      {:ok, user} -> name_of(user)
      {:error, _logged} -> nil
    end
  end

  defp own_way(user) do
    if own_way?(user),
      do: :ok,
      else: {:error, "You sign in with the login you already had; change it there."}
  end

  defp link_reaches do
    if link_possible?(),
      do: :ok,
      else: {:error, "No link by mail can be sent here, so a password is the only way in."}
  end

  # Every opened login of the user signs in the same way: the way belongs
  # to the user, not to a tenant.
  defp set_way(user, way, what) do
    with {:ok, logins} <- opened_of_user(user.id) do
      logins
      |> Enum.reject(&(&1.sign_in_with == :own))
      |> Enum.reduce_while(:ok, fn login, :ok ->
        case update(login, add_event(%{sign_in_with: way}, login, what)) do
          {:ok, _login} -> {:cont, :ok}
          {:error, _logged} = error -> {:halt, error}
        end
      end)
    end
  end

  defp broadcast_signed_out(user) do
    Phoenix.PubSub.broadcast(Alternera.PubSub, "user_status:#{user.id}", :sessions_revoked)
  end

  # Tells the guest that the way they sign in changed. It is sent after the
  # change is made and never undoes it: a mail that cannot go is logged.
  # Without mail there is nobody to tell.
  defp tell_by_mail(user, what) do
    settings = SystemSettings.email()

    if SystemSettings.email_enabled?(settings) do
      {sender_name, sender_address} = Email.sender(settings)
      {subject, said} = told(what)

      text = """
      #{said}

      If this was not you, tell whoever invited you at once: they can sign you out everywhere and take the login away.
      """

      mail =
        new()
        |> from({sender_name, sender_address})
        |> to(to_string(user.email))
        |> subject(subject)
        |> text_body(text)
        |> html_body(
          "<p>#{said}</p><p style=\"color:#6b7280;font-size:13px\">If this was not you, tell whoever invited you at once: they can sign you out everywhere and take the login away.</p>"
        )

      case Email.deliver(mail, settings) do
        {:ok, _} ->
          :ok

        {:error, error} ->
          Logger.error(
            "Guest logins: the mail about #{what} to #{user.id} was not sent: #{inspect(error)}"
          )
      end
    end

    :ok
  end

  defp told(:password_set),
    do:
      {"A password was set for your Alternera login",
       "A password was set for your login. From now on you sign in with it, and you were signed out everywhere."}

  defp told(:password_changed),
    do:
      {"Your Alternera password was changed",
       "Your password was changed, and you were signed out everywhere."}

  defp told(:link),
    do:
      {"You now sign in to Alternera with a link",
       "Your password was removed. From now on you sign in with a link by mail, and you were signed out everywhere."}

  @doc """
  Whether a link by mail may be sent to `user`: a user made for a guest
  login who signs in with a link, with the licence and mail on. Notes the
  send. How often one may be asked for is limited before this, per address
  and per account (`Accounts.SignInThrottle.link_request/2`), and nothing
  reaches this without it: the request read finds a user only with the
  `alternera_link_request` context (`Preparations.OnlyLinkGuests`), which
  only `AlterneraWeb.SignInLive` sets, after the throttle let it through.
  """
  @spec link_allowed?(User.t()) :: boolean()
  def link_allowed?(%User{} = user) do
    # A disabled user is not checked here: the request read never finds
    # one (`Preparations.OnlyLinkGuests` filters `disabled == false`), so
    # this sender is never called for one.
    logins = Enum.filter(of_user(user.id), &(&1.sign_in_with == :link))

    allowed =
      Map.get(user, :made_for_guest) == true and logins != [] and
        Licensing.feature_enabled?(:multi_user) and SystemSettings.email_enabled?()

    if allowed, do: Enum.each(logins, &update(&1, %{last_link_at: DateTime.utc_now()}))
    allowed
  end

  # ── mail ────────────────────────────────────────────────────────────

  @doc "The invitation mail as sent, for the admin's \"See the mail\"."
  @spec invitation_mail(User.t(), invitation(), String.t()) :: Swoosh.Email.t()
  def invitation_mail(actor, invitation, url) do
    {sender_name, sender_address} = Email.sender(SystemSettings.email())

    new()
    |> from({sender_name || "Alternera", sender_address || "alternera@localhost"})
    |> to({invitation.name, invitation.email})
    |> reply_to(to_string(actor.email))
    |> subject(invitation.subject)
    |> html_body(invitation_html(actor, invitation, url))
    |> text_body(invitation_text(actor, invitation, url))
  end

  defp maybe_mail(login, user, actor, invitation, token, true),
    do: mail_invitation(login, user, actor, invitation, token)

  defp maybe_mail(_login, _user, _actor, _invitation, _token, false), do: :ok

  defp mail_invitation(login, user, actor, invitation, token) do
    url = EndpointConfig.url(["welcome", token])
    mail = invitation_mail(actor, %{invitation | email: to_string(user.email)}, url)

    case Email.deliver(mail) do
      {:ok, _} ->
        :ok

      {:error, error} ->
        Logger.error(
          "Guest logins: the invitation of #{login.id} was not sent: #{inspect(error)}"
        )

        {:error, "The invitation could not be sent: the mail did not go out."}
    end
  end

  defp invitation_html(actor, invitation, url) do
    finds =
      case invitation[:finds] || [] do
        [] ->
          ""

        lines ->
          "<p>In your view you will find:</p><ul>" <>
            Enum.map_join(lines, &"<li>#{h(&1)}</li>") <> "</ul>"
      end

    """
    <p>#{invitation.text |> h() |> String.replace("\n", "<br>")}</p>
    #{finds}
    <p><a href="#{url}" style="display:inline-block;padding:10px 20px;background-color:#2563eb;color:white;text-decoration:none;border-radius:5px">Open your view</a></p>
    <p style="color:#6b7280;font-size:13px">The button works for #{@invitation_days} days and only for you. Answering this mail reaches #{h(name_of(actor))}. If you did not expect this, do nothing: nothing happens until you open it.</p>
    """
  end

  defp invitation_text(actor, invitation, url) do
    finds =
      case invitation[:finds] || [] do
        [] ->
          ""

        lines ->
          "In your view you will find:\n" <> Enum.map_join(lines, "\n", &"- #{&1}") <> "\n\n"
      end

    """
    #{invitation.text}

    #{finds}Open your view: #{url}

    The link works for #{@invitation_days} days and only for you. Answering this mail reaches #{name_of(actor)}. If you did not expect this, do nothing: nothing happens until you open it.
    """
  end

  defp h(text), do: text |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()

  # ── helpers ─────────────────────────────────────────────────────────

  defp may_invite(tenant_id, actor) do
    if Licensing.feature_enabled?(:multi_user),
      do: admin(tenant_id, actor),
      else: {:error, "A login for someone other than the admin needs the licence."}
  end

  defp admin(_tenant_id, %User{is_super_admin: true}), do: :ok

  defp admin(tenant_id, actor) do
    case TenantRole.tenant_admin(actor, tenant_id) do
      {:ok, true} ->
        :ok

      {:ok, false} ->
        Logger.warning("Guest logins: #{actor.id} is not an admin of #{tenant_id}")
        {:error, "Only an admin of the tenant can do this."}

      {:error, _} ->
        {:error, "Whether you are an admin could not be read."}
    end
  end

  defp address(email) when is_binary(email) do
    email = String.trim(email)

    if Regex.match?(~r/^[^\s@]+@[^\s@]+\.[^\s@]+$/, email),
      do: {:ok, email},
      else: {:error, "#{inspect(email)} is not a mail address."}
  end

  defp address(_), do: {:error, "The person has no mail address."}

  # The user with the address, made when nobody has it, turned on again
  # when a login taken away turned it off (never when the installation
  # did). A member of the tenant is not a guest.
  defp guest_user(tenant_id, email, name) do
    case read(User |> Ash.Query.filter(email == ^email)) do
      {:ok, [user]} ->
        existing_guest_user(user, email, member_of(user, tenant_id))

      {:ok, []} ->
        User
        |> Ash.Changeset.for_create(:create_guest, %{email: email, name: name})
        |> Ash.create(actor: SystemActor.new())
        |> logged("make the user for #{email}")

      {:error, _} = error ->
        error |> logged("look up #{email}")
    end
  end

  defp existing_guest_user(%User{is_super_admin: true}, email, _member_here),
    do: {:error, "#{email} is an administrator of the installation."}

  defp existing_guest_user(_user, email, :unknown),
    do: {:error, "Whether #{email} is a member here could not be read. Try again."}

  defp existing_guest_user(_user, email, true),
    do:
      {:error,
       "#{email} already logs in here as a member: link the person to that login instead."}

  # Turned on again only once the invitation is out (`mail_or_forget/6`):
  # a mail that fails leaves it off.
  defp existing_guest_user(%User{disabled: true, guest_disabled: true} = user, _email, false),
    do: {:ok, user}

  defp existing_guest_user(%User{disabled: true} = user, email, false) do
    Logger.warning("Guest logins: #{user.id} is turned off by the installation; not invited")

    {:error,
     "#{email} has a login that the installation turned off. An administrator of the installation can turn it on again."}
  end

  defp existing_guest_user(user, _email, false), do: {:ok, user}

  defp member_of(user, tenant_id) do
    case read_memberships(user.id) do
      {:ok, rows} -> Enum.any?(rows, &(&1.tenant_id == tenant_id))
      {:error, _logged} -> :unknown
    end
  end

  # A new token from the `:invitation` strategy, stored in Accounts.Token;
  # the login keeps its jti and, to show, when it runs out.
  defp invitation_attrs(user, actor, invitation) do
    strategy = AshAuthentication.Info.strategy!(User, :invitation)

    with {:ok, token} <- MagicLink.request_token_for(strategy, user),
         {:ok, %{"jti" => jti, "exp" => exp}} <- Jwt.peek(token) do
      {:ok, token,
       %{
         sign_in_with: invitation.sign_in_with,
         invitation_text: invitation.text,
         invitation_jti: jti,
         invitation_expires_at: DateTime.from_unix!(exp),
         invited_at: DateTime.utc_now(),
         invited_by_id: actor.id
       }}
    else
      error ->
        Logger.error("Guest logins: no invitation token for #{user.id}: #{inspect(error)}")
        {:error, "The invitation could not be made."}
    end
  end

  # Revokes the login's current invitation token, if it has one.
  defp revoke_invitation(%GuestLogin{invitation_jti: nil}), do: :ok

  defp revoke_invitation(%GuestLogin{invitation_jti: jti, user_id: user_id} = login) do
    case TokenResource.Actions.revoke_jti(Token, jti, "user?id=#{user_id}") do
      :ok ->
        :ok

      {:error, error} ->
        Logger.error(
          "Guest logins: revoking the invitation of #{login.id} failed: #{inspect(error)}"
        )

        {:error, "The link sent before could not be stopped."}
    end
  end

  defp rename(user, name) when is_binary(name) do
    case String.trim(name) do
      "" ->
        {:ok, user}

      name when name == user.name ->
        {:ok, user}

      name ->
        user
        |> Ash.Changeset.for_update(:update, %{name: name})
        |> Ash.update(actor: SystemActor.new())
        |> logged("rename #{user.id}")
    end
  end

  defp rename(user, _), do: {:ok, user}

  defp set_password(user, :link, _params), do: {:ok, user}

  defp set_password(user, :password, params) do
    user
    |> Ash.Changeset.for_update(:set_guest_password, %{
      password: params["password"] || "",
      password_confirmation: params["password_confirmation"] || ""
    })
    |> Ash.update(actor: SystemActor.new())
    |> case do
      {:ok, user} ->
        {:ok, user}

      {:error, error} ->
        Logger.warning("Guest logins: the password of #{user.id} was refused: #{inspect(error)}")
        {:error, "The password needs at least 8 characters, typed the same twice."}
    end
  end

  defp sign_out_user(user) do
    strategy = AshAuthentication.Info.strategy!(User, :log_out_everywhere)

    case AshAuthentication.Strategy.action(strategy, :log_out_everywhere, %{user: user},
           actor: SystemActor.new()
         ) do
      :ok ->
        Phoenix.PubSub.broadcast(Alternera.PubSub, "user_status:#{user.id}", :sessions_revoked)
        :ok

      {:error, error} ->
        Logger.error("Guest logins: signing #{user.id} out everywhere failed: #{inspect(error)}")
        {:error, "The sessions could not be ended."}
    end
  end

  defp disable(user) do
    user
    |> Ash.Changeset.for_update(:disable_guest, %{})
    |> Ash.update(actor: SystemActor.new())
    |> case do
      {:ok, _} ->
        :ok

      {:error, error} ->
        Logger.error("Guest logins: disabling #{user.id} failed: #{inspect(error)}")
        {:error, "The login was taken away, but its user could not be disabled."}
    end
  end

  defp enabled(%User{disabled: true} = user) do
    user
    |> Ash.Changeset.for_update(:enable_guest, %{})
    |> Ash.update(actor: SystemActor.new())
    |> logged("enable #{user.id}")
    |> case do
      {:ok, _user} -> :ok
      {:error, _logged} = error -> error
    end
  end

  defp enabled(_user), do: :ok

  # The membership that lets the guest into the tenant, with the role
  # `:guest`; one there already (a second acceptance) is kept.
  defp add_guest_membership(login) do
    with {:ok, rows} <- guest_memberships(login.user_id) do
      add_guest_membership(login, Enum.any?(rows, &(&1.tenant_id == login.tenant_id)))
    end
  end

  defp add_guest_membership(_login, true), do: :ok

  defp add_guest_membership(login, false) do
    UserTenantMembership
    |> Ash.Changeset.for_create(:add_guest, %{
      user_id: login.user_id,
      tenant_id: login.tenant_id
    })
    |> Ash.create(actor: SystemActor.new())
    |> case do
      {:ok, _} ->
        :ok

      {:error, error} ->
        Logger.error(
          "Guest logins: adding the guest membership of #{login.user_id} failed: #{inspect(error)}"
        )

        {:error, "The guest could not be let in."}
    end
  end

  defp remove_guest_membership(login) do
    UserTenantMembership
    |> Ash.Query.set_context(%{include_guests: true})
    |> Ash.Query.filter(
      user_id == ^login.user_id and tenant_id == ^login.tenant_id and role == :guest
    )
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, rows} ->
        Enum.reduce_while(rows, :ok, fn row, :ok ->
          case Ash.destroy(row, actor: SystemActor.new()) do
            :ok ->
              {:cont, :ok}

            {:error, error} ->
              Logger.error(
                "Guest logins: removing the guest membership #{row.id} failed: #{inspect(error)}"
              )

              {:halt, {:error, "The login could not be taken away."}}
          end
        end)

      {:error, error} ->
        Logger.error(
          "Guest logins: reading the guest membership of #{login.user_id} failed: #{inspect(error)}"
        )

        {:error, "The login could not be taken away."}
    end
  end

  defp read_memberships(user_id) do
    UserTenantMembership
    |> Ash.Query.filter(user_id == ^user_id and disabled == false)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, rows} ->
        {:ok, rows}

      {:error, error} = failed ->
        Logger.error(
          "Guest logins: reading the memberships of #{user_id} failed: #{inspect(error)}"
        )

        failed
    end
  end

  defp user(user_id) do
    User |> Ash.get(user_id, actor: SystemActor.new()) |> logged("read user #{user_id}")
  end

  defp read(query) do
    query |> Ash.read(actor: SystemActor.new()) |> logged("read #{inspect(query.resource)}")
  end

  defp create(attrs) do
    GuestLogin
    |> Ash.Changeset.for_create(:invite, attrs)
    |> Ash.create(actor: SystemActor.new())
    |> logged("keep the login")
  end

  defp update(login, attrs) do
    login
    |> Ash.Changeset.for_update(:update, attrs)
    |> Ash.update(actor: SystemActor.new())
    |> logged("update login #{login.id}")
  end

  defp destroy(login) do
    case Ash.destroy(login, actor: SystemActor.new()) do
      :ok ->
        :ok

      error ->
        error
        |> logged("remove login #{login.id}")
        |> then(fn _ -> {:error, "The login could not be removed."} end)
    end
  end

  defp add_event(attrs, login, what) do
    Map.put(attrs, :events, Enum.take([event(what) | login.events], GuestLogin.events_kept()))
  end

  defp event(what), do: %{"at" => DateTime.to_iso8601(DateTime.utc_now()), "what" => what}

  defp name_of(%{name: name}) when is_binary(name) and name != "", do: name
  defp name_of(%{email: email}), do: to_string(email)

  defp logged({:ok, _} = ok, _what), do: ok

  defp logged({:error, error}, what) do
    Logger.error("Guest logins: could not #{what}: #{inspect(error)}")
    {:error, Alternera.ErrorMessage.human(error)}
  end
end
