defmodule KonetWeb.StudioAuthControllerTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest

  @endpoint KonetWeb.Endpoint

  setup do
    Application.put_env(:konet, :studio_password, "first-password")

    on_exit(fn ->
      Application.put_env(:konet, :studio_password, nil)
      Application.delete_env(:konet, :rate_limit_login)
    end)
  end

  # Each test signs in from its own address, so the per-IP login budget of one
  # does not spill into another.
  defp from_ip(conn) do
    n = System.unique_integer([:positive])
    %{conn | remote_ip: {10, 9, rem(div(n, 250), 250), rem(n, 250) + 1}}
  end

  defp sign_in(conn, password) do
    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> Plug.Conn.put_private(:plug_skip_csrf_protection, true)
    |> post("/studio/login", %{"password" => password})
  end

  test "a signed-in session reaches the Studio" do
    conn = build_conn() |> from_ip() |> sign_in("first-password")
    assert redirected_to(conn) == "/studio"

    conn = conn |> recycle() |> get("/studio/channels")
    assert html_response(conn, 200)
  end

  # The session used to hold a bare flag, valid until SECRET_KEY_BASE changed:
  # changing the password signed nobody out.
  test "changing the password signs open sessions out" do
    conn = build_conn() |> from_ip() |> sign_in("first-password")
    assert redirected_to(conn) == "/studio"

    Application.put_env(:konet, :studio_password, "second-password")

    conn = conn |> recycle() |> get("/studio/channels")
    assert redirected_to(conn) == "/studio/login"
  end

  test "the session does not carry the password" do
    conn = build_conn() |> from_ip() |> sign_in("first-password")
    token = Plug.Conn.get_session(conn, :studio_session)

    assert is_binary(token)
    refute token =~ "first-password"
  end

  test "sign-in attempts are limited per IP" do
    Application.put_env(:konet, :rate_limit_login, 2)
    base = build_conn() |> from_ip()

    assert sign_in(base, "wrong").status == 401
    assert sign_in(base, "wrong").status == 401
    # Over the limit, even the right password is refused.
    assert sign_in(base, "first-password").status == 429
  end
end
