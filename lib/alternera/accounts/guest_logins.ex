defmodule Alternera.Accounts.GuestLogins do
  @moduledoc """
  Guest logins (plan 072 phase 9): an admin invites a person, the person
  opens the invitation, chooses how they sign in, and comes in; the admin
  can send the invitation again, withdraw it, sign the guest out
  everywhere, or take the login away.

  A login for someone other than the admin is gated: inviting needs the
  licensed feature `:multi_user`, and mail set up, since the invitation
  and the links go by mail. Taking a login away and signing a guest out
  stay possible without the licence, like removing a member.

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
  `User.create_guest` when nobody has the address. Taking the login away
  removes the record; a user made for it that is a member nowhere and a
  guest nowhere else is disabled, which revokes every session, so it can
  sign in neither with a link nor with a password. A new invitation
  enables it again.
  """

  require Ash.Query
  require Logger

  import Swoosh.Email

  alias Alternera.Accounts.{GuestLogin, TenantRole, Token, User, UserTenantMembership}
  alias Alternera.{Email, EndpointConfig, Licensing, SystemActor, SystemSettings}
  alias AshAuthentication.{Jwt, TokenResource}
  alias AshAuthentication.Strategy.MagicLink

  @invitation_days 7
  @invitation_action "sign_in_with_invitation"
  @link_every_seconds 30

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

  @doc "The guest logins of a user, in every tenant, oldest first."
  @spec of_user(Ash.UUID.t()) :: [GuestLogin.t()]
  def of_user(user_id) do
    query =
      GuestLogin
      |> Ash.Query.filter(user_id == ^user_id and not is_nil(opened_at))
      |> Ash.Query.sort(inserted_at: :asc)

    case read(query) do
      {:ok, logins} -> logins
      {:error, _} -> []
    end
  end

  @doc "Whether the user is a guest somewhere and a member nowhere."
  @spec guest_only?(User.t()) :: boolean()
  def guest_only?(%User{is_super_admin: true}), do: false

  def guest_only?(%User{id: user_id}) do
    guest_memberships(user_id) != [] and memberships(user_id) == []
  end

  @doc """
  The user's guest memberships (role `:guest`), enabled ones in enabled
  tenants, oldest first: the tenants the user may enter as a guest.
  """
  @spec guest_memberships(Ash.UUID.t()) :: [UserTenantMembership.t()]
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
        rows

      {:error, error} ->
        Logger.error(
          "Guest logins: reading the guest memberships of #{user_id} failed: #{inspect(error)}"
        )

        []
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
  login's current one has run out; any other refused token is unknown.
  """
  @spec by_invitation(String.t()) :: {:ok, GuestLogin.t()} | {:error, :not_found | :expired}
  def by_invitation(token) when is_binary(token) do
    case Jwt.verify(token, User) do
      {:ok, %{"act" => @invitation_action, "jti" => jti}, _resource} ->
        case current_invitation(jti) do
          nil -> {:error, :not_found}
          login -> {:ok, login}
        end

      _refused ->
        with {:ok, %{"act" => @invitation_action, "jti" => jti}} <- Jwt.peek(token),
             %GuestLogin{} <- current_invitation(jti) do
          {:error, :expired}
        else
          _ -> {:error, :not_found}
        end
    end
  end

  def by_invitation(_token), do: {:error, :not_found}

  defp current_invitation(jti) do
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
  invitation, and mails it. `{:error, message}` says in words why not.
  """
  @spec invite(Ash.UUID.t(), User.t(), invitation()) ::
          {:ok, GuestLogin.t()} | {:error, String.t()}
  def invite(tenant_id, actor, invitation) do
    with :ok <- may_invite(tenant_id, actor),
         {:ok, email} <- address(invitation.email),
         {:ok, user} <- guest_user(tenant_id, email, invitation.name),
         {:ok, token, attrs} <- invitation_attrs(user, actor, invitation),
         {:ok, login} <-
           create(
             Map.merge(attrs, %{
               tenant_id: tenant_id,
               user_id: user.id,
               person_id: invitation.person_id,
               events: [event("invited by #{name_of(actor)}")]
             })
           ),
         :ok <- mail_or_forget(login, user, actor, invitation, token) do
      {:ok, login}
    end
  end

  # An invitation that could not be mailed is not kept: nobody can open it,
  # and the admin tries again once mail works.
  defp mail_or_forget(login, user, actor, invitation, token) do
    case mail_invitation(login, user, actor, invitation, token) do
      :ok ->
        :ok

      {:error, _} ->
        revoke_invitation(login)
        destroy(login)

        {:error,
         "The invitation could not be sent: the mail did not go out. Nothing was kept; try again once mail works."}
    end
  end

  @doc """
  Sends the invitation again with a new link, good for seven days from
  now; the link sent before is revoked.
  """
  @spec send_again(GuestLogin.t(), User.t(), invitation()) ::
          {:ok, GuestLogin.t()} | {:error, String.t()}
  def send_again(%GuestLogin{} = login, actor, invitation) do
    with :ok <- may_invite(login.tenant_id, actor),
         {:ok, user} <- user(login.user_id),
         :ok <- revoke_invitation(login),
         {:ok, token, attrs} <- invitation_attrs(user, actor, invitation),
         {:ok, login} <- update(login, add_event(attrs, login, "invitation sent again")),
         :ok <- mail_invitation(login, user, actor, invitation, token) do
      {:ok, login}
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
         :ok <- revoke_invitation(login),
         :ok <- remove_guest_membership(login),
         :ok <- destroy(login),
         {:ok, user} <- user(login.user_id) do
      if memberships(user.id) == [] and guest_memberships(user.id) == [] and
           of_user(user.id) == [] and
           not user.is_super_admin,
         do: disable(user),
         else: sign_out_user(user)
    end
  end

  @doc "Ends every session of the guest; the login stays."
  @spec sign_out_everywhere(GuestLogin.t(), User.t()) ::
          {:ok, GuestLogin.t()} | {:error, String.t()}
  def sign_out_everywhere(%GuestLogin{} = login, actor) do
    with :ok <- admin(login.tenant_id, actor),
         {:ok, user} <- user(login.user_id),
         :ok <- sign_out_user(user) do
      update(login, add_event(%{}, login, "signed out everywhere by #{name_of(actor)}"))
    end
  end

  # ── the guest's side ────────────────────────────────────────────────

  @doc """
  The guest opens the invitation: their name, how they sign in (and the
  password, when they chose one). `AlterneraWeb.WelcomeLive` then posts
  the invitation's token to the `:invitation` strategy's sign-in route,
  which uses it up and signs the guest in.
  """
  @spec accept(GuestLogin.t(), map()) :: {:ok, User.t()} | {:error, String.t()}
  def accept(%GuestLogin{} = login, params) do
    way = if params["sign_in_with"] == "password", do: :password, else: :link

    with {:ok, user} <- user(login.user_id),
         {:ok, user} <- rename(user, params["name"]),
         {:ok, user} <- set_password(user, way, params),
         {:ok, _login} <-
           update(
             login,
             add_event(
               %{
                 sign_in_with: way,
                 opened_at: DateTime.utc_now(),
                 invitation_jti: nil
               },
               login,
               "opened the invitation and signed in for the first time"
             )
           ),
         :ok <- add_guest_membership(login) do
      {:ok, user}
    end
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

  @doc """
  Whether a link by mail may be sent to `user` now: a guest who signs in
  with a link, the licence and mail on, and no link sent in the last
  `@link_every_seconds` seconds. Notes the send when it may.
  """
  @spec link_allowed?(User.t()) :: boolean()
  def link_allowed?(%User{} = user) do
    logins = Enum.filter(of_user(user.id), &(&1.sign_in_with == :link))
    now = DateTime.utc_now()

    recent? =
      Enum.any?(logins, fn login ->
        login.last_link_at && DateTime.diff(now, login.last_link_at) < @link_every_seconds
      end)

    allowed =
      logins != [] and not recent? and Licensing.feature_enabled?(:multi_user) and
        SystemSettings.email_enabled?()

    if allowed, do: Enum.each(logins, &update(&1, %{last_link_at: now}))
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
    cond do
      not Licensing.feature_enabled?(:multi_user) ->
        {:error, "A login for someone other than the admin needs the licence."}

      not SystemSettings.email_enabled?() ->
        {:error, "Mail is not set up, so the invitation cannot be sent."}

      true ->
        admin(tenant_id, actor)
    end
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

  # The user with the address, made when nobody has it, enabled again when
  # a login taken away disabled it. A member of the tenant is not a guest.
  defp guest_user(tenant_id, email, name) do
    case read(User |> Ash.Query.filter(email == ^email)) do
      {:ok, [user]} ->
        cond do
          user.is_super_admin ->
            {:error, "#{email} is an administrator of the installation."}

          Enum.any?(memberships(user.id), &(&1.tenant_id == tenant_id)) ->
            {:error,
             "#{email} already logs in here as a member: link the person to that login instead."}

          user.disabled ->
            enable(user)

          true ->
            {:ok, user}
        end

      {:ok, []} ->
        User
        |> Ash.Changeset.for_create(:create_guest, %{email: email, name: name})
        |> Ash.create(actor: SystemActor.new())
        |> logged("make the user for #{email}")

      {:error, _} = error ->
        error |> logged("look up #{email}")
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
    |> Ash.Changeset.for_update(:update_admin_status, %{disabled: true})
    |> Ash.update(actor: SystemActor.new())
    |> case do
      {:ok, _} ->
        :ok

      {:error, error} ->
        Logger.error("Guest logins: disabling #{user.id} failed: #{inspect(error)}")
        {:error, "The login was taken away, but its user could not be disabled."}
    end
  end

  defp enable(user) do
    user
    |> Ash.Changeset.for_update(:update_admin_status, %{disabled: false})
    |> Ash.update(actor: SystemActor.new())
    |> logged("enable #{user.id}")
  end

  # The membership that lets the guest into the tenant, with the role
  # `:guest`; one there already (a second acceptance) is kept.
  defp add_guest_membership(login) do
    if Enum.any?(guest_memberships(login.user_id), &(&1.tenant_id == login.tenant_id)) do
      :ok
    else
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

  defp memberships(user_id) do
    UserTenantMembership
    |> Ash.Query.filter(user_id == ^user_id and disabled == false)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, rows} ->
        rows

      {:error, error} ->
        Logger.error(
          "Guest logins: reading the memberships of #{user_id} failed: #{inspect(error)}"
        )

        []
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
