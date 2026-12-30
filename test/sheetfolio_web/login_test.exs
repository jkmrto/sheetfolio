defmodule SheetfolioWeb.LoginTest do
  # Sets application env and starts named processes, so not async.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Plug.Conn

  alias SheetfolioWeb.{AuthPlug, LoginSession}

  @endpoint SheetfolioWeb.Endpoint
  @day 24 * 60 * 60

  setup do
    put_env(:app_password, "s3cret")
    put_env(:telegram, %{token: "bot-token", chat_id: "42"})
    put_env(:telegram_req_options, plug: {Req.Test, __MODULE__})

    start_supervised!(Sheetfolio.LoginThrottle)
    start_supervised!(Sheetfolio.LoginCodes)
    start_supervised!(@endpoint)

    owner = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = read_body(conn)
      send(owner, {:telegram, conn.request_path, Jason.decode!(body)})
      Req.Test.json(conn, %{ok: true})
    end)

    :ok
  end

  defp put_env(key, value) do
    previous = Application.get_env(:sheetfolio, key)
    Application.put_env(:sheetfolio, key, value)
    on_exit(fn -> Application.put_env(:sheetfolio, key, previous) end)
  end

  defp sent_code do
    assert_received {:telegram, "/botbot-token/sendMessage", %{"chat_id" => "42", "text" => text}}
    [code] = Regex.run(~r/\d{6}/, text)
    code
  end

  defp logged_in?(conn), do: LoginSession.valid?(get_session(conn))

  test "a login needs the password and then the code" do
    conn = post(build_conn(), "/login", password: "s3cret")
    assert redirected_to(conn) == "/login/code"
    refute logged_in?(conn)
    code = sent_code()

    conn = get(conn, "/login/code")
    assert html_response(conn, 200) =~ "Enter code"

    conn = post(conn, "/login/code", code: " #{code} ")
    assert redirected_to(conn) == "/"
    assert logged_in?(conn)
  end

  test "logging out ends the session" do
    conn =
      build_conn()
      |> init_test_session(authenticated: true, authenticated_at: System.system_time(:second))
      |> post("/logout")

    assert redirected_to(conn) == "/login"
    assert conn |> get("/control") |> redirected_to() == "/login"
  end

  test "a wrong password sends nothing" do
    conn = post(build_conn(), "/login", password: "nope")
    assert html_response(conn, 200) =~ "Invalid password"
    refute_received {:telegram, _, _}
  end

  test "a wrong code doesn't log in" do
    conn = post(build_conn(), "/login", password: "s3cret")
    wrong = if sent_code() == "000000", do: "111111", else: "000000"

    conn = post(conn, "/login/code", code: wrong)
    assert html_response(conn, 200) =~ "Invalid code"
    refute logged_in?(conn)
  end

  test "a code is useless in a browser that didn't enter the password" do
    post(build_conn(), "/login", password: "s3cret")
    conn = post(build_conn(), "/login/code", code: sent_code())
    refute logged_in?(conn)

    assert build_conn() |> get("/login/code") |> redirected_to() == "/login"
  end

  @tag :capture_log
  test "a failed delivery doesn't log in" do
    Req.Test.stub(__MODULE__, &send_resp(&1, 401, "{}"))
    conn = post(build_conn(), "/login", password: "s3cret")
    assert html_response(conn, 502) =~ "send the code"
    refute logged_in?(conn)
  end

  test "sessions expire after 90 days, and ones without a login time are refused" do
    now = System.system_time(:second)

    refused = fn session ->
      build_conn() |> init_test_session(session) |> AuthPlug.call([]) |> Map.fetch!(:halted)
    end

    refute refused.(authenticated: true, authenticated_at: now - 89 * @day)
    assert refused.(authenticated: true, authenticated_at: now - 90 * @day)
    assert refused.(authenticated: true)
    assert refused.(%{})
  end

  test "LiveView mounts refuse an expired session" do
    socket = %Phoenix.LiveView.Socket{}
    now = System.system_time(:second)
    session = &%{"authenticated" => true, "authenticated_at" => &1}

    assert {:cont, _} = LoginSession.on_mount(:default, %{}, session.(now), socket)
    assert {:halt, _} = LoginSession.on_mount(:default, %{}, session.(now - 90 * @day), socket)
  end
end
