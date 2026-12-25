defmodule Helyx.Hub.SubscriptionsTest do
  # Event subscriptions of a Hub (`docs/features/hub.md`, decision 17):
  # API and wire, secret once, caps, and access. Webhook endpoint is in `webhook_test.exs`.
  use ExUnit.Case, async: true

  import Helyx.Test.HubWake, only: [serve: 1, user: 2, start: 1]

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
      {ann, ann_socket} = user(context, "ann")
      session = start(ann_socket)
      {:ok, created} = Hub.subscribe(context.hub, ann, Map.put(template(), "session", session))

      assert %{secret: secret, path: path, subscription: sub} = created
      assert byte_size(secret) == 43
      assert path == "/hooks/" <> sub.id
      assert {sub.session, sub.label} == {session, "github"}

      {:ok, [listed]} = Hub.subscriptions(context.hub, ann, nil)
      assert listed.id == sub.id
      refute Map.has_key?(listed, :secret)

      {_bob, socket} = user(context, "bob")
      bob_session = start(socket)

      assert %{"result" => %{"secret" => wire_secret, "path" => wire_path}} =
               sub_req(socket, "create", %{"session" => bob_session, "prompt" => "{{payload}}"})

      assert byte_size(wire_secret) == 43
      assert wire_path =~ "/hooks/"

      assert %{"result" => %{"subscriptions" => [%{"id" => id} = item]}} = sub_req(socket, "list")
      refute Map.has_key?(item, "secret")
      assert %{"result" => %{}} = sub_req(socket, "delete", %{"subscription" => id})
      assert %{"result" => %{"subscriptions" => []}} = sub_req(socket, "list")
      assert outcome(sub_req(socket, "delete", %{"subscription" => id})) == "unknown_subscription"

      for _ <- 1..16, do: assert(outcome(create(socket, bob_session)) == :ok)
      assert outcome(create(socket, bob_session)) == "too_many_event_subscriptions"
      assert outcome(create(socket, start(socket))) == :ok
    end

    test "template and label bounds: one placeholder, 1..16,384 bytes, label 0..64", context do
      {_ann, socket} = user(context, "ann")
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
    end

    test "a session of another user: refused as missing, forbidden when shared", context do
      {_ann, ann} = user(context, "ann")
      {_bob, bob} = user(context, "bob")
      private = start(ann)
      shared = start(ann)

      %{"ok" => true} =
        req(ann, "hub.records.update", %{"session" => shared, "visibility" => "hub"})

      assert create(bob, private)["error"] == create(bob, @missing)["error"]
      assert outcome(create(bob, private)) == "session_not_found"

      assert sub_req(bob, "list", %{"session" => private})["error"] ==
               sub_req(bob, "list", %{"session" => @missing})["error"]

      assert outcome(create(bob, shared)) == "forbidden"

      assert %{"result" => %{"subscriptions" => []}} =
               sub_req(bob, "list", %{"session" => shared})

      %{"result" => %{"subscription" => %{"id" => id}}} = create(ann, private)
      assert outcome(sub_req(bob, "delete", %{"subscription" => id})) == "unknown_subscription"
      assert outcome(create(bob, private, %{"prompt" => "no placeholder"})) == "bad_params"
      assert outcome(create(bob, @missing, %{"prompt" => "no placeholder"})) == "bad_params"
    end

    test "Hub API subscribe/subscriptions/unsubscribe rules and exit timeout", context do
      {:ok, session} = Helyx.Sessions.start(context.core, cwd: File.cwd!(), model: "fake/echo")
      params = Map.put(template(), "session", session.id)

      assert {:ok, %{subscription: %{session: session_id, pending: false}, secret: secret}} =
               Hub.subscribe(context.hub, context.owner, params)

      assert session_id == session.id
      assert byte_size(secret) == 43

      {:ok, %{id: ann}} = Hub.add_user(context.hub, "ann")
      assert Hub.subscribe(context.hub, ann, params) == {:error, :session_not_found}
      assert Hub.subscribe(context.hub, "nobody", params) == {:error, :unknown_user}

      assert Hub.subscribe(context.hub, context.owner, %{params | "prompt" => "x"}) ==
               {:error, :bad_params}

      assert Hub.unsubscribe(context.hub, ann, @missing) == {:error, :unknown_subscription}

      :ok = stop_supervised(Helyx.Transport.WebSocket)
      :ok = stop_supervised(:hub)
      assert Hub.subscribe(context.hub, "anyone", params) == {:error, :timeout}
      assert Hub.subscriptions(context.hub, "anyone", nil) == {:error, :timeout}
      assert Hub.unsubscribe(context.hub, "anyone", @missing) == {:error, :timeout}
    end
  end

  test "the store counts 256 subscriptions of a user across sessions", %{tmp_dir: dir} do
    {:ok, db} = SQLite.open(path: Path.join(dir, "helyx.db"))
    :ok = SQLite.add_user(db, %{id: "u1", name: "u", created_at: 1}, 64, :infinity)

    base = %{
      owner: "u1",
      template: "{{payload}}",
      label: "",
      last_at: nil,
      last_outcome: nil,
      token_id: ""
    }

    row = fn n ->
      Map.merge(base, %{id: "s#{n}", session_id: "session#{n}", secret: "sec#{n}", created_at: n})
    end

    for n <- 1..2, do: :ok = SQLite.put_subscription(db, row.(n), 16, 2, :infinity)

    assert SQLite.put_subscription(db, row.(3), 16, 2, :infinity) ==
             {:error, :too_many_event_subscriptions}

    :ok = SQLite.close(db)
  end
end
