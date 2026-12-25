defmodule Helyx.Hub.SubscriptionsTest do
  # Event subscriptions of a Hub (`docs/features/hub.md`, decision 17):
  # API and wire, secret once, and caps. Webhook endpoint is in `webhook_test.exs`.
  use ExUnit.Case, async: true

  import Helyx.Test.HubWake, only: [open: 1, serve: 1, start: 1]

  alias Helyx.Hub
  alias Helyx.Hub.Store.SQLite
  alias Helyx.Test.WireClient, as: Client

  @moduletag :tmp_dir

  @missing "AAAAAAAAAAAA"
  @max_template 16_384

  defp template, do: %{"prompt" => "A webhook said: {{payload}}", "label" => "github"}
  defp req(socket, op, params), do: Client.request(socket, "r", op, params)
  defp sub_req(socket, op, params \\ %{}), do: req(socket, "hub.subscriptions." <> op, params)

  defp create(socket, session, fields \\ %{}) do
    params = template() |> Map.put("session", session) |> Map.merge(fields)
    sub_req(socket, "create", params)
  end

  defp outcome(%{"ok" => true}), do: :ok
  defp outcome(%{"error" => %{"code" => code}}), do: code

  describe "Hub subscriptions" do
    setup context, do: serve(context)

    test "create returns secret once, lists omit it, delete ends it, and cap is 16/session",
         context do
      socket = open(context)
      session = start(socket)
      {:ok, created} = Hub.subscribe(context.hub, Map.put(template(), "session", session))

      assert %{secret: secret, path: path, subscription: sub} = created
      assert byte_size(secret) == 43
      assert path == "/hooks/" <> sub.id
      assert {sub.session, sub.label} == {session, "github"}

      {:ok, [listed]} = Hub.subscriptions(context.hub, nil)
      assert listed.id == sub.id
      refute Map.has_key?(listed, :secret)
      :ok = Hub.unsubscribe(context.hub, sub.id)

      session2 = start(socket)

      assert %{"result" => %{"secret" => wire_secret, "path" => wire_path}} =
               sub_req(socket, "create", %{"session" => session2, "prompt" => "{{payload}}"})

      assert byte_size(wire_secret) == 43
      assert wire_path =~ "/hooks/"

      assert %{"result" => %{"subscriptions" => [%{"id" => id} = item]}} = sub_req(socket, "list")
      refute Map.has_key?(item, "secret")
      assert %{"result" => %{}} = sub_req(socket, "delete", %{"subscription" => id})
      assert %{"result" => %{"subscriptions" => []}} = sub_req(socket, "list")
      assert outcome(sub_req(socket, "delete", %{"subscription" => id})) == "unknown_subscription"

      for _ <- 1..16, do: assert(outcome(create(socket, session2)) == :ok)
      assert outcome(create(socket, session2)) == "too_many_event_subscriptions"
      assert outcome(create(socket, start(socket))) == :ok
    end

    test "template and label bounds: one placeholder, 1..16,384 bytes, label 0..64", context do
      socket = open(context)
      session = start(socket)
      p = &String.duplicate("p", &1)
      l = &String.duplicate("l", &1)
      bad = "bad_params"
      large = "text_too_large"

      cases = [
        {"bare placeholder", %{"prompt" => "{{payload}}"}, :ok},
        {"max ascii prompt", %{"prompt" => p.(@max_template - 12) <> "{{payload}}"}, :ok},
        {"max multibyte prompt", %{"prompt" => p.(@max_template - 15) <> "é{{payload}}"}, :ok},
        {"empty label", %{"label" => ""}, :ok},
        {"max label", %{"label" => l.(64)}, :ok},
        {"empty prompt", %{"prompt" => ""}, bad},
        {"no placeholder", %{"prompt" => "no placeholder"}, bad},
        {"two placeholders", %{"prompt" => "{{payload}}{{payload}}"}, bad},
        {"non-string prompt", %{"prompt" => 7}, bad},
        {"label over 64", %{"label" => l.(65)}, bad},
        {"label newline", %{"label" => "line\nbreak"}, bad},
        {"non-string label", %{"label" => 7}, bad},
        {"extra param", %{"extra" => 1}, bad},
        {"prompt over max", %{"prompt" => p.(@max_template + 1) <> "{{payload}}"}, large},
        {"multibyte over max", %{"prompt" => p.(@max_template - 1) <> "é{{payload}}"}, large}
      ]

      for {label, fields, expected} <- cases do
        assert outcome(create(socket, session, fields)) == expected, label
      end

      assert outcome(create(socket, @missing)) == "session_not_found"
      assert outcome(sub_req(socket, "list", %{"session" => @missing})) == "session_not_found"
    end

    test "Hub API subscribe/subscriptions/unsubscribe rules and exit timeout", context do
      {:ok, session} = Helyx.Sessions.start(context.core, cwd: File.cwd!(), model: "fake/echo")
      params = Map.put(template(), "session", session.id)

      assert {:ok, %{subscription: %{session: session_id, pending: false}, secret: secret}} =
               Hub.subscribe(context.hub, params)

      assert session_id == session.id
      assert byte_size(secret) == 43

      assert Hub.subscribe(context.hub, %{params | "session" => @missing}) ==
               {:error, :session_not_found}

      assert Hub.subscribe(context.hub, %{params | "prompt" => "x"}) == {:error, :bad_params}
      assert Hub.unsubscribe(context.hub, @missing) == {:error, :unknown_subscription}

      :ok = stop_supervised(Helyx.Transport.WebSocket)
      :ok = stop_supervised(:hub)
      assert Hub.subscribe(context.hub, params) == {:error, :timeout}
      assert Hub.subscriptions(context.hub, nil) == {:error, :timeout}
      assert Hub.unsubscribe(context.hub, @missing) == {:error, :timeout}
    end
  end

  test "the store enforces the total subscription cap across sessions", %{tmp_dir: dir} do
    store = start_supervised!({Helyx.Store, dir: dir}, id: :sub_store)
    :ok = SQLite.init(store)

    base = %{template: "{{payload}}", label: "", last_at: nil, last_outcome: nil}

    row = fn n ->
      Map.merge(base, %{id: "s#{n}", session_id: "session#{n}", secret: "sec#{n}", created_at: n})
    end

    for n <- 1..2, do: :ok = SQLite.put_subscription(store, row.(n), 16, 2, :infinity)

    assert SQLite.put_subscription(store, row.(3), 16, 2, :infinity) ==
             {:error, :too_many_event_subscriptions}
  end
end
