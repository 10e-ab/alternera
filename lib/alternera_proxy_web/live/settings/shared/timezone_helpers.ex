defmodule AlterneraProxyWeb.Settings.Shared.TimezoneHelpers do
  @moduledoc """
  Timezone selection helpers for Settings.
  """

  # Static timezone options - compiled once, shared across all processes
  @timezone_options [
    # UTC
    {"UTC", "UTC"},

    # US & Canada
    {"US/Eastern", "US/Eastern (New York)"},
    {"US/Central", "US/Central (Chicago)"},
    {"US/Mountain", "US/Mountain (Denver)"},
    {"US/Pacific", "US/Pacific (Los Angeles)"},
    {"US/Alaska", "US/Alaska"},
    {"US/Hawaii", "US/Hawaii"},
    {"Canada/Atlantic", "Canada/Atlantic (Halifax)"},
    {"Canada/Newfoundland", "Canada/Newfoundland"},

    # Europe
    {"Europe/London", "Europe/London (GMT)"},
    {"Europe/Dublin", "Europe/Dublin"},
    {"Europe/Paris", "Europe/Paris (CET)"},
    {"Europe/Berlin", "Europe/Berlin"},
    {"Europe/Rome", "Europe/Rome"},
    {"Europe/Madrid", "Europe/Madrid"},
    {"Europe/Amsterdam", "Europe/Amsterdam"},
    {"Europe/Brussels", "Europe/Brussels"},
    {"Europe/Vienna", "Europe/Vienna"},
    {"Europe/Stockholm", "Europe/Stockholm"},
    {"Europe/Copenhagen", "Europe/Copenhagen"},
    {"Europe/Oslo", "Europe/Oslo"},
    {"Europe/Helsinki", "Europe/Helsinki"},
    {"Europe/Athens", "Europe/Athens"},
    {"Europe/Istanbul", "Europe/Istanbul"},
    {"Europe/Moscow", "Europe/Moscow"},
    {"Europe/Warsaw", "Europe/Warsaw"},
    {"Europe/Prague", "Europe/Prague"},
    {"Europe/Budapest", "Europe/Budapest"},
    {"Europe/Lisbon", "Europe/Lisbon"},
    {"Europe/Zurich", "Europe/Zurich"},

    # Asia
    {"Asia/Tokyo", "Asia/Tokyo (JST)"},
    {"Asia/Shanghai", "Asia/Shanghai (CST)"},
    {"Asia/Hong_Kong", "Asia/Hong Kong"},
    {"Asia/Singapore", "Asia/Singapore"},
    {"Asia/Seoul", "Asia/Seoul"},
    {"Asia/Taipei", "Asia/Taipei"},
    {"Asia/Bangkok", "Asia/Bangkok"},
    {"Asia/Jakarta", "Asia/Jakarta"},
    {"Asia/Manila", "Asia/Manila"},
    {"Asia/Kuala_Lumpur", "Asia/Kuala Lumpur"},
    {"Asia/Dubai", "Asia/Dubai (GST)"},
    {"Asia/Jerusalem", "Asia/Jerusalem"},
    {"Asia/Kolkata", "Asia/Kolkata (IST)"},
    {"Asia/Karachi", "Asia/Karachi"},
    {"Asia/Tehran", "Asia/Tehran"},
    {"Asia/Baghdad", "Asia/Baghdad"},
    {"Asia/Riyadh", "Asia/Riyadh"},

    # Australia & Pacific
    {"Australia/Sydney", "Australia/Sydney (AEDT)"},
    {"Australia/Melbourne", "Australia/Melbourne"},
    {"Australia/Brisbane", "Australia/Brisbane"},
    {"Australia/Perth", "Australia/Perth (AWST)"},
    {"Australia/Adelaide", "Australia/Adelaide"},
    {"Australia/Darwin", "Australia/Darwin"},
    {"Australia/Hobart", "Australia/Hobart"},
    {"Pacific/Auckland", "Pacific/Auckland (NZDT)"},
    {"Pacific/Fiji", "Pacific/Fiji"},
    {"Pacific/Guam", "Pacific/Guam"},
    {"Pacific/Honolulu", "Pacific/Honolulu"},

    # South America
    {"America/Sao_Paulo", "America/São Paulo (BRT)"},
    {"America/Buenos_Aires", "America/Buenos Aires"},
    {"America/Santiago", "America/Santiago"},
    {"America/Lima", "America/Lima"},
    {"America/Bogota", "America/Bogotá"},
    {"America/Caracas", "America/Caracas"},
    {"America/La_Paz", "America/La Paz"},
    {"America/Montevideo", "America/Montevideo"},

    # Central America & Caribbean
    {"America/Mexico_City", "America/Mexico City"},
    {"America/Cancun", "America/Cancún"},
    {"America/Guatemala", "America/Guatemala"},
    {"America/Costa_Rica", "America/Costa Rica"},
    {"America/Panama", "America/Panama"},
    {"America/Havana", "America/Havana"},
    {"America/Jamaica", "America/Jamaica"},

    # Africa
    {"Africa/Cairo", "Africa/Cairo (EET)"},
    {"Africa/Johannesburg", "Africa/Johannesburg"},
    {"Africa/Lagos", "Africa/Lagos"},
    {"Africa/Nairobi", "Africa/Nairobi"},
    {"Africa/Casablanca", "Africa/Casablanca"},
    {"Africa/Algiers", "Africa/Algiers"},
    {"Africa/Tunis", "Africa/Tunis"}
  ]

  @doc """
  Returns a list of common timezone options for selection.
  Each tuple contains {value, label}.
  """
  def get_timezone_options, do: @timezone_options

  @doc """
  The zone `user` reads times in: the one set in their user settings, or
  UTC for a user who set none (or no user at all).
  """
  @spec user_timezone(map() | nil) :: String.t()
  def user_timezone(%{timezone: zone}) when is_binary(zone) and zone != "", do: zone
  def user_timezone(_user), do: "UTC"
end
