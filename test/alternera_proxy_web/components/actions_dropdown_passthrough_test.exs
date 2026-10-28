defmodule AlterneraProxyWeb.Components.ActionsDropdownPassthroughTest do
  @moduledoc """
  The exchange Actions menu names the host and the domain its passthrough
  items act on, computed as the host-list writers compute them, so the
  label shows the entry the click writes. "Ignore Host" and "Ignore
  Domain" left the operator guessing which was which.
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias AlterneraProxyWeb.Components.HttpExchangeComponents

  defp menu(url, recording_mode) do
    render_component(&HttpExchangeComponents.actions_dropdown/1,
      exchange: %{id: "01a096b7-3bc8-7752-b583-ba88cf0963cd", url: url, method: "GET"},
      id_prefix: "detail",
      target: nil,
      show_ignore_buttons: true,
      recording_mode: recording_mode
    )
  end

  defp item(html, event) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s(button[phx-click="#{event}"]))
  end

  defp text(item), do: item |> LazyHTML.text() |> String.split() |> Enum.join(" ")

  describe "Record All" do
    setup do
      {:ok, html: menu("https://api.Open-Meteo.com/v1/forecast?lat=59", :record_all)}
    end

    test "the host item names the normalised host", %{html: html} do
      host_item = item(html, "add_host_to_ignore")

      assert text(host_item) == "Passthrough api.open-meteo.com"
      assert LazyHTML.attribute(host_item, "data-confirm") |> hd() =~ "api.open-meteo.com"
    end

    test "the domain item names the wildcard and the bare domain", %{html: html} do
      domain_item = item(html, "ignore_domain")

      assert text(domain_item) == "Passthrough *.open-meteo.com and open-meteo.com itself"
      assert LazyHTML.attribute(domain_item, "data-confirm") |> hd() =~ "*.open-meteo.com"
    end

    test "no label carries the query string", %{html: html} do
      refute html =~ "lat=59"
    end
  end

  test "Record Selected names the same entries on its removal items" do
    html = menu("https://api.open-meteo.com/v1/forecast", :record_selected)

    assert text(item(html, "stop_recording_host")) == "Passthrough api.open-meteo.com"

    assert text(item(html, "stop_recording_domain")) ==
             "Passthrough *.open-meteo.com and open-meteo.com itself"

    assert html |> item("add_host_to_ignore") |> Enum.empty?()
  end

  test "an IP address gets the host item only: its domain is itself" do
    html = menu("http://10.0.0.1:8080/health", :record_all)

    assert text(item(html, "add_host_to_ignore")) == "Passthrough 10.0.0.1"
    assert html |> item("ignore_domain") |> Enum.empty?()
  end

  test "a URL without a host offers no passthrough item" do
    html = menu("not a url", :record_all)

    assert html |> item("add_host_to_ignore") |> Enum.empty?()
    assert html |> item("ignore_domain") |> Enum.empty?()
  end

  describe "Store large payloads" do
    defp storage_menu(url) do
      render_component(&HttpExchangeComponents.actions_dropdown/1,
        exchange: %{id: "01a096b7-3bc8-7752-b583-ba88cf0963cd", url: url, method: "GET"},
        id_prefix: "detail",
        target: nil,
        show_file_storage_buttons: true
      )
    end

    test "names the host and the domain entries it writes" do
      html = storage_menu("https://api.Open-Meteo.com/v1/forecast?lat=59")

      assert text(item(html, "add_host_to_file_storage")) ==
               "Store large payloads api.open-meteo.com"

      assert text(item(html, "add_domain_to_file_storage")) ==
               "Store large payloads *.open-meteo.com and open-meteo.com itself"

      refute html =~ "lat=59"
    end

    test "an IP address gets the host item only" do
      html = storage_menu("http://10.0.0.1:8080/health")

      assert text(item(html, "add_host_to_file_storage")) == "Store large payloads 10.0.0.1"
      assert html |> item("add_domain_to_file_storage") |> Enum.empty?()
    end
  end
end
