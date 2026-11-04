defmodule AlterneraProxy.Proxy.CallerKeyTest do
  @moduledoc """
  The caller key (`ReverseSignIn.caller_key/2`) from `auth_info` as each
  sign-in stamps it: one key per proxy user whatever the credential, the
  issuer and subject for a token caller mapped to none, and the client
  address for a caller that did not sign in. An internal replay has none.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.ReverseSignIn

  @user_id "0192f3a0-0000-7000-8000-000000000001"
  @issuer_id "0192f3a0-0000-7000-8000-0000000000aa"

  describe "a proxy user" do
    test "has one key whichever credential it signed in with, at either door" do
      for auth_info <- [
            %{method: :api_key, proxy_user_id: @user_id, api_key_id: "k"},
            %{
              method: :jwt,
              proxy_user_id: @user_id,
              trusted_issuer_id: @issuer_id,
              subject: "client-42"
            },
            %{method: :tenant_token, proxy_user_id: @user_id, api_key_id: "k"},
            %{method: :client_certificate, proxy_user_id: @user_id},
            %{method: "basic", proxy_user_id: @user_id, ip: nil},
            %{method: "ip", proxy_user_id: @user_id, ip: "10.0.0.9"},
            %{method: "client_certificate", proxy_user_id: @user_id}
          ] do
        assert ReverseSignIn.caller_key(auth_info, "10.0.0.9") == "user:" <> @user_id,
               inspect(auth_info)
      end
    end
  end

  describe "a token caller mapped to no proxy user" do
    test "is keyed by its issuer and subject" do
      auth_info = %{
        method: :jwt,
        proxy_user_id: nil,
        trusted_issuer_id: @issuer_id,
        subject: "svc-7"
      }

      assert ReverseSignIn.caller_key(auth_info, "10.0.0.9") == "subject:#{@issuer_id}:svc-7"
    end

    test "a subject over 500 bytes is replaced by its digest" do
      subject = String.duplicate("s", 600)
      digest = :sha256 |> :crypto.hash(subject) |> Base.encode16(case: :lower)

      auth_info = %{method: :jwt, trusted_issuer_id: @issuer_id, subject: subject}

      assert ReverseSignIn.caller_key(auth_info, nil) ==
               "subject:#{@issuer_id}:sha256:#{digest}"

      at_cap = String.duplicate("s", 500)
      auth_info = %{auth_info | subject: at_cap}
      assert ReverseSignIn.caller_key(auth_info, nil) == "subject:#{@issuer_id}:" <> at_cap
    end
  end

  describe "a caller that did not sign in" do
    test "is keyed by the client address" do
      for auth_info <- [nil, %{method: :reverse_site}, %{method: :jwt, subject: nil}] do
        assert ReverseSignIn.caller_key(auth_info, "10.0.0.9") == "address:10.0.0.9"
        assert ReverseSignIn.caller_key(auth_info, {10, 0, 0, 9}) == "address:10.0.0.9"
      end

      assert ReverseSignIn.caller_key(nil, {0, 0, 0, 0, 0, 0, 0, 1}) == "address:::1"
    end

    test "has no key without an address" do
      assert ReverseSignIn.caller_key(nil, nil) == nil
    end
  end

  test "an internal replay has no key" do
    auth_info = %{method: "internal", proxy_user_id: nil, ip: "127.0.0.1"}
    assert ReverseSignIn.caller_key(auth_info, "127.0.0.1") == nil
  end
end
