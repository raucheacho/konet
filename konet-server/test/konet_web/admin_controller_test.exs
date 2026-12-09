defmodule KonetWeb.AdminControllerTest do
  use ExUnit.Case, async: false

  import Plug.Conn
  import Phoenix.ConnTest

  @endpoint KonetWeb.Endpoint

  defp service_conn do
    {:ok, key} = Konet.Auth.sign(%{"role" => "service"})

    build_conn()
    |> put_req_header("authorization", "Bearer " <> key)
    |> put_req_header("content-type", "application/json")
  end

  describe "POST /api/broadcast" do
    test "a complete request is broadcast to the room" do
      KonetWeb.Endpoint.subscribe("room:http-test")

      conn =
        post(service_conn(), "/api/broadcast", %{
          "channel" => "http-test",
          "event" => "notice",
          "payload" => %{"text" => "hi"}
        })

      assert %{"ok" => true, "channel" => "http-test"} = json_response(conn, 200)
      assert_receive %Phoenix.Socket.Broadcast{event: "notice", payload: %{"text" => "hi"}}
    end

    # Phoenix used to answer a missing field with an HTML 400 (no matching
    # action clause) that named nothing.
    test "a missing field is a JSON 400 that names it" do
      conn = post(service_conn(), "/api/broadcast", %{"event" => "e", "payload" => %{}})
      assert %{"error" => "channel is required" <> _} = json_response(conn, 400)

      conn = post(service_conn(), "/api/broadcast", %{"channel" => "c", "payload" => %{}})
      assert %{"error" => "event is required" <> _} = json_response(conn, 400)

      conn = post(service_conn(), "/api/broadcast", %{"channel" => "c", "event" => "e"})
      assert %{"error" => "payload is required"} = json_response(conn, 400)
    end

    test "the key is checked before the parameters" do
      conn = post(build_conn(), "/api/broadcast", %{})
      assert %{"error" => _} = json_response(conn, 401)
    end
  end
end
