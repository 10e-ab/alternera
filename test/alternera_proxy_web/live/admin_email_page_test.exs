defmodule AlterneraProxyWeb.AdminEmailPageTest do
  @moduledoc """
  Admin → Email (`AlterneraProxyWeb.Admin.EmailPage`): the outbound email
  settings over `AlterneraProxy.SystemSettings`, edited in place with a save
  bar.

  `async: false` because the save tests write the real singleton
  `installation_settings` row through `SystemSettings.put_email/1` (the
  sandbox rolls it back, but a row lock held by one async test would
  serialize every other test that reads it). The tests that only look at the
  page use the process-scoped `put_test_override/2` instead, which
  `SystemSettings.email/0` prefers over the row.
  """

  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.SystemSettings
  alias AlterneraProxy.Test.StubEmailDeliverer
  alias AlterneraProxy.Test.StubOAuthTokenRequester

  @system_path "/admin?admin_tab=email"
  @form "#system-email-form"
  @smtp_fields "#system-email-smtp-fields"
  @tab_button "#admin-nav-email"

  setup %{conn: conn} do
    unique_id = System.unique_integer([:positive])

    super_admin =
      create_user(%{
        email: "admin-system-#{unique_id}@test.com",
        name: "Admin System #{unique_id}",
        is_super_admin: true
      })

    {:ok, conn: log_in_user(conn, super_admin), super_admin: super_admin}
  end

  @oauth "oauth2_client_credentials"

  defp choose_auth(view, auth) do
    view |> form(@form, email: %{auth: auth}) |> render_change()
    view
  end

  defp oauth_override(overrides \\ %{}) do
    Map.merge(
      %{
        enabled: true,
        relay: "smtp.example.com",
        sender_name: "Acme Proxy",
        sender_address: "proxy@example.com",
        username: "proxy@example.com",
        auth: :oauth2_client_credentials,
        oauth_token_url: "https://login.example.com/oauth2/token",
        oauth_client_id: "client-id-1",
        oauth_scope: "https://mail.example.com/.default",
        oauth_client_secret: "override-client-s3cret",
        oauth_client_secret_set?: true
      },
      overrides
    )
  end

  defp open_system_tab(conn) do
    {:ok, view, _html} = live(conn, @system_path)
    assert has_element?(view, "#system-email-card")
    view
  end

  describe "the licensing gate" do
    test "without multi_user the page is absent and ?admin_tab=email falls back to Tenants",
         %{conn: conn} do
      # The assistant's gate also offers the tab (C6, D5), so it is off here.
      Licensing.put_test_override(:features, %{
        super_admin_bypass: true,
        multi_user: false,
        assistant: false
      })

      {:ok, view, _html} =
        conn |> live(@system_path) |> follow_redirect(conn, "/admin?admin_tab=tenants")

      refute has_element?(view, @tab_button)
      refute has_element?(view, "#system-email-card")
      assert has_element?(view, "#admin-tenants-table")
    end

    test "with multi_user the tab is offered and carries its help link", %{conn: conn} do
      Licensing.put_test_override(:features, %{super_admin_bypass: true, multi_user: true})

      view = open_system_tab(conn)

      assert has_element?(view, @tab_button)
      assert has_element?(view, "#system-email-card [data-help-topic='admin_email']")
    end
  end

  describe "the form" do
    test "the SMTP fields appear as soon as Email enabled is ticked", %{conn: conn} do
      SystemSettings.put_test_override(:email, %{enabled: false})

      view = open_system_tab(conn)

      assert has_element?(view, "#system-email-state[data-state='disabled']")
      refute has_element?(view, @smtp_fields)
      refute has_element?(view, "#system-email-send-test")

      view |> form(@form, email: %{enabled: "true"}) |> render_change()

      assert has_element?(view, @smtp_fields)
      assert has_element?(view, "#system-email-relay")
      assert has_element?(view, "#system-email-port[type='text'][inputmode='numeric']")
      assert has_element?(view, "#system-email-password[type='password']")
      assert has_element?(view, "#system-email-tls option[value='if_available']")
      assert has_element?(view, "#system-email-ssl")
      assert has_element?(view, "#system-email-sender-address")

      # Unsaved: the card still reports the SAVED state, and there is nothing to test.
      assert has_element?(view, "#system-email-state[data-state='disabled']")
      refute has_element?(view, "#system-email-send-test")

      view |> form(@form, email: %{enabled: "false"}) |> render_change()
      refute has_element?(view, @smtp_fields)
    end

    test "a stored password is hinted at, never rendered", %{conn: conn} do
      SystemSettings.put_test_override(:email, %{
        enabled: true,
        relay: "smtp.example.com",
        sender_address: "proxy@example.com",
        username: "mailer",
        password: "override-s3cret",
        password_set?: true
      })

      view = open_system_tab(conn)

      assert has_element?(view, "#system-email-password-stored")
      assert has_element?(view, "#system-email-clear-password")
      assert has_element?(view, "#system-email-password[value='']")
      assert has_element?(view, "#system-email-password[autocomplete='new-password']")
      refute render(view) =~ "override-s3cret"
    end

    test "without a stored password there is no hint and no remove checkbox", %{conn: conn} do
      SystemSettings.put_test_override(:email, %{
        enabled: true,
        relay: "smtp.example.com",
        sender_address: "proxy@example.com"
      })

      view = open_system_tab(conn)

      refute has_element?(view, "#system-email-password-stored")
      refute has_element?(view, "#system-email-clear-password")
    end
  end

  describe "saving (writes the singleton row)" do
    test "round-trips every field and never echoes the password", %{conn: conn} do
      view = open_system_tab(conn)

      html =
        view
        |> form(@form,
          email: %{
            enabled: "true",
            relay: "smtp.example.com",
            port: "2525",
            username: "mailer",
            password: "typed-s3cret-pw",
            tls: "if_available",
            ssl: "true",
            sender_name: "Acme Proxy",
            sender_address: "proxy@example.com"
          }
        )
        |> render_submit()

      refute html =~ "typed-s3cret-pw"
      refute render(view) =~ "typed-s3cret-pw"

      assert %{
               enabled: true,
               relay: "smtp.example.com",
               port: 2525,
               username: "mailer",
               password: "typed-s3cret-pw",
               password_set?: true,
               tls: :if_available,
               ssl: true,
               sender_name: "Acme Proxy",
               sender_address: "proxy@example.com"
             } = SystemSettings.email()

      # The card re-reads what it saved.
      assert has_element?(view, "#system-email-state[data-state='enabled']")
      assert has_element?(view, "#system-email-relay[value='smtp.example.com']")
      assert has_element?(view, "#system-email-port[value='2525']")
      assert has_element?(view, "#system-email-password-stored")
      assert has_element?(view, "#system-email-send-test:not([disabled])")

      # A blank password keeps the stored one …
      view |> form(@form, email: %{relay: "smtp2.example.com", password: ""}) |> render_submit()
      assert %{relay: "smtp2.example.com", password: "typed-s3cret-pw"} = SystemSettings.email()

      # … and only the checkbox removes it.
      view |> form(@form, email: %{clear_password: "true"}) |> render_submit()
      assert %{password: nil, password_set?: false} = SystemSettings.email()
      refute has_element?(view, "#system-email-password-stored")
    end

    test "unticking Email enabled keeps the relay settings", %{conn: conn} do
      {:ok, _} =
        SystemSettings.put_email(%{
          enabled: true,
          relay: "smtp.example.com",
          port: 2525,
          sender_address: "proxy@example.com"
        })

      view = open_system_tab(conn)

      # The relay inputs leave the DOM with the tick, so the submit carries
      # only `enabled` — the component must still send the rest.
      view |> form(@form, email: %{enabled: "false"}) |> render_change()
      view |> form(@form) |> render_submit()

      assert %{
               enabled: false,
               relay: "smtp.example.com",
               port: 2525,
               sender_address: "proxy@example.com"
             } = SystemSettings.email()

      assert has_element?(view, "#system-email-state[data-state='disabled']")
    end

    test "unticking Email enabled also unticks a ticked Remove stored secret box",
         %{conn: conn} do
      {:ok, _} =
        SystemSettings.put_email(%{
          enabled: true,
          relay: "smtp.example.com",
          sender_address: "proxy@example.com",
          username: "mailer",
          password: "stored-smtp-pw",
          oauth_client_secret: "stored-client-s3cret"
        })

      view = open_system_tab(conn)

      # Tick "Remove stored password", then pause mail without saving in
      # between: the whole SMTP fieldset (the checkbox with it) leaves the
      # DOM, so the submit cannot untick it — the component must.
      view |> form(@form, email: %{clear_password: "true"}) |> render_change()
      view |> form(@form, email: %{enabled: "false"}) |> render_change()
      view |> form(@form) |> render_submit()

      assert %{
               enabled: false,
               password: "stored-smtp-pw",
               password_set?: true,
               oauth_client_secret: "stored-client-s3cret",
               oauth_client_secret_set?: true
             } = SystemSettings.email()
    end

    test "a validation error is shown on its field and nothing is stored", %{conn: conn} do
      view = open_system_tab(conn)

      view
      |> form(@form,
        email: %{enabled: "true", relay: "", sender_address: "proxy@example.com"}
      )
      |> render_submit()

      assert has_element?(view, "#{@form} p", "is required when email is enabled")
      assert has_element?(view, "#system-email-relay.alternera-input-error")
      refute has_element?(view, "#system-email-sender-address.alternera-input-error")

      view
      |> form(@form,
        email: %{enabled: "true", relay: "smtp.example.com", sender_address: "no-at-sign"}
      )
      |> render_submit()

      assert has_element?(view, "#{@form} p", "must contain @")
      assert has_element?(view, "#system-email-sender-address.alternera-input-error")

      # No row was written: the facade still reports the test-env default.
      assert SystemSettings.email().relay == nil
    end

    test "a port that is not a number is rejected on the port field", %{conn: conn} do
      view = open_system_tab(conn)

      view
      |> form(@form,
        email: %{
          enabled: "true",
          relay: "smtp.example.com",
          port: "70000",
          sender_address: "proxy@example.com"
        }
      )
      |> render_submit()

      assert has_element?(view, "#system-email-port.alternera-input-error")
      assert SystemSettings.email().relay == nil
    end
  end

  describe "send test email" do
    setup do
      SystemSettings.put_test_override(:email, %{
        enabled: true,
        relay: "smtp.example.com",
        sender_name: "Acme Proxy",
        sender_address: "proxy@example.com"
      })

      :ok
    end

    test "mails the signed-in super admin using the saved settings",
         %{conn: conn, super_admin: super_admin} do
      view = open_system_tab(conn)

      view |> element("#system-email-send-test") |> render_click()
      # start_async: wait for the task's result to be handled
      html = render_async(view)

      assert html =~ "Send test email"
      refute has_element?(view, "#system-email-send-test[disabled]")

      address = to_string(super_admin.email)

      # By subject: the mailbox also holds the confirmation mail create_user/1 sent.
      assert_received {:email, %Swoosh.Email{subject: "Alternera Proxy test email"} = email}
      assert email.to == [{"", address}]
      assert email.from == {"Acme Proxy", "proxy@example.com"}

      assert_push_event(view, "notification", %{type: "success", message: message})
      assert message == "Test email sent to #{address}"
    end

    test "is disabled while the form has unsaved changes", %{conn: conn} do
      view = open_system_tab(conn)
      assert has_element?(view, "#system-email-send-test:not([disabled])")

      view |> form(@form, email: %{relay: "other.example.com"}) |> render_change()

      assert has_element?(view, "#system-email-send-test[disabled]")
      assert has_element?(view, "#system-email-test-note", "Save first")

      # Back to the saved values: testable again.
      view |> form(@form, email: %{relay: "smtp.example.com"}) |> render_change()
      assert has_element?(view, "#system-email-send-test:not([disabled])")
    end
  end

  describe "authentication method" do
    test "switching the method swaps the field groups", %{conn: conn} do
      SystemSettings.put_test_override(:email, %{
        enabled: true,
        relay: "smtp.example.com",
        sender_address: "proxy@example.com",
        password_set?: true
      })

      view = open_system_tab(conn)

      assert has_element?(view, "#system-email-auth option[value='password'][selected]")
      assert has_element?(view, "#system-email-password")
      assert has_element?(view, "#system-email-clear-password")
      refute has_element?(view, "#system-email-oauth-fields")
      refute has_element?(view, "#system-email-m365-preset")
      assert has_element?(view, "label[for='system-email-username']", "Username")
      refute has_element?(view, "label[for='system-email-username']", "mailbox")

      choose_auth(view, @oauth)

      refute has_element?(view, "#system-email-password")
      refute has_element?(view, "#system-email-clear-password")
      assert has_element?(view, "#system-email-oauth-token-url")
      assert has_element?(view, "#system-email-oauth-client-id")
      assert has_element?(view, "#system-email-oauth-scope")
      assert has_element?(view, "#system-email-oauth-client-secret[type='password'][value='']")
      assert has_element?(view, "#system-email-m365-preset")
      assert has_element?(view, "label[for='system-email-username']", "mailbox to send as")
      # Nothing stored and nothing typed: a gentle warning, not an error.
      assert has_element?(view, "#system-email-oauth-secret-missing")
      refute has_element?(view, "#system-email-oauth-secret-stored")

      view |> form(@form, email: %{oauth_client_secret: "typing"}) |> render_change()
      refute has_element?(view, "#system-email-oauth-secret-missing")
      refute render(view) =~ "typing"

      choose_auth(view, "password")
      assert has_element?(view, "#system-email-password")
      refute has_element?(view, "#system-email-oauth-fields")
    end

    test "a stored client secret is hinted at, never rendered", %{conn: conn} do
      SystemSettings.put_test_override(:email, oauth_override())

      view = open_system_tab(conn)

      assert has_element?(view, "#system-email-auth option[value='#{@oauth}'][selected]")
      assert has_element?(view, "#system-email-oauth-secret-stored")
      assert has_element?(view, "#system-email-clear-oauth-secret")
      refute has_element?(view, "#system-email-oauth-secret-missing")
      assert has_element?(view, "#system-email-oauth-client-secret[autocomplete='new-password']")
      refute render(view) =~ "override-client-s3cret"

      # Ticking the remove box brings the warning back before anything is saved.
      view |> form(@form, email: %{clear_oauth_client_secret: "true"}) |> render_change()
      assert has_element?(view, "#system-email-oauth-secret-missing")
    end

    test "an OAuth2 save round-trips and never echoes the secret", %{conn: conn} do
      view = open_system_tab(conn)
      choose_auth(view, @oauth)

      html =
        view
        |> form(@form,
          email: %{
            enabled: "true",
            relay: "smtp.example.com",
            username: "proxy@example.com",
            sender_address: "proxy@example.com",
            oauth_token_url: "https://login.example.com/oauth2/token",
            oauth_client_id: "client-id-1",
            oauth_scope: "https://mail.example.com/.default",
            oauth_client_secret: "typed-client-s3cret"
          }
        )
        |> render_submit()

      refute html =~ "typed-client-s3cret"
      refute render(view) =~ "typed-client-s3cret"

      assert %{
               enabled: true,
               auth: :oauth2_client_credentials,
               username: "proxy@example.com",
               oauth_token_url: "https://login.example.com/oauth2/token",
               oauth_client_id: "client-id-1",
               oauth_scope: "https://mail.example.com/.default",
               oauth_client_secret: "typed-client-s3cret",
               oauth_client_secret_set?: true
             } = SystemSettings.email()

      assert has_element?(view, "#system-email-auth option[value='#{@oauth}'][selected]")

      assert has_element?(
               view,
               "#system-email-oauth-token-url[value='https://login.example.com/oauth2/token']"
             )

      assert has_element?(view, "#system-email-oauth-secret-stored")
      refute has_element?(view, "#system-email-oauth-secret-missing")

      # A blank secret keeps the stored one; only the checkbox removes it.
      view |> form(@form, email: %{oauth_client_id: "client-id-2"}) |> render_submit()

      assert %{oauth_client_id: "client-id-2", oauth_client_secret: "typed-client-s3cret"} =
               SystemSettings.email()

      view |> form(@form, email: %{clear_oauth_client_secret: "true"}) |> render_submit()
      assert %{oauth_client_secret: nil, oauth_client_secret_set?: false} = SystemSettings.email()
      assert has_element?(view, "#system-email-oauth-secret-missing")
    end

    test "switching the method and saving keeps what the other method stored", %{conn: conn} do
      {:ok, _} =
        SystemSettings.put_email(%{
          enabled: true,
          relay: "smtp.example.com",
          sender_address: "proxy@example.com",
          username: "proxy@example.com",
          password: "stored-smtp-pw",
          auth: :oauth2_client_credentials,
          oauth_token_url: "https://login.example.com/oauth2/token",
          oauth_client_id: "client-id-1",
          oauth_scope: "https://mail.example.com/.default",
          oauth_client_secret: "stored-client-s3cret"
        })

      view = open_system_tab(conn)

      # OAuth2 → password: the OAuth2 inputs leave the DOM, their values must not.
      choose_auth(view, "password")
      view |> form(@form) |> render_submit()

      assert %{
               auth: :password,
               password: "stored-smtp-pw",
               oauth_token_url: "https://login.example.com/oauth2/token",
               oauth_client_id: "client-id-1",
               oauth_scope: "https://mail.example.com/.default",
               oauth_client_secret: "stored-client-s3cret"
             } = SystemSettings.email()

      # A remove box ticked and then hidden by a method switch must not act.
      view |> form(@form, email: %{clear_password: "true"}) |> render_change()
      choose_auth(view, @oauth)
      view |> form(@form) |> render_submit()

      assert %{
               auth: :oauth2_client_credentials,
               password: "stored-smtp-pw",
               oauth_client_secret: "stored-client-s3cret"
             } = SystemSettings.email()
    end

    test "OAuth2 validation errors land on their own inputs", %{conn: conn} do
      view = open_system_tab(conn)
      choose_auth(view, @oauth)

      base = %{
        enabled: "true",
        relay: "smtp.example.com",
        sender_address: "proxy@example.com",
        username: "proxy@example.com",
        oauth_token_url: "https://login.example.com/oauth2/token",
        oauth_client_id: "client-id-1",
        oauth_scope: "https://mail.example.com/.default"
      }

      for {field, bad, input} <- [
            {:oauth_token_url, "http://login.example.com/token", "#system-email-oauth-token-url"},
            {:oauth_token_url, "", "#system-email-oauth-token-url"},
            {:oauth_client_id, "", "#system-email-oauth-client-id"},
            {:oauth_scope, "", "#system-email-oauth-scope"},
            {:username, "", "#system-email-username"}
          ] do
        view |> form(@form, email: Map.put(base, field, bad)) |> render_submit()

        assert has_element?(view, "#{input}.alternera-input-error"),
               "expected #{inspect(field)} = #{inspect(bad)} to mark #{input}"

        for other <- [
              "#system-email-oauth-token-url",
              "#system-email-oauth-client-id",
              "#system-email-oauth-scope",
              "#system-email-username"
            ],
            other != input do
          refute has_element?(view, "#{other}.alternera-input-error")
        end
      end

      # Nothing was stored, and a missing client secret is not a save-time error.
      assert SystemSettings.email().oauth_token_url == nil
      view |> form(@form, email: base) |> render_submit()

      assert %{auth: :oauth2_client_credentials, oauth_client_secret_set?: false} =
               SystemSettings.email()
    end
  end

  describe "Microsoft 365 preset" do
    setup do
      SystemSettings.put_test_override(:email, %{
        enabled: true,
        relay: "mail.example.com",
        port: 465,
        tls: :never,
        ssl: true,
        sender_address: "proxy@example.com"
      })

      :ok
    end

    test "fills the form from the tenant id and stores nothing", %{conn: conn} do
      view = open_system_tab(conn)
      choose_auth(view, @oauth)

      tenant_id = "11111111-2222-3333-4444-555555555555"
      view |> form(@form, email: %{m365_tenant_id: " #{tenant_id} "}) |> render_change()
      view |> element("#system-email-m365-apply") |> render_click()

      url = "https://login.microsoftonline.com/#{tenant_id}/oauth2/v2.0/token"
      assert has_element?(view, "#system-email-oauth-token-url[value='#{url}']")

      assert has_element?(
               view,
               "#system-email-oauth-scope[value='https://outlook.office365.com/.default']"
             )

      assert has_element?(view, "#system-email-relay[value='smtp.office365.com']")
      assert has_element?(view, "#system-email-port[value='587']")
      assert has_element?(view, "#system-email-tls option[value='always'][selected]")
      refute has_element?(view, "#system-email-ssl[checked]")
      # Username was blank: it takes the sender address.
      assert has_element?(view, "#system-email-username[value='proxy@example.com']")

      # Only the form changed.
      assert has_element?(view, "#system-email-send-test[disabled]")
      assert SystemSettings.email().relay == "mail.example.com"
    end

    test "keeps a username that is already filled in", %{conn: conn} do
      view = open_system_tab(conn)
      choose_auth(view, @oauth)

      view
      |> form(@form, email: %{m365_tenant_id: "acme.example.com", username: "other@example.com"})
      |> render_change()

      view |> element("#system-email-m365-apply") |> render_click()

      assert has_element?(view, "#system-email-username[value='other@example.com']")

      assert has_element?(
               view,
               "#system-email-oauth-token-url[value='https://login.microsoftonline.com/acme.example.com/oauth2/v2.0/token']"
             )
    end

    test "refuses a tenant id it cannot splice into a URL", %{conn: conn} do
      view = open_system_tab(conn)
      choose_auth(view, @oauth)

      for bad <- ["", "   ", "abc/../def", "has space", "id?x=1", "id#frag"] do
        view |> form(@form, email: %{m365_tenant_id: bad}) |> render_change()
        view |> element("#system-email-m365-apply") |> render_click()

        assert has_element?(view, "#system-email-m365-tenant-id.alternera-input-error"),
               "expected #{inspect(bad)} to be refused"

        assert has_element?(view, "#system-email-oauth-token-url[value='']")
        assert has_element?(view, "#system-email-relay[value='mail.example.com']")
      end
    end
  end

  describe "send test email with OAuth2" do
    setup do
      StubOAuthTokenRequester.install()
      :ok
    end

    defp send_test_and_wait(view) do
      view |> element("#system-email-send-test") |> render_click()
      render_async(view)
      assert_push_event(view, "notification", %{type: type, message: message})
      {type, message}
    end

    test "a missing client secret is named, and no token is requested", %{conn: conn} do
      SystemSettings.put_test_override(
        :email,
        oauth_override(%{oauth_client_secret: nil, oauth_client_secret_set?: false})
      )

      test_pid = self()

      StubOAuthTokenRequester.stub(fn _url, _params ->
        send(test_pid, :token_call)
        StubOAuthTokenRequester.json(%{"access_token" => "unexpected", "expires_in" => 300})
      end)

      {type, message} = conn |> open_system_tab() |> send_test_and_wait()

      assert type == "error"
      assert message =~ "no OAuth2 client secret is stored"
      refute_received :token_call
    end

    test "a token failure is told apart from an SMTP failure", %{conn: conn} do
      SystemSettings.put_test_override(:email, oauth_override())

      StubOAuthTokenRequester.stub(fn _url, _params ->
        StubOAuthTokenRequester.json(401, %{
          "error" => "invalid_client",
          "error_description" => "bad secret override-client-s3cret"
        })
      end)

      {type, message} = conn |> open_system_tab() |> send_test_and_wait()

      assert type == "error"
      assert message =~ "Could not get an access token"
      assert message =~ "HTTP 401"
      refute message =~ "override-client-s3cret"
    end

    test "an SMTP sign-in refusal points at the provider-side permissions", %{conn: conn} do
      StubEmailDeliverer.install()
      SystemSettings.put_test_override(:email, oauth_override())

      StubOAuthTokenRequester.stub(fn _url, _params ->
        StubOAuthTokenRequester.json(%{"access_token" => "the-access-token", "expires_in" => 300})
      end)

      StubEmailDeliverer.stub(fn _email, _config ->
        {:error, {:no_more_hosts, {:permanent_failure, "smtp.example.com", :auth_failed}}}
      end)

      {type, message} = conn |> open_system_tab() |> send_test_and_wait()

      assert type == "error"
      assert message =~ "Test email failed"
      assert message =~ "refused the sign-in"
      assert message =~ "provider"
      refute message =~ "the-access-token"
    end
  end
end
