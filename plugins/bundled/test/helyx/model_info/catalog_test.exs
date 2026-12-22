defmodule Helyx.ModelInfo.CatalogTest do
  # Not async: the refresh process has one registered name for the node and
  # tests modify the `:model_catalog` app env. No test hits models.dev.
  use ExUnit.Case, async: false

  alias Helyx.ModelInfo
  alias Helyx.ModelInfo.Catalog

  @moduletag :tmp_dir

  @max_bytes 16 * 1024 * 1024
  @day_s 86_400
  # Margin for both "no fetch occurs" and the fetch deadline (#709).
  @load_ms 300
  @model "gpt-test"
  @prices %{"input" => 2, "output" => 10.0, "cache_read" => 0.5}
  @good %{
    "openai" => %{
      "models" => %{@model => %{"limit" => %{"context" => 400_000}, "cost" => @prices}}
    }
  }
  @newer put_in(@good, ["openai", "models", @model, "limit", "context"], 1_000)
  @set %{input: 2, output: 10.0, cache_read: 0.5}

  setup %{tmp_dir: dir} do
    env = Application.get_env(:helyx_plugins, :model_catalog)
    on_exit(fn -> Application.put_env(:helyx_plugins, :model_catalog, env) end)
    on_exit(fn -> new_node(dir) end)
    env(dir, url: nil)
    %{cache: Path.join(dir, "models.dev.json"), marker: Path.join(dir, "models.dev.attempt")}
  end

  defp env(dir, opts), do: Application.put_env(:helyx_plugins, :model_catalog, [dir: dir] ++ opts)

  defp serve(dir, reply, opts \\ []) do
    test = self()

    plug = fn conn ->
      send(test, {:fetch, self(), conn})
      reply.(conn)
    end

    env(dir, [url: "http://models.test/api.json", req_options: [plug: plug]] ++ opts)
  end

  defp json(conn, status, body, headers \\ []) do
    conn
    |> Plug.Conn.merge_resp_headers(headers)
    |> Plug.Conn.send_resp(status, JSON.encode!(body))
  end

  defp await_refresh do
    assert_receive {:fetch, task, conn}
    await_end()
    {task, conn}
  end

  defp await_end do
    if pid = Process.whereis(Catalog) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, reason}
      assert reason in [:normal, :noproc]
    end
  end

  defp trigger_refresh(dir, cache, marker, reply, opts \\ []) do
    new_node(dir)
    seed(cache, @good)
    _ = File.rm(marker)
    serve(dir, reply, opts)
    assert window() == 400_000
    await_refresh()
  end

  defp new_node(dir), do: :persistent_term.erase({Catalog, dir})
  defp window, do: info(@model).context_window
  defp seed(cache, data), do: File.write!(cache, JSON.encode!(data))

  defp info(model) do
    {:ok, info} = Catalog.lookup("openai", model)
    info
  end

  defp snapshot do
    path = Application.app_dir(:helyx_plugins, "priv/models_dev.json")
    path |> File.read!() |> JSON.decode!()
  end

  describe "the source rule" do
    test "config wins whole over catalog, tiers parse, and 10^9 boundary passes Stream.check/1",
         %{cache: cache} do
      seed(cache, @good)
      ref = "codex/" <> @model
      whole = [context_window: 7, prices: [input: 1, output: 2]]

      for {label, prov, cat, model, cfg, expected} <- [
            {"catalog", "codex", "openai", @model, %{},
             %ModelInfo{context_window: 400_000, prices: @set}},
            {"whole prices", "codex", "openai", @model, %{ref => whole},
             %ModelInfo{context_window: 7, prices: %{input: 1, output: 2}}},
            {"window only", "codex", "openai", @model, %{ref => [context_window: 7]},
             %ModelInfo{context_window: 7, prices: @set}},
            {"unknown model", "codex", "openai", "other", %{}, %ModelInfo{}},
            {"nil catalog", "fake", nil, @model, %{}, %ModelInfo{}}
          ] do
        assert ModelInfo.lookup(prov, cat, model, cfg) == {:ok, expected}, label
      end

      dir = Path.dirname(cache)
      tier = %{"input" => 4, "output" => 20, "tier" => %{"type" => "context", "size" => 200_000}}
      new_node(dir)
      seed(cache, put_in(@good, ["openai", "models", @model, "cost", "tiers"], [tier]))
      assert info(@model).prices == Map.put(@set, :tiers, [{200_000, %{input: 4, output: 20}}])

      for {context, expected} <- [{1_000_000_000, 1_000_000_000}, {1_000_000_001, nil}] do
        new_node(dir)
        seed(cache, put_in(@good, ["openai", "models", @model, "limit", "context"], context))
        assert {:ok, found} = ModelInfo.lookup("codex", "openai", @model, %{})
        assert found.context_window == expected, "window=#{context}"

        usage = ModelInfo.price(%Helyx.Usage{input: 1_000_000_000, output: 1_000_000_000}, found)
        assert {usage.context_window, usage.cost_kind} == {expected, :list}, "usage=#{context}"
        event = {:done, %{stop_reason: :end_turn, usage: usage}}
        assert match?({:terminal, _}, Helyx.Session.Stream.check(event)), "stream=#{context}"
      end
    end

    test "validates :model_catalog app env on every lookup", %{tmp_dir: dir} do
      bad_keys = [
        dir: [nil, "", 5],
        url: ["", "ftp://x", "https://", "https://x/" <> <<255>>, 5],
        req_options: [nil, %{}, [1]],
        fetch_ms: [nil, 0, 86_400_001, 1.0, "1"],
        other: [1]
      ]

      for {key, values} <- bad_keys, val <- values do
        opts = Keyword.merge([dir: dir, url: nil], [{key, val}])
        Application.put_env(:helyx_plugins, :model_catalog, opts)
        actual = ModelInfo.lookup("codex", "openai", @model, %{})
        assert actual == {:error, {:bad_config, [:model_catalog, key]}}, "#{key}=#{inspect(val)}"
      end

      assert ModelInfo.lookup("fake", nil, @model, %{}) ==
               {:error, {:bad_config, [:model_catalog, :other]}}

      for bad_env <- [%{dir: dir}, [:dir]] do
        Application.put_env(:helyx_plugins, :model_catalog, bad_env)
        actual = ModelInfo.lookup("codex", "openai", @model, %{})
        assert actual == {:error, {:bad_config, [:model_catalog]}}, inspect(bad_env)
      end

      for good <- [
            [url: "https://models.dev/api.json", fetch_ms: 1, req_options: []],
            [url: nil, fetch_ms: 86_400_000]
          ] do
        env(dir, good ++ [url: nil])
        actual = ModelInfo.lookup("fake", nil, @model, %{})
        assert match?({:ok, %ModelInfo{}}, actual), inspect(good)
      end

      Application.delete_env(:helyx_plugins, :model_catalog)
      assert {:ok, %ModelInfo{}} = ModelInfo.lookup("fake", nil, @model, %{})
    end
  end

  describe "slim/1" do
    defp kept(entry),
      do: Catalog.slim(%{"openai" => %{"models" => %{"m" => entry}}})["openai"]["m"]

    test "filters bad catalogs/ids and validates window, prices, name, tiers, and json/1" do
      five = %{"limit" => %{"context" => 5}}
      long = String.duplicate("a", 256)
      wide = String.duplicate("é", 128)
      entry = %ModelInfo{context_window: 5}

      api = %{
        "openai" => %{"models" => %{"ok" => five, "bad" => 1}},
        "anthropic" => %{"models" => %{long => five, wide => five, (wide <> "é") => five}},
        "opencode-go" => %{"models" => %{(long <> "a") => five, "" => five}},
        "opencode" => %{"models" => %{"ok" => five}}
      }

      assert Catalog.slim(api) == %{
               "openai" => %{"ok" => entry},
               "anthropic" => %{long => entry, wide => entry}
             }

      for bad <- [%{"opencode-go" => "not a map"}, [], %{"openai" => %{"models" => []}}] do
        assert Catalog.slim(bad) == %{}, inspect(bad)
      end

      cases = [
        {"win min", %{"limit" => %{"context" => 1}}, %ModelInfo{context_window: 1}},
        {"win max", %{"limit" => %{"context" => 1_000_000_000}},
         %ModelInfo{context_window: 1_000_000_000}},
        {"price 0", %{"cost" => %{@prices | "input" => 0}},
         %ModelInfo{prices: %{@set | input: 0}}},
        {"price max", %{"cost" => %{@prices | "input" => 1_000_000.0}},
         %ModelInfo{prices: %{@set | input: 1_000_000.0}}},
        {"extra key", %{"cost" => Map.put(@prices, "input_audio", 1)}, %ModelInfo{prices: @set}},
        {"name trim", Map.put(five, "name", " GPT-4o "),
         %ModelInfo{context_window: 5, name: "GPT-4o"}},
        {"name only", %{"name" => "GPT-4o"}, nil}
      ]

      for {label, raw, expected} <- cases, do: assert(kept(raw) == expected, label)

      for ctx <- [0, 1_000_000_001, "5"] do
        raw = %{"limit" => %{"context" => ctx}, "cost" => @prices}
        assert kept(raw) == %ModelInfo{prices: @set}, "bad window #{inspect(ctx)}"
      end

      for cost <- [%{@prices | "input" => -0.01}, Map.delete(@prices, "output"), "free"] do
        assert kept(Map.put(five, "cost", cost)) == entry, "bad cost #{inspect(cost)}"
      end

      for name <- ["  ", String.duplicate("a", 257), <<0>>, 5] do
        assert kept(Map.put(five, "name", name)) == entry, "bad name #{inspect(name)}"
      end

      tier = fn size ->
        %{"input" => 4, "output" => 20, "tier" => %{"type" => "context", "size" => size}}
      end

      tiers = for size <- 1..8, do: tier.(size * 1_000)
      assert %{tiers: parsed} = kept(%{"cost" => Map.put(@prices, "tiers", tiers)}).prices
      assert parsed == for(size <- 1..8, do: {size * 1_000, %{input: 4, output: 20}})
      assert kept(%{"cost" => Map.put(@prices, "tiers", [tier.(1), tier.(1_000_000_000)])})

      bad_tiers = [
        tiers ++ [tier.(9_000)],
        [tier.(0)],
        [put_in(tier.(1_000), ["tier", "type"], "time")],
        "tiers"
      ]

      for bad <- bad_tiers do
        assert kept(%{"cost" => Map.put(@prices, "tiers", bad)}) == nil, inspect(bad)
      end

      named = %{"openai" => %{"models" => %{"m" => Map.put(five, "name", "M")}}}
      assert Catalog.json(Catalog.slim(named)) == named
      data = snapshot()
      assert data |> Map.keys() |> Enum.sort() == ~w(anthropic openai opencode-go)
      assert Catalog.json(Catalog.slim(data)) == data
    end
  end

  describe "load and refresh" do
    # Opening a FIFO with no writer blocks the node, so a regression hangs this test.
    test "reads cache up to 16 MB and falls back to snapshot on FIFO, oversize, or bad JSON",
         %{tmp_dir: dir, cache: cache} do
      {_, 0} = System.cmd("mkfifo", [cache])
      assert window() == nil
      File.rm!(cache)

      body = JSON.encode!(@good)

      for {size, expected} <- [{@max_bytes, 400_000}, {@max_bytes + 1, nil}] do
        new_node(dir)
        File.write!(cache, body <> String.duplicate(" ", size - byte_size(body)))
        assert window() == expected, "size=#{size}"
      end

      for bad <- ["not json", "[]", JSON.encode!(%{"openai" => %{"models" => %{"m" => 1}}})] do
        new_node(dir)
        File.write!(cache, bad)
        assert window() == nil, "bad=#{bad}"
      end
    end

    test "returns snapshot immediately on slow/failing refresh",
         %{tmp_dir: dir, cache: cache, marker: marker} do
      [{model, %{"limit" => %{"context" => context}}} | _] =
        snapshot()
        |> get_in(["openai", "models"])
        |> Enum.filter(&match?({_, %{"limit" => _}}, &1))

      serve(dir, fn conn ->
        receive do
          :go -> Req.Test.transport_error(conn, :econnrefused)
        end
      end)

      assert info(model).context_window == context
      assert_receive {:fetch, task, _conn}
      assert File.exists?(marker)
      send(task, :go)
      await_end()
      assert info(model).context_window == context
      refute File.exists?(cache)
    end

    test "handles 200/304 with ETag validation in responses and cache",
         %{tmp_dir: dir, cache: cache, marker: marker} do
      reply_200 = &json(&1, 200, @newer, [{"etag", ~s("v2")}])
      {_task, conn} = trigger_refresh(dir, cache, marker, reply_200)
      assert Plug.Conn.get_req_header(conn, "accept-encoding") == []
      assert window() == 1_000
      assert %{"etag" => ~s("v2")} = JSON.decode!(File.read!(cache))

      new_node(dir)
      File.rm!(marker)
      written = File.read!(cache)
      serve(dir, &Plug.Conn.send_resp(&1, 304, ""))
      assert window() == 1_000
      {_task, conn} = await_refresh()
      assert Plug.Conn.get_req_header(conn, "if-none-match") == [~s("v2")]
      assert File.read!(cache) == written
      assert window() == 1_000

      for etag <- [~s("é"), <<?", 0xFF, ?">>, String.duplicate("a", 257), ""] do
        trigger_refresh(dir, cache, marker, &json(&1, 200, @newer, [{"etag", etag}]))
        assert window() == 1_000
        assert JSON.decode!(File.read!(cache))["etag"] == nil, "etag=#{inspect(etag)}"
      end

      new_node(dir)
      File.rm!(marker)
      File.write!(cache, JSON.encode!(Map.put(@good, "etag", "a\nb")))
      serve(dir, &json(&1, 500, %{}))
      assert window() == 400_000
      {_task, conn} = await_refresh()
      assert Plug.Conn.get_req_header(conn, "if-none-match") == []
    end

    test "keeps last good cache on errors, invalid payloads, chunk cap, and deadline",
         %{tmp_dir: dir, cache: cache, marker: marker} do
      written = JSON.encode!(@good)

      for {label, reply} <- [
            {"500", &json(&1, 500, @newer)},
            {"bad json", &Plug.Conn.send_resp(&1, 200, "not json")},
            {"empty slim", &json(&1, 200, %{"openai" => %{"models" => %{@model => 1}}})},
            {"transport", &Req.Test.transport_error(&1, :closed)}
          ] do
        trigger_refresh(dir, cache, marker, reply)
        assert window() == 400_000, label
        assert File.read!(cache) == written, label
      end

      body = JSON.encode!(@newer)

      for {size, expected} <- [{@max_bytes, 1_000}, {@max_bytes + 1, 400_000}] do
        padded = body <> String.duplicate(" ", size - byte_size(body))

        reply = fn conn ->
          conn = Plug.Conn.send_chunked(conn, 200)
          Enum.reduce(chunks(padded), conn, &elem(Plug.Conn.chunk(&2, &1), 1))
        end

        trigger_refresh(dir, cache, marker, reply)
        assert window() == expected, "size=#{size}"
      end

      hang = fn _conn -> Process.sleep(:infinity) end
      {task, _conn} = trigger_refresh(dir, cache, marker, hang, fetch_ms: @load_ms)
      refute Process.alive?(task)
      assert window() == 400_000
    end

    test "guards refresh with nil url, node-wide lock, and 24-hour marker",
         %{tmp_dir: dir, cache: cache, marker: marker} do
      env(dir, url: nil)
      assert window() == nil
      refute File.exists?(marker)

      new_node(dir)
      seed(cache, @good)
      serve(dir, &json(&1, 500, %{}))

      refute_fetch = fn ->
        assert window() == 400_000
        refute_receive {:fetch, _, _}, @load_ms
      end

      Process.register(self(), Catalog)
      refute_fetch.()
      Process.unregister(Catalog)

      now = System.os_time(:second)
      File.touch!(marker, now - @day_s + 60)
      refute_fetch.()

      File.touch!(marker, now - @day_s - 1)
      assert window() == 400_000
      await_refresh()
      refute_fetch.()
      await_end()

      File.touch!(marker, now + @day_s + 60)
      assert window() == 400_000
      await_refresh()
    end
  end

  defp chunks(<<chunk::binary-size(65_536), rest::binary>>), do: [chunk | chunks(rest)]
  defp chunks(rest), do: [rest]
end
