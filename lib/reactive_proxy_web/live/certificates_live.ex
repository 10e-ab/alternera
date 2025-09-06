defmodule ReactiveProxyWeb.CertificatesLive do
  @moduledoc """
  LiveView for managing tenant SSL certificates.
  """
  use ReactiveProxyWeb, :live_view
  require Logger
  require Ash.Query
  alias ReactiveProxy.SSL.{TenantCertificate, CertificateHelper}

  on_mount {ReactiveProxyWeb.LiveUserAuth, :live_user_required}

  @impl true
  def mount(_params, _session, socket) do
    current_user = socket.assigns[:current_user]
    tenant = get_current_tenant(current_user)
    membership = get_user_membership(current_user, tenant)

    if tenant && can_manage_certificates_with_user?(current_user, membership) do
      certificates = load_tenant_certificates(tenant.id)

      # Check permissions for different tabs
      can_edit_tenant =
        case membership do
          %{role: :tenant_admin} -> true
          _ -> current_user.is_super_admin
        end

      # Same permission as can_edit_tenant
      can_manage_proxy = can_edit_tenant

      # Load user tenants for tenant switcher
      user_tenants = load_user_tenants(current_user.id)

      socket =
        socket
        |> assign(:page_title, "SSL Certificates")
        |> assign(:current_scope, current_user)
        |> assign(:current_user, current_user)
        |> assign(:current_tenant, tenant)
        |> assign(:current_membership, membership)
        |> assign(:certificates, certificates)
        |> assign(:has_certificates, length(certificates) > 0)
        |> assign(:can_edit_tenant, can_edit_tenant)
        |> assign(:can_manage_proxy, can_manage_proxy)
        |> assign(:user_tenants, user_tenants)
        |> assign(:show_generate_form, false)
        |> assign(:show_upload_form, false)
        |> assign(:generate_form, to_form(default_generate_params()))
        |> assign(:upload_form, to_form(%{}))
        |> assign(:selected_certificate, nil)

      {:ok, socket}
    else
      socket =
        socket
        |> put_flash(:error, "You don't have permission to manage certificates")
        |> redirect(to: ~p"/settings")

      {:ok, socket}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} current_user={@current_user}>
      <div class="max-w-6xl mx-auto" id="certificates-container" phx-hook="Download">
        <div class="mb-6">
          <h1 class="text-3xl font-bold text-gray-900 dark:text-white">Settings</h1>
          <p class="text-gray-600 dark:text-gray-400 mt-2">
            Manage your personal preferences and organization settings
          </p>
        </div>
        
    <!-- Tenant Switcher (if user has multiple tenants) -->
        <%= if length(@user_tenants) > 1 do %>
          <div class="mb-6 p-4 bg-blue-50 dark:bg-blue-900/20 rounded-lg border border-blue-200 dark:border-blue-800">
            <div class="flex items-center justify-between">
              <div>
                <label class="text-sm font-medium text-gray-700 dark:text-gray-300">
                  Current Organization:
                </label>
                <span class="ml-2 text-lg font-semibold text-gray-900 dark:text-white">
                  {@current_tenant.name}
                </span>
                <span class="ml-2 px-2 py-1 text-xs bg-blue-100 dark:bg-blue-800 text-blue-800 dark:text-blue-200 rounded">
                  {@current_membership.role}
                </span>
              </div>
            </div>
          </div>
        <% end %>
        
    <!-- Tab Navigation -->
        <div class="border-b border-gray-200 dark:border-gray-700 mb-6">
          <nav class="-mb-px flex space-x-8">
            <.link
              navigate={~p"/settings"}
              class="whitespace-nowrap py-2 px-1 border-b-2 font-medium text-sm border-transparent text-gray-500 hover:text-gray-700 hover:border-gray-300 dark:text-gray-400 dark:hover:text-gray-300"
            >
              Personal Settings
            </.link>

            <%= if @can_edit_tenant do %>
              <.link
                navigate={~p"/settings?tab=tenant"}
                class="whitespace-nowrap py-2 px-1 border-b-2 font-medium text-sm border-transparent text-gray-500 hover:text-gray-700 hover:border-gray-300 dark:text-gray-400 dark:hover:text-gray-300"
              >
                Organization Settings
              </.link>
            <% end %>

            <.link
              navigate={~p"/settings?tab=security"}
              class="whitespace-nowrap py-2 px-1 border-b-2 font-medium text-sm border-transparent text-gray-500 hover:text-gray-700 hover:border-gray-300 dark:text-gray-400 dark:hover:text-gray-300"
            >
              Security
            </.link>

            <.link
              navigate={~p"/settings?tab=api"}
              class="whitespace-nowrap py-2 px-1 border-b-2 font-medium text-sm border-transparent text-gray-500 hover:text-gray-700 hover:border-gray-300 dark:text-gray-400 dark:hover:text-gray-300"
            >
              API & Integration
            </.link>

            <%= if @can_manage_proxy do %>
              <.link
                navigate={~p"/settings?tab=proxy"}
                class="whitespace-nowrap py-2 px-1 border-b-2 font-medium text-sm border-transparent text-gray-500 hover:text-gray-700 hover:border-gray-300 dark:text-gray-400 dark:hover:text-gray-300"
              >
                Proxy Users
              </.link>
            <% end %>

            <button
              class="whitespace-nowrap py-2 px-1 border-b-2 font-medium text-sm border-blue-500 text-blue-600 dark:text-blue-400"
              disabled
            >
              SSL Certificates
            </button>
          </nav>
        </div>

        <div class="bg-white dark:bg-gray-800 shadow rounded-lg">
          <div class="px-4 py-5 sm:p-6">
            <div class="flex justify-between items-center mb-6">
              <h2 class="text-lg font-medium text-gray-900 dark:text-gray-100">
                Certificates
              </h2>
              <div class="flex space-x-3">
                <button
                  phx-click="show_generate_form"
                  class="inline-flex items-center px-4 py-2 border border-transparent text-sm font-medium rounded-md shadow-sm text-white bg-blue-600 hover:bg-blue-700"
                >
                  Generate New
                </button>
                <button
                  phx-click="show_upload_form"
                  class="inline-flex items-center px-4 py-2 border border-gray-300 text-sm font-medium rounded-md text-gray-700 bg-white hover:bg-gray-50"
                >
                  Upload Existing
                </button>
              </div>
            </div>

            <%= if not @has_certificates do %>
              <div class="text-center py-12">
                <svg
                  class="mx-auto h-12 w-12 text-gray-400"
                  fill="none"
                  viewBox="0 0 24 24"
                  stroke="currentColor"
                >
                  <path
                    stroke-linecap="round"
                    stroke-linejoin="round"
                    stroke-width="2"
                    d="M9 12l2 2 4-4m5.618-4.016A11.955 11.955 0 0112 2.944a11.955 11.955 0 01-8.618 3.04A12.02 12.02 0 003 9c0 5.591 3.824 10.29 9 11.622 5.176-1.332 9-6.03 9-11.622 0-1.042-.133-2.052-.382-3.016z"
                  />
                </svg>
                <h3 class="mt-2 text-sm font-medium text-gray-900 dark:text-gray-100">
                  No certificates
                </h3>
                <p class="mt-1 text-sm text-gray-500 dark:text-gray-400">
                  Get started by generating or uploading a certificate.
                </p>
              </div>
            <% else %>
              <div class="overflow-hidden shadow ring-1 ring-black ring-opacity-5 md:rounded-lg">
                <table class="min-w-full divide-y divide-gray-300 dark:divide-gray-700">
                  <thead class="bg-gray-50 dark:bg-gray-900">
                    <tr>
                      <th class="px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                        Name
                      </th>
                      <th class="px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                        Type
                      </th>
                      <th class="px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                        Valid Until
                      </th>
                      <th class="px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                        Status
                      </th>
                      <th class="relative px-6 py-3">
                        <span class="sr-only">Actions</span>
                      </th>
                    </tr>
                  </thead>
                  <tbody class="bg-white dark:bg-gray-800 divide-y divide-gray-200 dark:divide-gray-700">
                    <%= for cert <- @certificates do %>
                      <tr id={"cert-#{cert.id}"}>
                        <td class="px-6 py-4 whitespace-nowrap">
                          <div>
                            <div class="text-sm font-medium text-gray-900 dark:text-gray-100">
                              {cert.name}
                            </div>
                            <%= if cert.description do %>
                              <div class="text-sm text-gray-500 dark:text-gray-400">
                                {cert.description}
                              </div>
                            <% end %>
                          </div>
                        </td>
                        <td class="px-6 py-4 whitespace-nowrap text-sm text-gray-500 dark:text-gray-400">
                          {String.capitalize(to_string(cert.cert_type))}
                        </td>
                        <td class="px-6 py-4 whitespace-nowrap text-sm text-gray-500 dark:text-gray-400">
                          <%= if cert.valid_until do %>
                            {format_date(cert.valid_until)}
                          <% else %>
                            -
                          <% end %>
                        </td>
                        <td class="px-6 py-4 whitespace-nowrap">
                          <%= if cert.active do %>
                            <span class="inline-flex items-center px-2.5 py-0.5 rounded-full text-xs font-medium bg-green-100 text-green-800">
                              Active
                            </span>
                          <% else %>
                            <span class="inline-flex items-center px-2.5 py-0.5 rounded-full text-xs font-medium bg-gray-100 text-gray-800">
                              Inactive
                            </span>
                          <% end %>
                        </td>
                        <td class="px-6 py-4 whitespace-nowrap text-right text-sm font-medium">
                          <div class="flex justify-end space-x-2">
                            <button
                              phx-click="view_details"
                              phx-value-id={cert.id}
                              class="text-blue-600 hover:text-blue-900"
                            >
                              Details
                            </button>
                            <%= if not cert.active do %>
                              <button
                                phx-click="activate"
                                phx-value-id={cert.id}
                                class="text-green-600 hover:text-green-900"
                              >
                                Activate
                              </button>
                            <% else %>
                              <button
                                phx-click="deactivate"
                                phx-value-id={cert.id}
                                class="text-yellow-600 hover:text-yellow-900"
                              >
                                Deactivate
                              </button>
                            <% end %>
                            <button
                              phx-click="download"
                              phx-value-id={cert.id}
                              class="text-gray-600 hover:text-gray-900"
                            >
                              Download
                            </button>
                            <%= if not cert.active do %>
                              <button
                                phx-click="delete"
                                phx-value-id={cert.id}
                                data-confirm="Are you sure you want to delete this certificate?"
                                class="text-red-600 hover:text-red-900"
                              >
                                Delete
                              </button>
                            <% end %>
                          </div>
                        </td>
                      </tr>
                    <% end %>
                  </tbody>
                </table>
              </div>
            <% end %>
          </div>
        </div>

        <%= if @show_generate_form do %>
          <div class="fixed inset-0 bg-gray-600 bg-opacity-50 overflow-y-auto h-full w-full z-50">
            <div
              class="relative top-20 mx-auto p-5 border w-full max-w-2xl shadow-lg rounded-md bg-white dark:bg-gray-800"
              phx-click-away="hide_generate_form"
            >
              <div class="mt-3">
                <h3 class="text-lg font-bold text-gray-900 dark:text-white mb-4">
                  Generate New Certificate
                </h3>

                <form phx-submit="generate_certificate" class="space-y-4">
                  <div>
                    <label
                      for="cert_name"
                      class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                    >
                      Certificate Name
                    </label>
                    <input
                      type="text"
                      id="cert_name"
                      name="certificate[name]"
                      required
                      class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                      placeholder="Enter certificate name"
                    />
                  </div>

                  <div>
                    <label
                      for="cert_description"
                      class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                    >
                      Description
                    </label>
                    <textarea
                      id="cert_description"
                      name="certificate[description]"
                      rows="3"
                      class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                      placeholder="Enter description (optional)"
                    ></textarea>
                  </div>

                  <div class="grid grid-cols-2 gap-4">
                    <div>
                      <label
                        for="cert_organization"
                        class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                      >
                        Organization
                      </label>
                      <input
                        type="text"
                        id="cert_organization"
                        name="certificate[organization]"
                        required
                        class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                        placeholder="Your organization"
                      />
                    </div>
                    <div>
                      <label
                        for="cert_common_name"
                        class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                      >
                        Common Name
                      </label>
                      <input
                        type="text"
                        id="cert_common_name"
                        name="certificate[common_name]"
                        class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                        placeholder="Common name (optional)"
                      />
                    </div>
                  </div>

                  <div class="grid grid-cols-3 gap-4">
                    <div>
                      <label
                        for="cert_country"
                        class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                      >
                        Country (2 letters)
                      </label>
                      <input
                        type="text"
                        id="cert_country"
                        name="certificate[country]"
                        maxlength="2"
                        value="US"
                        required
                        class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                      />
                    </div>
                    <div>
                      <label
                        for="cert_state"
                        class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                      >
                        State/Province
                      </label>
                      <input
                        type="text"
                        id="cert_state"
                        name="certificate[state]"
                        value="CA"
                        class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                      />
                    </div>
                    <div>
                      <label
                        for="cert_city"
                        class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                      >
                        City
                      </label>
                      <input
                        type="text"
                        id="cert_city"
                        name="certificate[city]"
                        value="San Francisco"
                        class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                      />
                    </div>
                  </div>

                  <div class="grid grid-cols-2 gap-4">
                    <div>
                      <label
                        for="cert_validity"
                        class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                      >
                        Validity (days)
                      </label>
                      <input
                        type="number"
                        id="cert_validity"
                        name="certificate[validity_days]"
                        min="1"
                        max="7300"
                        value="3650"
                        required
                        class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                      />
                    </div>
                    <div>
                      <label
                        for="cert_key_size"
                        class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                      >
                        Key Size
                      </label>
                      <select
                        id="cert_key_size"
                        name="certificate[key_size]"
                        class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                      >
                        <option value="2048">2048 bits</option>
                        <option value="4096">4096 bits</option>
                      </select>
                    </div>
                  </div>

                  <div class="flex justify-end space-x-3">
                    <button
                      type="button"
                      phx-click="hide_generate_form"
                      class="px-4 py-2 text-gray-700 bg-gray-200 rounded-md hover:bg-gray-300 dark:bg-gray-600 dark:text-gray-300 dark:hover:bg-gray-500"
                    >
                      Cancel
                    </button>
                    <button
                      type="submit"
                      class="px-4 py-2 bg-blue-600 text-white rounded-md hover:bg-blue-700 flex items-center gap-2"
                    >
                      <.icon name="hero-plus" class="w-4 h-4" /> Generate Certificate
                    </button>
                  </div>
                </form>
              </div>
            </div>
          </div>
        <% end %>

        <%= if @show_upload_form do %>
          <div class="fixed inset-0 bg-gray-600 bg-opacity-50 overflow-y-auto h-full w-full z-50">
            <div
              class="relative top-20 mx-auto p-5 border w-96 shadow-lg rounded-md bg-white dark:bg-gray-800"
              phx-click-away="hide_upload_form"
            >
              <div class="mt-3">
                <h3 class="text-lg font-bold text-gray-900 dark:text-white mb-4">
                  Upload Certificate
                </h3>

                <form phx-submit="upload_certificate" class="space-y-4">
                  <div>
                    <label
                      for="upload_cert_name"
                      class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                    >
                      Certificate Name
                    </label>
                    <input
                      type="text"
                      id="upload_cert_name"
                      name="certificate[name]"
                      required
                      class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                      placeholder="Enter certificate name"
                    />
                  </div>

                  <div>
                    <label
                      for="upload_cert_description"
                      class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                    >
                      Description
                    </label>
                    <textarea
                      id="upload_cert_description"
                      name="certificate[description]"
                      rows="3"
                      class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                      placeholder="Enter description (optional)"
                    ></textarea>
                  </div>

                  <div>
                    <label
                      for="upload_cert_pem"
                      class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                    >
                      Certificate (PEM format)
                    </label>
                    <textarea
                      id="upload_cert_pem"
                      name="certificate[cert_pem]"
                      rows="6"
                      required
                      class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono text-xs"
                      placeholder="-----BEGIN CERTIFICATE-----"
                    ></textarea>
                  </div>

                  <div>
                    <label
                      for="upload_key_pem"
                      class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                    >
                      Private Key (PEM format)
                    </label>
                    <textarea
                      id="upload_key_pem"
                      name="certificate[key_pem]"
                      rows="6"
                      required
                      class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono text-xs"
                      placeholder="-----BEGIN RSA PRIVATE KEY-----"
                    ></textarea>
                  </div>

                  <div class="flex justify-end space-x-3">
                    <button
                      type="button"
                      phx-click="hide_upload_form"
                      class="px-4 py-2 text-gray-700 bg-gray-200 rounded-md hover:bg-gray-300 dark:bg-gray-600 dark:text-gray-300 dark:hover:bg-gray-500"
                    >
                      Cancel
                    </button>
                    <button
                      type="submit"
                      class="px-4 py-2 bg-blue-600 text-white rounded-md hover:bg-blue-700 flex items-center gap-2"
                    >
                      <.icon name="hero-cloud-arrow-up" class="w-4 h-4" /> Upload Certificate
                    </button>
                  </div>
                </form>
              </div>
            </div>
          </div>
        <% end %>

        <%= if @selected_certificate do %>
          <div class="fixed inset-0 bg-gray-600 bg-opacity-50 overflow-y-auto h-full w-full z-50">
            <div
              class="relative top-20 mx-auto p-5 border w-full max-w-2xl shadow-lg rounded-md bg-white dark:bg-gray-800"
              phx-click-away="close_details"
            >
              <div class="mt-3">
                <h3 class="text-lg font-bold text-gray-900 dark:text-white mb-2">
                  Certificate Details
                </h3>
                <p class="text-sm text-gray-600 dark:text-gray-400 mb-4">
                  {@selected_certificate.name}
                </p>

                <div class="space-y-4">
                  <div>
                    <h4 class="text-sm font-medium text-gray-500 dark:text-gray-400">Subject</h4>
                    <dl class="mt-1 text-sm text-gray-900 dark:text-gray-100">
                      <%= for {key, value} <- (@selected_certificate.subject_info || %{}) do %>
                        <div class="flex">
                          <dt class="font-medium min-w-[100px]">{key}:</dt>
                          <dd class="ml-2">{value}</dd>
                        </div>
                      <% end %>
                    </dl>
                  </div>

                  <div>
                    <h4 class="text-sm font-medium text-gray-500 dark:text-gray-400">Validity</h4>
                    <p class="mt-1 text-sm text-gray-900 dark:text-gray-100">
                      Valid from {format_date(@selected_certificate.valid_from)} to {format_date(
                        @selected_certificate.valid_until
                      )}
                    </p>
                  </div>

                  <div>
                    <h4 class="text-sm font-medium text-gray-500 dark:text-gray-400">
                      Fingerprint (SHA256)
                    </h4>
                    <p class="mt-1 text-sm font-mono text-gray-900 dark:text-gray-100 break-all">
                      {@selected_certificate.fingerprint}
                    </p>
                  </div>

                  <div>
                    <h4 class="text-sm font-medium text-gray-500 dark:text-gray-400">
                      Serial Number
                    </h4>
                    <p class="mt-1 text-sm font-mono text-gray-900 dark:text-gray-100">
                      {@selected_certificate.serial_number}
                    </p>
                  </div>
                </div>

                <div class="mt-6 flex justify-end">
                  <button
                    type="button"
                    phx-click="close_details"
                    class="px-4 py-2 bg-gray-200 text-gray-700 rounded-md hover:bg-gray-300 dark:bg-gray-600 dark:text-gray-300 dark:hover:bg-gray-500"
                  >
                    Close
                  </button>
                </div>
              </div>
            </div>
          </div>
        <% end %>
      </div>
    </Layouts.app>
    """
  end

  @impl true
  def handle_event("show_generate_form", _params, socket) do
    {:noreply, assign(socket, :show_generate_form, true)}
  end

  def handle_event("hide_generate_form", _params, socket) do
    {:noreply, assign(socket, :show_generate_form, false)}
  end

  def handle_event("show_upload_form", _params, socket) do
    {:noreply, assign(socket, :show_upload_form, true)}
  end

  def handle_event("hide_upload_form", _params, socket) do
    {:noreply, assign(socket, :show_upload_form, false)}
  end

  def handle_event("view_details", %{"id" => id}, socket) do
    # Find certificate from assigns
    cert = Enum.find(socket.assigns.certificates, &(&1.id == id))
    {:noreply, assign(socket, :selected_certificate, cert)}
  end

  def handle_event("close_details", _params, socket) do
    {:noreply, assign(socket, :selected_certificate, nil)}
  end

  def handle_event("generate_certificate", %{"certificate" => params}, socket) do
    tenant = socket.assigns.current_tenant
    Logger.info("Generating certificate with params: #{inspect(params)}")

    case generate_and_save_certificate(params, tenant.id) do
      {:ok, cert} ->
        Logger.info("Certificate generated successfully: #{inspect(cert.id)}")

        # Add to certificates list at the beginning
        updated_certificates = [cert | socket.assigns.certificates]

        socket =
          socket
          |> assign(:certificates, updated_certificates)
          |> assign(:has_certificates, true)
          |> assign(:show_generate_form, false)
          |> put_flash(:info, "Certificate generated successfully")

        {:noreply, socket}

      {:error, reason} ->
        Logger.error("Failed to generate certificate: #{inspect(reason)}")
        socket = put_flash(socket, :error, "Failed to generate certificate: #{inspect(reason)}")
        {:noreply, socket}
    end
  end

  def handle_event("upload_certificate", %{"certificate" => params}, socket) do
    tenant = socket.assigns.current_tenant

    case upload_and_save_certificate(params, tenant.id) do
      {:ok, cert} ->
        # Add to certificates list at the beginning
        updated_certificates = [cert | socket.assigns.certificates]

        socket =
          socket
          |> assign(:certificates, updated_certificates)
          |> assign(:has_certificates, true)
          |> assign(:show_upload_form, false)
          |> put_flash(:info, "Certificate uploaded successfully")

        {:noreply, socket}

      {:error, reason} ->
        socket = put_flash(socket, :error, "Failed to upload certificate: #{reason}")
        {:noreply, socket}
    end
  end

  def handle_event("activate", %{"id" => id}, socket) do
    Logger.info("Activating certificate with id: #{id}")
    tenant_id = socket.assigns.current_tenant.id

    # Get all certificates from assigns
    all_certs = socket.assigns.certificates
    cert = Enum.find(all_certs, &(&1.id == id))

    if cert do
      Logger.info("Found certificate: #{cert.name}, current active status: #{cert.active}")

      # Check if certificate is already active
      if cert.active do
        Logger.info("Certificate #{cert.id} is already active")
        {:noreply, put_flash(socket, :info, "Certificate is already active")}
      else
        # Find any currently active certificates
        active_certs =
          all_certs
          |> Enum.filter(&(&1.active && &1.id != cert.id))

        Logger.info("Found #{length(active_certs)} active certificates to deactivate")

        # Deactivate all currently active certificates in the database
        deactivation_results =
          active_certs
          |> Enum.map(fn active_cert ->
            Logger.info("Deactivating certificate: #{active_cert.id}")
            result = TenantCertificate.deactivate(active_cert, authorize?: false)
            Logger.info("Deactivation result for #{active_cert.id}: #{inspect(result)}")
            result
          end)

        # Check if all deactivations succeeded
        all_deactivations_succeeded =
          Enum.all?(deactivation_results, fn
            {:ok, _} -> true
            _ -> false
          end)

        if not all_deactivations_succeeded do
          Logger.error("Failed to deactivate some certificates")
          socket = put_flash(socket, :error, "Failed to deactivate existing certificate")
          {:noreply, socket}
        else
          Logger.info("All deactivations succeeded, now activating certificate #{cert.id}")

          # Activate the selected certificate in the database
          case TenantCertificate.activate(cert, authorize?: false) do
            {:ok, updated_cert} ->
              Logger.info(
                "Certificate #{cert.id} activated in database: active=#{updated_cert.active}"
              )

              # Update the filesystem and clear cache
              # This function handles removing old symlink and creating new one
              case ReactiveProxy.SSL.CertificateManager.activate_tenant_certificate(
                     tenant_id,
                     cert.id
                   ) do
                :ok ->
                  Logger.info(
                    "Certificate #{cert.id} activated successfully on disk and cache cleared"
                  )

                  # Update certificates in assigns only - maintain original order
                  updated_certificates =
                    all_certs
                    |> Enum.map(fn c ->
                      cond do
                        c.id == cert.id -> %{c | active: true}
                        c.active -> %{c | active: false}
                        true -> c
                      end
                    end)

                  socket =
                    socket
                    |> assign(:certificates, updated_certificates)
                    |> put_flash(:info, "Certificate activated successfully")

                  {:noreply, socket}

                {:error, reason} ->
                  Logger.error("Failed to activate certificate on disk: #{inspect(reason)}")
                  # Rollback the database change
                  TenantCertificate.deactivate(updated_cert, authorize?: false)

                  socket =
                    put_flash(
                      socket,
                      :error,
                      "Failed to activate certificate on disk: #{inspect(reason)}"
                    )

                  {:noreply, socket}
              end

            {:error, error} ->
              Logger.error("Failed to activate certificate in database: #{inspect(error)}")

              error_message =
                case error do
                  %Ash.Error.Invalid{errors: errors} ->
                    errors
                    |> Enum.map(fn e -> Map.get(e, :message, "Unknown error") end)
                    |> Enum.join(", ")

                  _ ->
                    inspect(error)
                end

              socket =
                put_flash(socket, :error, "Failed to activate certificate: #{error_message}")

              {:noreply, socket}
          end
        end
      end
    else
      Logger.error("Certificate not found with id: #{id}")
      {:noreply, put_flash(socket, :error, "Certificate not found")}
    end
  end

  def handle_event("deactivate", %{"id" => id}, socket) do
    cert = Enum.find(socket.assigns.certificates, &(&1.id == id))

    if cert do
      case TenantCertificate.deactivate(cert, authorize?: false) do
        {:ok, _} ->
          # Clean up certificate files and cache for this tenant
          ReactiveProxy.SSL.CertificateManager.deactivate_tenant_certificate(
            socket.assigns.current_tenant.id
          )

          # Update certificates in assigns only - maintain original order
          updated_certificates =
            socket.assigns.certificates
            |> Enum.map(fn c ->
              if c.id == cert.id do
                %{c | active: false}
              else
                c
              end
            end)

          socket =
            socket
            |> assign(:certificates, updated_certificates)
            |> put_flash(:info, "Certificate deactivated")

          {:noreply, socket}

        {:error, _} ->
          socket = put_flash(socket, :error, "Failed to deactivate certificate")
          {:noreply, socket}
      end
    else
      {:noreply, put_flash(socket, :error, "Certificate not found")}
    end
  end

  def handle_event("delete", %{"id" => id}, socket) do
    cert = Enum.find(socket.assigns.certificates, &(&1.id == id))

    if cert do
      case TenantCertificate.destroy(cert, authorize?: false) do
        {:ok, _} ->
          # Clean up certificate files from disk
          ReactiveProxy.SSL.CertificateManager.delete_tenant_certificate(
            socket.assigns.current_tenant.id,
            cert.id
          )

          # Remove certificate from assigns
          updated_certificates =
            socket.assigns.certificates
            |> Enum.filter(fn c -> c.id != cert.id end)

          has_more = length(updated_certificates) > 0

          socket =
            socket
            |> assign(:certificates, updated_certificates)
            |> assign(:has_certificates, has_more)
            |> put_flash(:info, "Certificate deleted")

          {:noreply, socket}

        {:error, _} ->
          socket = put_flash(socket, :error, "Failed to delete certificate")
          {:noreply, socket}
      end
    else
      {:noreply, put_flash(socket, :error, "Certificate not found")}
    end
  end

  def handle_event("download", %{"id" => id}, socket) do
    cert = Enum.find(socket.assigns.certificates, &(&1.id == id))

    if cert && cert.ca_cert_pem do
      # Base64 encode the certificate content for the DownloadHook
      content_base64 = Base.encode64(cert.ca_cert_pem)

      # Push download event matching DownloadHook expectations
      socket =
        socket
        |> push_event("download", %{
          content: content_base64,
          filename: "#{cert.name |> String.replace(" ", "_") |> String.downcase()}_ca.crt",
          content_type: "application/x-x509-ca-cert"
        })

      {:noreply, socket}
    else
      socket = put_flash(socket, :error, "Certificate not found")
      {:noreply, socket}
    end
  end

  # Private functions

  defp get_current_tenant(user) do
    # Check if user has current_tenant_id set
    tenant_id = user.current_tenant_id || get_first_tenant_id(user)

    if tenant_id do
      case Ash.get(ReactiveProxy.Accounts.Tenant, tenant_id, authorize?: false) do
        {:ok, tenant} -> tenant
        _ -> nil
      end
    else
      nil
    end
  end

  defp get_first_tenant_id(user) do
    case Ash.Query.for_read(ReactiveProxy.Accounts.UserTenantMembership, :read)
         |> Ash.Query.filter(user_id == ^user.id)
         |> Ash.Query.limit(1)
         |> Ash.read(authorize?: false) do
      {:ok, [membership | _]} -> membership.tenant_id
      _ -> nil
    end
  end

  defp get_user_membership(_user, nil), do: nil

  defp get_user_membership(user, tenant) do
    case Ash.Query.for_read(ReactiveProxy.Accounts.UserTenantMembership, :read)
         |> Ash.Query.filter(user_id == ^user.id and tenant_id == ^tenant.id)
         |> Ash.read(authorize?: false) do
      {:ok, [membership | _]} -> membership
      _ -> nil
    end
  end

  defp can_manage_certificates?(nil), do: false
  defp can_manage_certificates?(%{role: :tenant_admin}), do: true
  defp can_manage_certificates?(_), do: false

  # Also check for super admin
  defp can_manage_certificates_with_user?(user, membership) do
    (user && user.is_super_admin) || can_manage_certificates?(membership)
  end

  defp load_tenant_certificates(tenant_id) do
    query =
      TenantCertificate
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(tenant_id: tenant_id)
      |> Ash.Query.sort(inserted_at: :desc)

    case Ash.read(query, authorize?: false) do
      {:ok, certs} -> certs
      _ -> []
    end
  end

  defp default_generate_params do
    %{
      "organization" => "",
      "country" => "US",
      "state" => "CA",
      "city" => "San Francisco",
      "validity_days" => "365",
      "key_size" => "2048"
    }
  end

  defp generate_and_save_certificate(params, tenant_id) do
    # Generate the certificate
    gen_params = %{
      organization: params["organization"],
      common_name: params["common_name"] || "#{params["organization"]} Root CA",
      country: params["country"],
      state: params["state"],
      city: params["city"],
      validity_days: String.to_integer(params["validity_days"]),
      key_size: String.to_integer(params["key_size"])
    }

    Logger.info("Generating certificate with params: #{inspect(gen_params)}")

    case CertificateHelper.generate_ca_certificate(gen_params) do
      {:ok, %{cert_pem: cert_pem, key_pem: key_pem, metadata: metadata}} ->
        Logger.info("Certificate generated, encrypting key...")
        # Encrypt the private key
        encrypted_key = CertificateHelper.encrypt_private_key(key_pem, tenant_id)

        # Save to database
        TenantCertificate.create(
          %{
            tenant_id: tenant_id,
            name: params["name"],
            description: params["description"],
            cert_type: :generated,
            ca_cert_pem: cert_pem,
            ca_key_pem_encrypted: encrypted_key,
            organization: params["organization"],
            common_name: gen_params.common_name,
            country: params["country"],
            state: params["state"],
            city: params["city"],
            validity_days: gen_params.validity_days,
            key_size: gen_params.key_size,
            subject_info: metadata.subject_info,
            issuer_info: metadata.issuer_info,
            valid_from: metadata.valid_from,
            valid_until: metadata.valid_until,
            fingerprint: metadata.fingerprint,
            serial_number: metadata.serial_number
          },
          authorize?: false
        )

      error ->
        error
    end
  end

  defp upload_and_save_certificate(params, tenant_id) do
    cert_pem = params["cert_pem"]
    key_pem = params["key_pem"]

    # Validate the certificate and key
    case CertificateHelper.validate_certificate_pair(cert_pem, key_pem) do
      {:ok, metadata} ->
        # Encrypt the private key
        encrypted_key = CertificateHelper.encrypt_private_key(key_pem, tenant_id)

        # Save to database
        TenantCertificate.create(
          %{
            tenant_id: tenant_id,
            name: params["name"],
            description: params["description"],
            cert_type: :uploaded,
            ca_cert_pem: cert_pem,
            ca_key_pem_encrypted: encrypted_key,
            subject_info: metadata.subject_info,
            issuer_info: metadata.issuer_info,
            valid_from: metadata.valid_from,
            valid_until: metadata.valid_until,
            fingerprint: metadata.fingerprint,
            serial_number: metadata.serial_number
          },
          authorize?: false
        )

      error ->
        error
    end
  end

  defp format_date(nil), do: "-"

  defp format_date(date) do
    Calendar.strftime(date, "%B %d, %Y")
  end

  defp load_user_tenants(user_id) do
    query =
      ReactiveProxy.Accounts.UserTenantMembership
      |> Ash.Query.filter(user_id: user_id)
      |> Ash.Query.load([:tenant])

    case Ash.read(query, authorize?: false) do
      {:ok, memberships} ->
        Enum.map(memberships, fn m ->
          %{
            id: m.tenant.id,
            name: m.tenant.name,
            role: m.role
          }
        end)

      _ ->
        []
    end
  end
end
