defmodule SheetfolioWeb.SessionController do
  use SheetfolioWeb, :controller

  alias Sheetfolio.{LoginCodes, LoginThrottle, TelegramClient}
  alias SheetfolioWeb.LoginSession

  def new(conn, _params) do
    render(conn, :new, error: nil)
  end

  def create(conn, %{"password" => password}) do
    address = client_address(conn)

    if LoginThrottle.allowed?(address) do
      check_password(conn, password, address)
    else
      too_many_attempts(conn)
    end
  end

  def code(conn, _params) do
    if get_session(conn, :login_challenge) do
      render(conn, :code, error: nil)
    else
      redirect(conn, to: "/login")
    end
  end

  def verify(conn, %{"code" => code}) do
    address = client_address(conn)

    if LoginThrottle.allowed?(address) do
      result = LoginCodes.check(get_session(conn, :login_challenge), String.trim(code))
      finish(conn, result, address)
    else
      too_many_attempts(conn)
    end
  end

  def delete(conn, _params) do
    conn
    |> configure_session(drop: true)
    |> redirect(to: "/login")
  end

  # The failures on record are only cleared once both steps are passed, so
  # knowing the password doesn't buy unlimited guesses at the code.
  defp check_password(conn, password, address) do
    expected = Application.fetch_env!(:sheetfolio, :app_password)

    if Plug.Crypto.secure_compare(password, expected) do
      second_step(conn, TelegramClient.configured?(), address)
    else
      LoginThrottle.failed(address)
      render(conn, :new, error: "Invalid password")
    end
  end

  # Only outside production, which refuses to boot without Telegram.
  defp second_step(conn, false, address), do: finish(conn, :ok, address)
  defp second_step(conn, true, _address), do: send_code(conn, LoginCodes.issue())

  defp send_code(conn, :too_many), do: too_many_attempts(conn)

  defp send_code(conn, {:ok, id, code}) do
    case TelegramClient.send_message(message(code)) do
      :ok ->
        conn
        |> configure_session(renew: true)
        |> put_session(:login_challenge, id)
        |> redirect(to: "/login/code")

      :error ->
        conn
        |> put_status(:bad_gateway)
        |> render(:new, error: "Couldn't send the code. Try again later.")
    end
  end

  defp message(code) do
    "Sheetfolio login code: #{code}\nIt works once, for 5 minutes. " <>
      "If you aren't logging in, someone has your password: change it."
  end

  defp finish(conn, :ok, address) do
    LoginThrottle.succeeded(address)

    conn
    |> LoginSession.log_in()
    |> redirect(to: "/")
  end

  defp finish(conn, :wrong, address) do
    LoginThrottle.failed(address)
    render(conn, :code, error: "Invalid code")
  end

  defp finish(conn, :gone, _address) do
    conn
    |> delete_session(:login_challenge)
    |> render(:new, error: "That code is no longer valid. Log in again for a new one.")
  end

  defp too_many_attempts(conn) do
    conn
    |> put_status(:too_many_requests)
    |> render(:new, error: "Too many attempts. Try again later.")
  end

  # Fly's proxy sits in front of the app, so remote_ip is the same for every
  # visitor. It sets this header itself and overwrites any value a client sends.
  defp client_address(conn) do
    case get_req_header(conn, "fly-client-ip") do
      [address | _] -> address
      [] -> conn.remote_ip |> :inet.ntoa() |> to_string()
    end
  end
end
