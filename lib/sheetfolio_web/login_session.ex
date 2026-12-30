defmodule SheetfolioWeb.LoginSession do
  @moduledoc """
  Whether a session is logged in, and still recent enough. The cookie's
  `max_age` is only a hint to the browser, so a copied cookie would otherwise
  work forever. Sessions without a login time count as logged out.
  """
  import Plug.Conn

  @max_age_seconds 90 * 24 * 60 * 60

  def max_age, do: @max_age_seconds

  def log_in(conn) do
    conn
    |> configure_session(renew: true)
    |> delete_session(:login_challenge)
    |> put_session(:authenticated, true)
    |> put_session(:authenticated_at, System.system_time(:second))
  end

  def valid?(session, now \\ System.system_time(:second))

  def valid?(%{"authenticated" => true, "authenticated_at" => at}, now) when is_integer(at) do
    now - at < @max_age_seconds
  end

  def valid?(_session, _now), do: false

  # LiveView sockets mount without going through AuthPlug.
  def on_mount(:default, _params, session, socket) do
    if valid?(session) do
      {:cont, socket}
    else
      {:halt, Phoenix.LiveView.redirect(socket, to: "/login")}
    end
  end
end
