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

  test "GET /metrics exposes refusals and a cumulative duration histogram" do
    Konet.Metrics.refused(:join, "topic_full")

    for ms <- [0, 3, 5_000] do
      duration = System.convert_time_unit(ms, :millisecond, :native)
      Konet.Metrics.message_handled([], %{duration: duration}, %{params: %{}}, nil)
    end

    body = service_conn() |> get("/metrics") |> response(200)
    assert body =~ ~r/konet_refusals_total{on="join",reason="topic_full"} [1-9]/

    count = fn le ->
      [_, n] = Regex.run(~r/_bucket{kind="message",le="#{Regex.escape(le)}"} (\d+)/, body)
      String.to_integer(n)
    end

    assert count.("0.0025") < count.("0.005")
    assert count.("1.0") < count.("+Inf")
    assert body =~ ~s(konet_message_duration_seconds_count{kind="message"} #{count.("+Inf")})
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

      conn =
        post(service_conn(), "/api/broadcast", %{"channel" => "c", "event" => "e", "payload" => 5})

      assert %{"error" => "payload must be a JSON object"} = json_response(conn, 400)
    end

    test "a name reserved by Konet is a 400" do
      params = %{"channel" => "c", "event" => "konet:floor", "payload" => %{}}
      conn = post(service_conn(), "/api/broadcast", params)
      assert %{"error" => "event is a name reserved" <> _} = json_response(conn, 400)
    end

    test "a payload over the limit is a 413 that names it" do
      Application.put_env(:konet, :max_message_bytes, 50)
      on_exit(fn -> Application.delete_env(:konet, :max_message_bytes) end)
      payload = %{"x" => String.duplicate("x", 50)}

      conn =
        post(service_conn(), "/api/broadcast", %{
          "channel" => "c",
          "event" => "e",
          "payload" => payload
        })

      assert %{"error" => "payload is over the 50 bytes" <> _} = json_response(conn, 413)
    end

    test "the key is checked before the parameters" do
      conn = post(build_conn(), "/api/broadcast", %{})
      assert %{"error" => _} = json_response(conn, 401)
    end
  end
end
