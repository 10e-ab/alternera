defmodule AlterneraProxy.EmailTest do
  @moduledoc """
  Covers `AlterneraProxy.Email`, the one place outbound mail is actually sent
  from: it refuses to deliver (and sends nothing) while email is disabled,
  and `sender/0` reflects the stored settings.
  """
  use AlterneraProxy.DataCase, async: true

  import Swoosh.Email, only: [new: 0, to: 2, subject: 2, html_body: 2]
  import Swoosh.TestAssertions

  alias AlterneraProxy.Email
  alias AlterneraProxy.SystemSettings

  setup do
    SystemSettings.delete_test_override(:email)
    :ok
  end

  defp sample_email(subject) do
    new()
    |> Swoosh.Email.from({"Alternera Proxy", "noreply@example.com"})
    |> to("someone@example.com")
    |> subject(subject)
    |> html_body("<p>hi</p>")
  end

  describe "deliver/1 while email is disabled" do
    test "returns {:error, :email_disabled} and sends nothing" do
      SystemSettings.put_test_override(:email, %{enabled: false})

      email =
        new()
        |> Swoosh.Email.from({"Alternera Proxy", "noreply@example.com"})
        |> to("someone@example.com")
        |> subject("hello")
        |> html_body("<p>hi</p>")

      assert {:error, :email_disabled} = Email.deliver(email)
      assert_no_email_sent()
    end
  end

  describe "deliver/1 while email is enabled" do
    test "delivers through the configured test mailer" do
      SystemSettings.put_test_override(:email, %{
        enabled: true,
        sender_name: "Alternera Proxy",
        sender_address: "noreply@example.com"
      })

      email =
        new()
        |> Swoosh.Email.from({"Alternera Proxy", "noreply@example.com"})
        |> to("someone@example.com")
        |> subject("hello enabled")
        |> html_body("<p>hi</p>")

      assert {:ok, _} = Email.deliver(email)
      assert_email_sent(subject: "hello enabled")
    end
  end

  describe "deliver/1 with password auth and no stored password" do
    test "refuses before touching the relay when a username is set" do
      SystemSettings.put_test_override(:email, %{
        enabled: true,
        relay: "smtp.example.com",
        auth: :password,
        username: "mailer",
        password: nil,
        sender_name: "Alternera Proxy",
        sender_address: "noreply@example.com"
      })

      assert {:error, :smtp_password_missing} = Email.deliver(sample_email("no password"))
      assert_no_email_sent()
    end

    test "sends anyway with no username: an unauthenticated relay wants no password" do
      SystemSettings.put_test_override(:email, %{
        enabled: true,
        relay: "smtp.example.com",
        auth: :password,
        username: nil,
        password: nil,
        sender_name: "Alternera Proxy",
        sender_address: "noreply@example.com"
      })

      assert {:ok, _} = Email.deliver(sample_email("unauthenticated relay"))
      assert_email_sent(subject: "unauthenticated relay")
    end
  end

  describe "deliver!/2" do
    test "returns the delivery result when the mail goes out" do
      SystemSettings.put_test_override(:email, %{
        enabled: true,
        sender_name: "Alternera Proxy",
        sender_address: "noreply@example.com"
      })

      assert Email.deliver!(sample_email("raising sender"), "the test mail")
      assert_email_sent(subject: "raising sender")
    end

    test "raises, naming the mail, when it could not be sent" do
      SystemSettings.put_test_override(:email, %{enabled: false})

      assert_raise AlterneraProxy.Email.DeliveryError,
                   ~r/Failed to send the test mail: :email_disabled/,
                   fn ->
                     Email.deliver!(sample_email("never sent"), "the test mail")
                   end

      assert_no_email_sent()
    end
  end

  describe "sender/0" do
    test "reflects the stored sender name and address" do
      SystemSettings.put_test_override(:email, %{
        enabled: true,
        sender_name: "Custom Sender",
        sender_address: "custom@example.com"
      })

      assert Email.sender() == {"Custom Sender", "custom@example.com"}
    end
  end

  describe "send_test/1" do
    test "sends nothing while disabled" do
      SystemSettings.put_test_override(:email, %{enabled: false})

      assert {:error, :email_disabled} = Email.send_test("someone@example.com")
      assert_no_email_sent()
    end

    test "delivers a short test email while enabled" do
      SystemSettings.put_test_override(:email, %{
        enabled: true,
        sender_name: "Alternera Proxy",
        sender_address: "noreply@example.com"
      })

      assert {:ok, _} = Email.send_test("someone@example.com")
      assert_email_sent(subject: "Alternera Proxy test email")
    end
  end
end
