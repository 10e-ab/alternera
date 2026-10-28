defmodule AlterneraProxy.Download.SettingsTest do
  @moduledoc """
  Unit tests for `AlterneraProxy.Download.Settings` (037) — rendering the two
  Maven settings files a download run hands to the sidecar.

  The proxied settings carry the run's minted basic-auth credential (D3), so
  the rendering rules here are the ones that keep a credential correct on the
  wire and absent everywhere else.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Download.Settings

  describe "direct/1" do
    test "points Maven at the given local repository" do
      xml = Settings.direct("/repo")

      assert xml =~ "<localRepository>/repo</localRepository>"
    end

    test "declares no proxy at all — the direct run must not be proxied" do
      xml = Settings.direct("/repo")

      refute xml =~ "<proxies>"
      refute xml =~ "<proxy>"
    end
  end

  describe "proxy/4 without credentials" do
    test "declares an active proxy at the given host and port" do
      xml = Settings.proxy("/repo", "host.docker.internal", 8888, nil)

      assert xml =~ "<localRepository>/repo</localRepository>"
      assert xml =~ "<host>host.docker.internal</host>"
      assert xml =~ "<port>8888</port>"
      assert xml =~ "<active>true</active>"
    end

    test "omits the credential elements entirely rather than sending empty ones" do
      xml = Settings.proxy("/repo", "127.0.0.1", 8888, nil)

      # An empty <username/> is a credential Maven will actually send.
      refute xml =~ "<username>"
      refute xml =~ "<password>"
    end
  end

  describe "proxy/4 with credentials" do
    test "renders the minted username and password into the proxy element" do
      xml = Settings.proxy("/repo", "127.0.0.1", 8888, {"minted-user", "s3cret"})

      assert xml =~ "<username>minted-user</username>"
      assert xml =~ "<password>s3cret</password>"
    end

    test "XML-escapes a credential so a special character cannot break the document" do
      xml = Settings.proxy("/repo", "127.0.0.1", 8888, {~s(a&b<c>), ~s(p"w'd&)})

      assert xml =~ "<username>a&amp;b&lt;c&gt;</username>"
      assert xml =~ "<password>p&quot;w&apos;d&amp;</password>"
      refute xml =~ "<username>a&b<c></username>"
    end

    test "escapes the repository path and host too" do
      xml = Settings.proxy(~s(/repo & more), ~s(host&name), 8888, nil)

      assert xml =~ "<localRepository>/repo &amp; more</localRepository>"
      assert xml =~ "<host>host&amp;name</host>"
    end
  end

  describe "document shape" do
    test "both documents are well-formed settings documents Maven will accept" do
      for xml <- [Settings.direct("/repo"), Settings.proxy("/repo", "h", 1, {"u", "p"})] do
        assert String.starts_with?(xml, ~s(<?xml version="1.0" encoding="UTF-8"?>))
        assert xml =~ "<settings"
        assert String.ends_with?(String.trim(xml), "</settings>")
        # Mirror-of-* keeps the run pinned to Maven Central rather than
        # whatever repositories a future pom picks up.
        assert xml =~ "<mirrorOf>*</mirrorOf>"
        assert xml =~ "https://repo.maven.apache.org/maven2"
      end
    end
  end
end
