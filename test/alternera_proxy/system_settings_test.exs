defmodule AlterneraProxy.SystemSettingsTest do
  @moduledoc """
  Covers `AlterneraProxy.SystemSettings`, the facade in front of the
  `installation_settings` singleton row's email columns: the DB round trip,
  the "keep the stored password on blank" / "clear it" argument semantics,
  that the password is Vault-encrypted at rest, that the licence key and
  email settings never clobber each other on an upsert, the enabled-requires-
  relay/sender validation, the `:multi_user` licensing gate, and the
  fail-closed behaviour on a corrupt stored password.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Accounts.InstallationSettings
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Licensing.Store, as: LicensingStore
  alias AlterneraProxy.SystemActor
  alias AlterneraProxy.SystemSettings
  alias Ash.Resource.Info

  setup do
    SystemSettings.delete_test_override(:email)
    :ok
  end

  describe "attribute defaults (no row)" do
    test "email_enabled defaults to false" do
      assert Info.attribute(InstallationSettings, :email_enabled).default == false
    end

    test "smtp_port defaults to 587" do
      assert Info.attribute(InstallationSettings, :smtp_port).default == 587
    end

    test "smtp_tls defaults to :always" do
      assert Info.attribute(InstallationSettings, :smtp_tls).default == :always
    end

    test "smtp_ssl defaults to false" do
      assert Info.attribute(InstallationSettings, :smtp_ssl).default == false
    end

    test "email_sender_name defaults to \"Alternera Proxy\"" do
      assert Info.attribute(InstallationSettings, :email_sender_name).default ==
               "Alternera Proxy"
    end

    test "smtp_relay, smtp_username, email_sender_address have no default (nil)" do
      for attr <- [:smtp_relay, :smtp_username, :email_sender_address] do
        assert Info.attribute(InstallationSettings, attr).default == nil
      end
    end
  end

  describe "put_email/1 and email/0 round trip" do
    test "stores and reads back every field" do
      assert {:ok, settings} =
               SystemSettings.put_email(%{
                 enabled: true,
                 relay: "smtp.example.com",
                 port: 2525,
                 username: "bot",
                 password: "s3cr3t-pw",
                 tls: :if_available,
                 ssl: true,
                 sender_name: "Test Sender",
                 sender_address: "test@example.com"
               })

      assert settings == %{
               enabled: true,
               relay: "smtp.example.com",
               port: 2525,
               username: "bot",
               password: "s3cr3t-pw",
               password_set?: true,
               tls: :if_available,
               ssl: true,
               sender_name: "Test Sender",
               sender_address: "test@example.com",
               auth: :password,
               oauth_token_url: nil,
               oauth_client_id: nil,
               oauth_scope: nil,
               oauth_client_secret: nil,
               oauth_client_secret_set?: false
             }

      assert SystemSettings.email() == settings
    end

    test "email_enabled?/0 tracks the stored enabled flag (multi_user is on by default in test)" do
      {:ok, _} = SystemSettings.put_email(%{enabled: false})
      refute SystemSettings.email_enabled?()

      {:ok, _} =
        SystemSettings.put_email(%{
          enabled: true,
          relay: "smtp.example.com",
          sender_address: "a@b.com"
        })

      assert SystemSettings.email_enabled?()
    end

    test "a partial call (e.g. only sender_address) resolves the rest to attribute defaults" do
      assert {:ok, settings} = SystemSettings.put_email(%{sender_address: "solo@example.com"})

      assert settings.sender_address == "solo@example.com"
      assert settings.enabled == false
      assert settings.port == 587
      assert settings.tls == :always
      assert settings.ssl == false
      assert settings.sender_name == "Alternera Proxy"
    end
  end

  describe "password keep / clear" do
    setup do
      {:ok, _} =
        SystemSettings.put_email(%{
          enabled: true,
          relay: "smtp.example.com",
          sender_address: "a@b.com",
          password: "first-password"
        })

      :ok
    end

    test "a blank password on a later call keeps the previously stored one" do
      assert {:ok, settings} =
               SystemSettings.put_email(%{
                 enabled: true,
                 relay: "smtp.example.com",
                 sender_address: "a@b.com",
                 password: ""
               })

      assert settings.password == "first-password"
      assert settings.password_set?
    end

    test "an omitted password on a later call keeps the previously stored one" do
      assert {:ok, settings} =
               SystemSettings.put_email(%{
                 enabled: true,
                 relay: "smtp.example.com",
                 sender_address: "a@b.com"
               })

      assert settings.password == "first-password"
      assert settings.password_set?
    end

    test "clear_password removes the stored password regardless of password" do
      assert {:ok, settings} =
               SystemSettings.put_email(%{
                 enabled: true,
                 relay: "smtp.example.com",
                 sender_address: "a@b.com",
                 password: "ignored-because-clearing",
                 clear_password: true
               })

      refute settings.password
      refute settings.password_set?
    end

    test "a new non-blank password replaces the stored one" do
      assert {:ok, settings} =
               SystemSettings.put_email(%{
                 enabled: true,
                 relay: "smtp.example.com",
                 sender_address: "a@b.com",
                 password: "second-password"
               })

      assert settings.password == "second-password"
    end
  end

  describe "the password is encrypted at rest" do
    test "the raw column is not the plaintext password" do
      {:ok, _} =
        SystemSettings.put_email(%{
          enabled: true,
          relay: "smtp.example.com",
          sender_address: "a@b.com",
          password: "at-rest-plaintext"
        })

      assert {:ok, [row]} =
               Ash.read(InstallationSettings, actor: SystemActor.new(), authorize?: false)

      assert is_binary(row.smtp_password_encrypted)
      refute row.smtp_password_encrypted == "at-rest-plaintext"
      refute String.contains?(row.smtp_password_encrypted, "at-rest-plaintext")
    end
  end

  describe "OAuth2 client secret keep / clear" do
    setup do
      {:ok, _} =
        SystemSettings.put_email(%{
          enabled: true,
          relay: "smtp.example.com",
          sender_address: "a@b.com",
          username: "mailbox@example.com",
          auth: :oauth2_client_credentials,
          oauth_token_url: "https://login.example.com/oauth2/token",
          oauth_client_id: "client-id-1",
          oauth_scope: "https://outlook.office365.com/.default",
          oauth_client_secret: "first-secret"
        })

      :ok
    end

    test "round trip reads back every OAuth2 field" do
      settings = SystemSettings.email()

      assert settings.auth == :oauth2_client_credentials
      assert settings.oauth_token_url == "https://login.example.com/oauth2/token"
      assert settings.oauth_client_id == "client-id-1"
      assert settings.oauth_scope == "https://outlook.office365.com/.default"
      assert settings.oauth_client_secret == "first-secret"
      assert settings.oauth_client_secret_set?
    end

    test "a blank oauth_client_secret on a later call keeps the previously stored one" do
      assert {:ok, settings} =
               SystemSettings.put_email(%{
                 enabled: true,
                 relay: "smtp.example.com",
                 sender_address: "a@b.com",
                 username: "mailbox@example.com",
                 auth: :oauth2_client_credentials,
                 oauth_token_url: "https://login.example.com/oauth2/token",
                 oauth_client_id: "client-id-1",
                 oauth_scope: "https://outlook.office365.com/.default",
                 oauth_client_secret: ""
               })

      assert settings.oauth_client_secret == "first-secret"
      assert settings.oauth_client_secret_set?
    end

    test "clear_oauth_client_secret removes the stored secret regardless of oauth_client_secret" do
      assert {:ok, settings} =
               SystemSettings.put_email(%{
                 enabled: true,
                 relay: "smtp.example.com",
                 sender_address: "a@b.com",
                 username: "mailbox@example.com",
                 auth: :oauth2_client_credentials,
                 oauth_token_url: "https://login.example.com/oauth2/token",
                 oauth_client_id: "client-id-1",
                 oauth_scope: "https://outlook.office365.com/.default",
                 oauth_client_secret: "ignored-because-clearing",
                 clear_oauth_client_secret: true
               })

      refute settings.oauth_client_secret
      refute settings.oauth_client_secret_set?
    end

    test "a new non-blank secret replaces the stored one" do
      assert {:ok, settings} =
               SystemSettings.put_email(%{
                 enabled: true,
                 relay: "smtp.example.com",
                 sender_address: "a@b.com",
                 username: "mailbox@example.com",
                 auth: :oauth2_client_credentials,
                 oauth_token_url: "https://login.example.com/oauth2/token",
                 oauth_client_id: "client-id-1",
                 oauth_scope: "https://outlook.office365.com/.default",
                 oauth_client_secret: "second-secret"
               })

      assert settings.oauth_client_secret == "second-secret"
    end

    test "the SMTP password and the OAuth2 client secret are independent" do
      {:ok, _} =
        SystemSettings.put_email(%{
          enabled: true,
          relay: "smtp.example.com",
          sender_address: "a@b.com",
          username: "mailbox@example.com",
          auth: :password,
          password: "an-smtp-password"
        })

      settings = SystemSettings.email()
      assert settings.password == "an-smtp-password"
      # Switching auth back to :password never touched the stored OAuth2
      # secret from the setup block, and vice versa.
      assert settings.oauth_client_secret == "first-secret"
    end
  end

  describe "the OAuth2 client secret is encrypted at rest" do
    test "the raw column is not the plaintext secret" do
      {:ok, _} =
        SystemSettings.put_email(%{
          enabled: true,
          relay: "smtp.example.com",
          sender_address: "a@b.com",
          username: "mailbox@example.com",
          auth: :oauth2_client_credentials,
          oauth_token_url: "https://login.example.com/oauth2/token",
          oauth_client_id: "client-id-1",
          oauth_scope: "scope",
          oauth_client_secret: "at-rest-oauth-secret"
        })

      assert {:ok, [row]} =
               Ash.read(InstallationSettings, actor: SystemActor.new(), authorize?: false)

      assert is_binary(row.oauth_client_secret_encrypted)
      refute row.oauth_client_secret_encrypted == "at-rest-oauth-secret"
      refute String.contains?(row.oauth_client_secret_encrypted, "at-rest-oauth-secret")
    end
  end

  describe "auth casting" do
    test "a string auth value is cast to the matching atom" do
      assert {:ok, settings} =
               SystemSettings.put_email(%{
                 enabled: false,
                 auth: "oauth2_client_credentials"
               })

      assert settings.auth == :oauth2_client_credentials

      assert {:ok, settings} = SystemSettings.put_email(%{enabled: false, auth: "password"})
      assert settings.auth == :password
    end

    test "an unknown auth value is refused with :invalid_auth and writes nothing" do
      {:ok, before_rows} =
        Ash.read(InstallationSettings, actor: SystemActor.new(), authorize?: false)

      assert {:error, :invalid_auth} =
               SystemSettings.put_email(%{enabled: false, auth: "carrier_pigeon"})

      assert {:ok, after_rows} =
               Ash.read(InstallationSettings, actor: SystemActor.new(), authorize?: false)

      assert before_rows == after_rows
    end

    test "omitting auth entirely keeps/defaults to :password" do
      assert {:ok, settings} = SystemSettings.put_email(%{enabled: false})
      assert settings.auth == :password
    end
  end

  describe "validation: OAuth2 SMTP auth requirements" do
    @valid_oauth_extras %{
      username: "mailbox@example.com",
      auth: :oauth2_client_credentials,
      oauth_token_url: "https://login.example.com/oauth2/token",
      oauth_client_id: "client-id-1",
      oauth_scope: "scope"
    }

    test "not enforced while email is disabled" do
      assert {:ok, settings} =
               SystemSettings.put_email(
                 Map.merge(%{enabled: false}, %{auth: :oauth2_client_credentials})
               )

      refute settings.enabled
    end

    test "not enforced while smtp_auth is :password" do
      assert {:ok, _settings} =
               SystemSettings.put_email(%{
                 enabled: true,
                 relay: "smtp.example.com",
                 sender_address: "a@b.com",
                 auth: :password
               })
    end

    test "missing oauth_token_url is refused" do
      params =
        %{enabled: true, relay: "smtp.example.com", sender_address: "a@b.com"}
        |> Map.merge(@valid_oauth_extras)
        |> Map.delete(:oauth_token_url)

      assert {:error, %Ash.Error.Invalid{} = error} = SystemSettings.put_email(params)
      assert Exception.message(error) =~ "oauth_token_url"
    end

    test "a non-https oauth_token_url is refused" do
      params =
        %{enabled: true, relay: "smtp.example.com", sender_address: "a@b.com"}
        |> Map.merge(@valid_oauth_extras)
        |> Map.put(:oauth_token_url, "http://login.example.com/oauth2/token")

      assert {:error, %Ash.Error.Invalid{} = error} = SystemSettings.put_email(params)
      assert Exception.message(error) =~ "https"
    end

    test "an oauth_token_url with no host is refused" do
      params =
        %{enabled: true, relay: "smtp.example.com", sender_address: "a@b.com"}
        |> Map.merge(@valid_oauth_extras)
        |> Map.put(:oauth_token_url, "https:///token")

      assert {:error, %Ash.Error.Invalid{}} = SystemSettings.put_email(params)
    end

    test "an oauth_token_url with embedded whitespace is refused" do
      params =
        %{enabled: true, relay: "smtp.example.com", sender_address: "a@b.com"}
        |> Map.merge(@valid_oauth_extras)
        |> Map.put(:oauth_token_url, "https://login.example.com/oauth2/ token")

      assert {:error, %Ash.Error.Invalid{}} = SystemSettings.put_email(params)
    end

    test "missing oauth_client_id is refused" do
      params =
        %{enabled: true, relay: "smtp.example.com", sender_address: "a@b.com"}
        |> Map.merge(@valid_oauth_extras)
        |> Map.delete(:oauth_client_id)

      assert {:error, %Ash.Error.Invalid{} = error} = SystemSettings.put_email(params)
      assert Exception.message(error) =~ "oauth_client_id"
    end

    test "missing oauth_scope is refused" do
      params =
        %{enabled: true, relay: "smtp.example.com", sender_address: "a@b.com"}
        |> Map.merge(@valid_oauth_extras)
        |> Map.delete(:oauth_scope)

      assert {:error, %Ash.Error.Invalid{} = error} = SystemSettings.put_email(params)
      assert Exception.message(error) =~ "oauth_scope"
    end

    test "missing smtp_username is refused (XOAUTH2 needs the mailbox address)" do
      params =
        %{enabled: true, relay: "smtp.example.com", sender_address: "a@b.com"}
        |> Map.merge(@valid_oauth_extras)
        |> Map.delete(:username)

      assert {:error, %Ash.Error.Invalid{} = error} = SystemSettings.put_email(params)
      assert Exception.message(error) =~ "smtp_username"
    end

    test "all fields present succeeds, and the client secret is not required at this layer" do
      params =
        Map.merge(
          %{enabled: true, relay: "smtp.example.com", sender_address: "a@b.com"},
          @valid_oauth_extras
        )

      assert {:ok, settings} = SystemSettings.put_email(params)
      assert settings.auth == :oauth2_client_credentials
      refute settings.oauth_client_secret_set?
    end
  end

  describe "the licence key and email settings never clobber each other" do
    test "an email upsert leaves a previously stored licence key untouched" do
      :ok = LicensingStore.put_key("RPL1-untouched-by-email")

      {:ok, _} =
        SystemSettings.put_email(%{
          enabled: true,
          relay: "smtp.example.com",
          sender_address: "a@b.com"
        })

      assert {:ok, "RPL1-untouched-by-email"} = LicensingStore.fetch_key()
    end

    test "a licence-key upsert leaves previously stored email settings untouched" do
      {:ok, _} =
        SystemSettings.put_email(%{
          enabled: true,
          relay: "smtp.example.com",
          sender_address: "a@b.com",
          sender_name: "Keep Me"
        })

      :ok = LicensingStore.put_key("RPL1-after-email")

      settings = SystemSettings.email()
      assert settings.enabled == true
      assert settings.relay == "smtp.example.com"
      assert settings.sender_name == "Keep Me"
    end

    test "only one singleton row exists after writing both" do
      :ok = LicensingStore.put_key("RPL1-x")

      {:ok, _} =
        SystemSettings.put_email(%{
          enabled: true,
          relay: "smtp.example.com",
          sender_address: "a@b.com"
        })

      assert {:ok, rows} =
               Ash.read(InstallationSettings, actor: SystemActor.new(), authorize?: false)

      assert length(rows) == 1
    end
  end

  describe "validation: enabled requires relay and sender_address" do
    test "enabling without a relay is refused" do
      assert {:error, %Ash.Error.Invalid{} = error} =
               SystemSettings.put_email(%{enabled: true, sender_address: "a@b.com"})

      assert Exception.message(error) =~ "smtp_relay"
    end

    test "enabling without a sender_address is refused" do
      assert {:error, %Ash.Error.Invalid{} = error} =
               SystemSettings.put_email(%{enabled: true, relay: "smtp.example.com"})

      assert Exception.message(error) =~ "email_sender_address"
    end

    test "disabled settings do not require a relay or sender_address" do
      assert {:ok, settings} = SystemSettings.put_email(%{enabled: false})
      refute settings.enabled
    end
  end

  describe "validation: address and relay format" do
    test "a sender_address with no @ is refused even while disabled" do
      assert {:error, %Ash.Error.Invalid{} = error} =
               SystemSettings.put_email(%{sender_address: "not-an-email"})

      assert Exception.message(error) =~ "@"
    end

    test "a sender_address with embedded whitespace is refused" do
      assert {:error, %Ash.Error.Invalid{}} =
               SystemSettings.put_email(%{sender_address: "a b@example.com"})
    end

    test "a relay with embedded whitespace is refused" do
      assert {:error, %Ash.Error.Invalid{}} =
               SystemSettings.put_email(%{relay: "smtp example.com"})
    end
  end

  describe ":multi_user licensing gate" do
    setup do
      Licensing.put_test_override(:features, %{multi_user: false})
      on_exit(fn -> Licensing.delete_test_override(:features) end)
      :ok
    end

    test "put_email/1 refuses with :not_licensed and writes nothing" do
      {:ok, before_rows} =
        Ash.read(InstallationSettings, actor: SystemActor.new(), authorize?: false)

      assert {:error, :not_licensed} =
               SystemSettings.put_email(%{
                 enabled: true,
                 relay: "smtp.example.com",
                 sender_address: "a@b.com"
               })

      assert {:ok, after_rows} =
               Ash.read(InstallationSettings, actor: SystemActor.new(), authorize?: false)

      assert before_rows == after_rows
    end

    test "email_enabled?/0 is false even with enabled: true stored via an override" do
      SystemSettings.put_test_override(:email, %{enabled: true, sender_address: "a@b.com"})
      refute SystemSettings.email_enabled?()
    end
  end

  describe "fail-closed: a corrupt stored password" do
    test "email/0 logs and reports the password as unset, without failing the whole read" do
      {:ok, _} =
        SystemSettings.put_email(%{
          enabled: true,
          relay: "smtp.example.com",
          sender_address: "a@b.com",
          password: "will-be-corrupted"
        })

      import Ecto.Query

      {1, _} =
        AlterneraProxy.Repo.update_all(
          from(i in "installation_settings", where: i.id == "installation"),
          set: [smtp_password_encrypted: <<1, 2, 3, 4>>]
        )

      settings = SystemSettings.email()
      refute settings.password
      # Reported as unset, so the System tab warns that sending will fail.
      refute settings.password_set?
      # The row is otherwise intact: fail-closed only nils the password, not
      # the whole settings map.
      assert settings.enabled
      assert settings.relay == "smtp.example.com"
    end
  end

  describe "test override" do
    test "put_test_override/2 replaces email/0's result entirely" do
      SystemSettings.put_test_override(:email, %{enabled: true, relay: "override.example.com"})

      settings = SystemSettings.email()
      assert settings.enabled
      assert settings.relay == "override.example.com"
      # Unspecified keys are merged over the disabled defaults, not left out.
      assert settings.sender_name == "Alternera Proxy"
    end

    test "delete_test_override/1 restores the store-backed value, not the test-default fallback" do
      # A stored row with enabled: false, so this is distinguishable from
      # the "no row" test-default fallback (which reads enabled: true) —
      # see the moduledoc.
      {:ok, _} = SystemSettings.put_email(%{enabled: false})

      SystemSettings.put_test_override(:email, %{enabled: true})
      assert SystemSettings.email().enabled

      SystemSettings.delete_test_override(:email)
      refute SystemSettings.email().enabled
    end

    test "with no override and no stored row, email/0 falls back to the test-env default (enabled)" do
      # Guarantee a pristine "no row" state for this assertion regardless of
      # any leftover row from outside this test's sandboxed transaction —
      # the delete is rolled back with everything else at the end of the
      # test, same trick as change_email_test.exs's direct "users" writes.
      {_count, nil} = AlterneraProxy.Repo.delete_all("installation_settings")

      assert {:ok, []} =
               Ash.read(InstallationSettings, actor: SystemActor.new(), authorize?: false)

      settings = SystemSettings.email()
      assert settings.enabled
      assert settings.sender_address == "noreply@example.com"
    end
  end
end
