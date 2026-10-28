defmodule AlterneraProxy.EmailOAuthTest do
  @moduledoc """
  Covers `AlterneraProxy.Email.deliver/1`'s OAuth2 client-credentials path:
  the fetched token lands in the SMTP config's `:password` with
  `auth: :always`, a missing client secret fails closed with
  `{:error, :oauth_client_secret_missing}` before any HTTP call, a token
  fetch failure surfaces as `{:error, {:oauth_token, reason}}`, and an SMTP
  AUTH failure with a cached token invalidates it and retries exactly once
  with a fresh one.

  `async: false`: both `StubOAuthTokenRequester` and `StubEmailDeliverer`
  install global `Application.put_env/3` seams (see their moduledocs).
  """
  use ExUnit.Case, async: false

  alias AlterneraProxy.Email
  alias AlterneraProxy.SystemSettings
  alias AlterneraProxy.Test.StubEmailDeliverer
  alias AlterneraProxy.Test.StubOAuthTokenRequester

  setup do
    StubEmailDeliverer.install()
    StubOAuthTokenRequester.install()
    SystemSettings.delete_test_override(:email)
    :ok
  end

  describe "no relay configured" do
    test "refuses by name, before the delivery config's TLS setup" do
      SystemSettings.put_test_override(:email, %{
        enabled: true,
        relay: "",
        auth: :password,
        username: "mailer",
        password: "secret",
        sender_name: "Alternera Proxy",
        sender_address: "noreply@example.com"
      })

      StubEmailDeliverer.stub(fn _email, _config -> flunk("delivery attempted with no relay") end)

      # A blank relay used to reach the delivery config, where building the
      # TLS options for a host of `nil` raised inside the trust-store rescue:
      # the log blamed the OS trust store and certificate verification was
      # dropped, rather than naming the setting that is missing.
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, :smtp_relay_missing} = Email.deliver(sample_email())
        end)

      refute log =~ "trust store"
    end
  end

  defp sample_email do
    Swoosh.Email.new()
    |> Swoosh.Email.from({"Alternera Proxy", "noreply@example.com"})
    |> Swoosh.Email.to("someone@example.com")
    |> Swoosh.Email.subject("oauth test")
    |> Swoosh.Email.html_body("<p>hi</p>")
  end

  defp oauth_settings(overrides \\ %{}) do
    Map.merge(
      %{
        enabled: true,
        relay: "smtp.example.com",
        port: 587,
        sender_address: "a@b.com",
        username: "mailbox@example.com",
        auth: :oauth2_client_credentials,
        oauth_token_url: "https://login.example.com/oauth2/token",
        oauth_client_id: "cid",
        oauth_scope: "scope",
        oauth_client_secret: "client-secret"
      },
      overrides
    )
  end

  test "the password-auth path sends the stored password in the config" do
    SystemSettings.put_test_override(:email, %{
      enabled: true,
      relay: "smtp.example.com",
      sender_address: "a@b.com",
      username: "mailbox@example.com",
      auth: :password,
      password: "the-smtp-password"
    })

    test_pid = self()

    StubEmailDeliverer.stub(fn _email, config ->
      send(test_pid, {:config, config})
      {:ok, :sent}
    end)

    assert {:ok, :sent} = Email.deliver(sample_email())

    assert_received {:config, config}
    assert config[:adapter] == Swoosh.Adapters.SMTP
    assert config[:password] == "the-smtp-password"
    assert config[:username] == "mailbox@example.com"
  end

  test "the oauth path fetches a token and sends it as the config password with auth: :always" do
    SystemSettings.put_test_override(:email, oauth_settings())

    StubOAuthTokenRequester.stub(fn _url, _params ->
      StubOAuthTokenRequester.json(%{"access_token" => "the-fetched-token", "expires_in" => 300})
    end)

    test_pid = self()

    StubEmailDeliverer.stub(fn _email, config ->
      send(test_pid, {:config, config})
      {:ok, :sent}
    end)

    assert {:ok, :sent} = Email.deliver(sample_email())

    assert_received {:config, config}
    assert config[:adapter] == Swoosh.Adapters.SMTP
    assert config[:password] == "the-fetched-token"
    assert config[:username] == "mailbox@example.com"
    assert config[:auth] == :always
  end

  test "a missing client secret fails closed without any HTTP call" do
    SystemSettings.put_test_override(:email, oauth_settings(%{oauth_client_secret: nil}))

    test_pid = self()

    StubOAuthTokenRequester.stub(fn _url, _params ->
      send(test_pid, :token_call)
      StubOAuthTokenRequester.json(%{"access_token" => "unexpected", "expires_in" => 300})
    end)

    StubEmailDeliverer.stub(fn _email, _config ->
      send(test_pid, :deliver_call)
      {:ok, :sent}
    end)

    assert {:error, :oauth_client_secret_missing} = Email.deliver(sample_email())

    refute_received :token_call
    refute_received :deliver_call
  end

  test "a token fetch failure surfaces as {:error, {:oauth_token, reason}}" do
    SystemSettings.put_test_override(:email, oauth_settings())

    StubOAuthTokenRequester.stub(fn _url, _params ->
      StubOAuthTokenRequester.json(400, %{"error" => "invalid_client"})
    end)

    test_pid = self()

    StubEmailDeliverer.stub(fn _email, _config ->
      send(test_pid, :deliver_call)
      {:ok, :sent}
    end)

    assert {:error, {:oauth_token, {:http_error, 400}}} = Email.deliver(sample_email())
    refute_received :deliver_call
  end

  test "an SMTP auth failure with a cached token invalidates it and retries exactly once" do
    SystemSettings.put_test_override(:email, oauth_settings())

    token_counter = :counters.new(1, [])

    StubOAuthTokenRequester.stub(fn _url, _params ->
      n = :counters.get(token_counter, 1)
      :counters.add(token_counter, 1, 1)
      StubOAuthTokenRequester.json(%{"access_token" => "tok-#{n}", "expires_in" => 300})
    end)

    test_pid = self()
    delivery_counter = :counters.new(1, [])

    StubEmailDeliverer.stub(fn _email, config ->
      n = :counters.get(delivery_counter, 1)
      :counters.add(delivery_counter, 1, 1)
      send(test_pid, {:delivery, n, config[:password]})

      if n == 0 do
        {:error, {:no_more_hosts, {:permanent_failure, "smtp.example.com", :auth_failed}}}
      else
        {:ok, :sent}
      end
    end)

    assert {:ok, :sent} = Email.deliver(sample_email())

    assert_received {:delivery, 0, "tok-0"}
    assert_received {:delivery, 1, "tok-1"}
  end

  test "a second, different SMTP failure after the retry is returned as-is (no infinite retry)" do
    SystemSettings.put_test_override(:email, oauth_settings())

    StubOAuthTokenRequester.stub(fn _url, _params ->
      StubOAuthTokenRequester.json(%{"access_token" => "tok", "expires_in" => 300})
    end)

    test_pid = self()
    delivery_counter = :counters.new(1, [])

    StubEmailDeliverer.stub(fn _email, _config ->
      n = :counters.get(delivery_counter, 1)
      :counters.add(delivery_counter, 1, 1)
      send(test_pid, {:delivery, n})
      {:error, {:no_more_hosts, {:permanent_failure, "smtp.example.com", :auth_failed}}}
    end)

    assert {:error, {:no_more_hosts, {:permanent_failure, "smtp.example.com", :auth_failed}}} =
             Email.deliver(sample_email())

    assert_received {:delivery, 0}
    assert_received {:delivery, 1}
    refute_received {:delivery, 2}
  end

  test "a non-auth SMTP failure is not retried" do
    SystemSettings.put_test_override(:email, oauth_settings())

    StubOAuthTokenRequester.stub(fn _url, _params ->
      StubOAuthTokenRequester.json(%{"access_token" => "tok", "expires_in" => 300})
    end)

    test_pid = self()

    StubEmailDeliverer.stub(fn _email, _config ->
      send(test_pid, :delivery)
      {:error, {:no_more_hosts, {:permanent_failure, "smtp.example.com", "relay access denied"}}}
    end)

    assert {:error,
            {:no_more_hosts, {:permanent_failure, "smtp.example.com", "relay access denied"}}} =
             Email.deliver(sample_email())

    assert_received :delivery
    refute_received :delivery
  end
end
