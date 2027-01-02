defmodule Helyx.UITest do
  use ExUnit.Case, async: true

  alias Helyx.{Changes, Core, ProductDB, ProductSupervisor, UI}
  alias Helyx.DB.Server, as: DBServer
  alias Helyx.Test.WireClient, as: Client
  alias Helyx.Transport.WebSocket
  alias Helyx.UI.{Extension, Schema}

  @moduletag :tmp_dir

  defmodule BrokenMetaScreen do
    @behaviour Helyx.UI.Screen

    @impl true
    def meta, do: raise("boom in meta/0")

    @impl true
    def render(_params, _ctx), do: UI.screen("Broken", [])
  end

  defmodule NotesListScreen do
    @behaviour Helyx.UI.Screen

    @impl true
    def meta do
      %{
        id: "notes",
        title: "Notes",
        icon: "file",
        topics: ["app.notes"],
        default: true
      }
    end

    @impl true
    def render(params, ctx) do
      query = Map.get(params, "q", "") |> to_string() |> String.trim()
      limit = clamp_limit(Map.get(params, "limit", 20))
      offset = parse_offset(Map.get(params, "cursor"))

      {sql, sql_params} =
        if query == "" do
          {"SELECT id, title, body FROM notes ORDER BY id DESC LIMIT ? OFFSET ?",
           [limit + 1, offset]}
        else
          like = "%#{query}%"

          {"SELECT id, title, body FROM notes WHERE title LIKE ? OR body LIKE ? ORDER BY id DESC LIMIT ? OFFSET ?",
           [like, like, limit + 1, offset]}
        end

      {:ok, %{rows: rows}} = ProductDB.query(ctx, sql, sql_params)
      has_more? = length(rows) > limit
      page_rows = Enum.take(rows, limit)
      next_cursor = if has_more?, do: Integer.to_string(offset + limit), else: nil

      {:ok, %{rows: [[total]]}} = ProductDB.query(ctx, "SELECT COUNT(*) FROM notes", [])

      items =
        Enum.map(page_rows, fn [id, title, body] ->
          UI.list_item(Integer.to_string(id), title,
            subtitle: String.slice(body, 0, 80),
            icon: "file",
            params: %{"id" => Integer.to_string(id)}
          )
        end)

      create_form =
        UI.form(
          "new_note",
          "create",
          [
            UI.field("title", "text", "Title", required: true, placeholder: "Note title"),
            UI.field("body", "textarea", "Body", placeholder: "Write something...")
          ],
          submit_label: "Create note"
        )

      UI.screen(
        "Notes",
        [
          UI.stat("Total notes", total, icon: "file"),
          UI.list(items,
            id: "notes_list",
            searchable: true,
            search_query: query,
            search_param: "q",
            detail_screen: "note_detail",
            next: next_cursor,
            empty_title: "No notes yet",
            empty_body: "Create your first note to get started."
          )
        ],
        subtitle: "Cross-platform declarative notes",
        actions: [
          UI.sheet("create_sheet", "New note", create_form, title: "New note", icon: "plus")
        ]
      )
    end

    @impl true
    def handle_action("create", params, ctx) do
      title = params |> Map.get("title", "") |> to_string() |> String.trim()
      body = params |> Map.get("body", "") |> to_string()
      req_id = Map.get(ctx, :request_id)

      cond do
        title == "" ->
          {:invalid, "Please fix the highlighted fields.", %{"title" => "Title is required."}}

        String.downcase(title) == "conflict" ->
          {:conflict, "A note with that title was modified concurrently."}

        true ->
          insert_or_dedupe_note(ctx, title, body, req_id)
      end
    end

    def handle_action(other, _params, _ctx), do: {:error, "unknown action #{other}"}

    defp insert_or_dedupe_note(ctx, title, body, req_id) do
      case find_note_by_request_id(ctx, req_id) do
        nil ->
          {:ok, _} =
            ProductDB.write(
              ctx,
              "INSERT INTO notes (title, body, request_id) VALUES (?, ?, ?)",
              [title, body, req_id]
            )

          Changes.touch(ctx.core, "app.notes")
          {:ok, %{toast: "Created note", close_sheet: true}}

        existing ->
          {:ok,
           %{
             toast: "Note saved",
             close_sheet: true,
             data: %{"id" => Integer.to_string(existing), "deduped" => true}
           }}
      end
    end

    defp find_note_by_request_id(ctx, req_id) when is_binary(req_id) do
      case ProductDB.query(ctx, "SELECT id FROM notes WHERE request_id = ?", [req_id]) do
        {:ok, %{rows: [[id]]}} -> id
        _ -> nil
      end
    end

    defp find_note_by_request_id(_ctx, _req_id), do: nil

    defp clamp_limit(n) when is_integer(n) and n > 0 and n <= 50, do: n
    defp clamp_limit(_), do: 20

    defp parse_offset(str) when is_binary(str) do
      case Integer.parse(str) do
        {n, ""} when n >= 0 -> n
        _ -> 0
      end
    end

    defp parse_offset(_), do: 0
  end

  defmodule NoteDetailScreen do
    @behaviour Helyx.UI.Screen

    @impl true
    def meta do
      %{
        id: "note_detail",
        title: "Note",
        hidden: true,
        topics: ["app.notes"]
      }
    end

    @impl true
    def render(params, ctx) do
      with id_str when is_binary(id_str) <- Map.get(params, "id"),
           {id, ""} <- Integer.parse(id_str),
           {:ok, %{rows: [[row_id, title, body]]}} <-
             ProductDB.query(ctx, "SELECT id, title, body FROM notes WHERE id = ?", [id]) do
        UI.screen(
          title,
          [
            UI.key_value([{"ID", Integer.to_string(row_id)}], title: "Metadata"),
            UI.markdown(body)
          ],
          actions: [
            UI.action("delete", "Delete",
              params: %{"id" => Integer.to_string(row_id)},
              tone: "danger",
              confirm: %{
                "title" => "Delete note?",
                "body" => "This permanently removes the note.",
                "confirm_label" => "Delete",
                "tone" => "danger"
              }
            )
          ]
        )
      else
        _ ->
          UI.screen("Note not found", [
            UI.empty("This note no longer exists",
              actions: [UI.navigate("notes", "Back to Notes")]
            )
          ])
      end
    end

    @impl true
    def handle_action("delete", %{"id" => id_str}, ctx) do
      case Integer.parse(to_string(id_str)) do
        {id, ""} ->
          {:ok, %{rows_affected: n}} =
            ProductDB.write(ctx, "DELETE FROM notes WHERE id = ?", [id])

          if n > 0 do
            Changes.touch(ctx.core, "app.notes")
            {:ok, %{toast: "Deleted note", navigate: %{"screen" => "notes"}}}
          else
            {:conflict, "Note was already deleted."}
          end

        _ ->
          {:invalid, %{"id" => "Invalid note id."}}
      end
    end
  end

  defmodule NotesProduct do
    def bare_plugins, do: [Helyx.Provider.Fake]
    def plugins, do: []

    def children(%{data_dir: data_dir, core: core}) do
      if probe = :persistent_term.get({__MODULE__, :reload_probe}, nil) do
        send(probe, {:starting_children, self()})

        receive do
          :continue_children -> :ok
        after
          5_000 -> :ok
        end
      end

      [
        {DBServer,
         data_dir: data_dir,
         name: Module.concat(core, DB),
         migrations: [
           """
           CREATE TABLE notes (
             id INTEGER PRIMARY KEY AUTOINCREMENT,
             title TEXT NOT NULL,
             body TEXT NOT NULL DEFAULT '',
             request_id TEXT UNIQUE
           );
           """
         ]}
      ]
    end

    def wire_extensions do
      [
        {Extension,
         title: "Notes",
         workspace: :canvas,
         chat: true,
         screens: [NotesListScreen, NoteDetailScreen, BrokenMetaScreen]}
      ]
    end
  end

  defp unique_name(prefix), do: :"#{prefix}_#{System.unique_integer([:positive])}"

  defp ws_call(sock, id, op, params \\ %{}) do
    Client.send_frame(sock, %{"type" => "req", "id" => id, "op" => op, "params" => params})
    {:frame, %{"type" => "res", "id" => ^id} = frame} = Client.recv(sock)
    frame
  end

  test "validates full v1 catalog trees and rejects unsafe, malformed, and oversized payloads" do
    catalog = UI.catalog()
    assert catalog["version"] == 1
    assert "list" in catalog["node_types"]
    assert "form" in catalog["node_types"]
    assert "action" in catalog["action_types"]
    refute "invoke" in catalog["action_types"]

    full_tree =
      UI.screen(
        "Dashboard",
        [
          UI.section("Overview", [
            UI.stat("Count", 42, delta: "+3", tone: "success", icon: "check"),
            UI.key_value(
              [
                {"Mode", "Live"},
                {"Enabled", false},
                %{"label" => "DB", "value" => "app.db", "mono" => true}
              ],
              title: "Info"
            ),
            UI.markdown("# Hello\n\nBody text"),
            UI.callout("Heads up", "All systems nominal",
              tone: "info",
              actions: [
                UI.copy("Copy ID", "abc-123", toast: "Copied ID", icon: "file"),
                UI.open_url("Docs", "https://example.com/docs", icon: "eye"),
                UI.open_url("Email", "mailto:hi@example.com"),
                UI.open_chat("Ask AI", prompt: "Summarize", new_thread: true, icon: "chat")
              ]
            ),
            UI.form(
              "f1",
              "save",
              [
                UI.field("a", "text", "A", required: true),
                UI.field("b", "textarea", "B"),
                UI.field("c", "number", "C", min: 0, max: 100, step: 1, value: 5),
                UI.field("d", "select", "D", options: [%{"value" => "x", "label" => "X"}]),
                UI.field("e", "toggle", "E", value: true),
                UI.field("f", "segmented", "F", options: [%{"value" => "1", "label" => "One"}]),
                UI.field("g", "date", "G", value: "2026-01-01")
              ],
              values: %{"a" => "hi", "d" => "x", "e" => false, "c" => 12},
              params: %{"id" => 7}
            ),
            UI.empty("Empty", body: "None yet", icon: "search")
          ])
        ],
        actions: [UI.navigate("other", "Other", params: %{"tab" => "all"})]
      )

    assert {:ok, clean_tree} = Schema.validate_tree(full_tree)
    [section] = clean_tree["children"]
    kv = Enum.at(section["children"], 1)
    assert Enum.at(kv["items"], 1) == %{"label" => "Enabled", "value" => "false"}
    form = Enum.at(section["children"], 4)
    assert form["params"] == %{"id" => 7}

    # PR 4 blocks (`table`, `chart`, `badge`, `progress`) and all 30 semantic icons validate cleanly.
    valid_v1_blocks =
      UI.screen("Metrics", [
        UI.badge("Healthy", tone: :success, icon: :chart),
        UI.progress(65, label: "Sync", max: 100, detail: "65%", tone: :info),
        UI.chart(:bar, [{"Mon", 12}, %{"label" => "Tue", "value" => -4, "tone" => "danger"}],
          title: "Daily delta",
          unit: "ms",
          height: 180
        ),
        UI.chart(:line, [{"W1", 10.5}, {"W2", 14.0}], title: "Trend"),
        UI.table(
          [
            UI.column("name", "Name", sortable: true),
            UI.column("ms", "Latency", align: :right, mono: true, sortable: true),
            UI.column("ok", "Healthy")
          ],
          [
            UI.table_row("r1", %{"name" => "API", "ms" => 42, "ok" => true},
              tone: :success,
              params: %{"id" => "r1"},
              actions: [UI.action("ping", "Ping")]
            ),
            UI.table_row("r2", %{"name" => "Worker", "ms" => nil, "ok" => false}, tone: :danger)
          ],
          title: "Services",
          detail_screen: "service_detail"
        )
      ])

    assert {:ok, _} = Schema.validate_tree(valid_v1_blocks)

    for icon <- UI.catalog()["icons"] do
      assert {:ok, %{"icon" => ^icon}} =
               Schema.validate_meta(%{id: "ic", title: "Ic", icon: icon})
    end

    # Display-only chat UIBlock bridge (`UI.to_ui_block/2`) passes Core's `Helyx.UIBlock.check/1`
    # and rejects interactive blocks, actions, detail_screen, and row params/actions.
    chat_section =
      UI.section("Summary", [
        UI.badge("Live", tone: :info, icon: :server),
        UI.progress(3, label: "Tasks", max: 5, detail: "3 / 5"),
        UI.chart(:bar, [{"A", 5}, {"B", 9}], title: "Counts"),
        UI.table([UI.column("k", "Key")], [UI.table_row("1", %{"k" => "alpha"})])
      ])

    assert {:ok, chat_ui_block} = UI.to_ui_block(chat_section, "Summary fallback")
    assert chat_ui_block["kind"] == "ui"
    assert chat_ui_block["version"] == 1
    assert {:ok, ^chat_ui_block} = Helyx.UIBlock.check(chat_ui_block)
    assert chat_ui_block == UI.to_ui_block!(chat_section, "Summary fallback")

    invalid_chat_blocks = [
      {"screen root", UI.screen("S", [])},
      {"form block", UI.form("f", "save", [UI.field("a", "text", "A")])},
      {"list block", UI.list([UI.list_item("1", "A")])},
      {"section with actions", UI.section("S", [], actions: [UI.action("go", "Go")])},
      {"callout with actions", UI.callout("T", "B", actions: [UI.action("go", "Go")])},
      {"table with detail_screen", UI.table([UI.column("k", "K")], [], detail_screen: "detail")},
      {"table row with actions",
       UI.table([UI.column("k", "K")], [
         UI.table_row("1", %{"k" => "a"}, actions: [UI.action("go", "Go")])
       ])},
      {"table row with params",
       UI.table([UI.column("k", "K")], [UI.table_row("1", %{"k" => "a"}, params: %{"id" => "1"})])}
    ]

    for {label, bad} <- invalid_chat_blocks do
      assert {:error, _} = UI.to_ui_block(bad, "fallback"), "expected #{label} to fail in chat"
    end

    assert_raise ArgumentError, fn -> UI.to_ui_block!(UI.screen("S", []), "fallback") end

    # Chat block between Helyx.UIBlock.max_bytes() (64 KiB) and max_render_bytes (256 KiB)
    # MUST fail to_ui_block/2 rather than silently returning a block that Core cuts.
    oversized_chat_block = UI.markdown(String.duplicate("x", Helyx.UIBlock.max_bytes() + 1_000))
    assert {:error, msg} = UI.to_ui_block(oversized_chat_block, "fallback")
    assert msg =~ "size limit"

    # Unsafe JS integers and unbounded magnitudes fail both chat blocks and render trees.
    assert {:error, _} = UI.to_ui_block(UI.progress(Integer.pow(10, 100)), "fallback")

    # Table-driven invalid trees.
    invalid_trees = [
      {"non-screen root", UI.stat("X", 1)},
      {"unknown node type", UI.screen("S", [%{"type" => "script", "src" => "x"}])},
      {"unknown key", Map.put(UI.screen("S", []), "extra", 1)},
      {"unknown icon", UI.screen("S", [UI.stat("X", 1, icon: "skull")])},
      {"unknown tone", UI.screen("S", [UI.callout("T", "B", tone: "neon")])},
      {"nested screen", UI.screen("S", [UI.screen("Inner", [])])},
      {"javascript url",
       UI.screen("S", [], actions: [UI.open_url("Bad", "javascript:alert(1)")])},
      {"data url", UI.screen("S", [], actions: [UI.open_url("Bad", "data:text/html,hi")])},
      {"file url", UI.screen("S", [], actions: [UI.open_url("Bad", "file:///etc/passwd")])},
      {"url with control char",
       UI.screen("S", [], actions: [UI.open_url("Bad", "https://a.com/\n")])},
      {"url with whitespace",
       UI.screen("S", [], actions: [UI.open_url("Bad", "https://a.com/has space")])},
      {"oversized navigate params",
       UI.screen("S", [],
         actions: [
           UI.navigate("other", "Big", params: %{"blob" => String.duplicate("x", 40_000)})
         ]
       )},
      {"reserved form id", UI.screen("S", [UI.form("__proto__", "save", [])])},
      {"invalid form value type",
       UI.screen("S", [
         UI.form("f", "save", [UI.field("c", "number", "C")], values: %{"c" => "not-a-number"})
       ])},
      {"invalid select form value",
       UI.screen("S", [
         UI.form("f", "save", [UI.field("d", "select", "D", options: [{"x", "X"}])],
           values: %{"d" => "missing"}
         )
       ])},
      {"invalid toggle field value",
       UI.screen("S", [UI.form("f", "save", [UI.field("e", "toggle", "E", value: "yes")])])},
      {"struct in form values",
       UI.screen("S", [
         Map.put(UI.form("f", "save", [UI.field("a", "text", "A")]), "values", Date.utc_today())
       ])},
      {"form params plus fields exceed max_params_keys",
       UI.screen("S", [
         UI.form(
           "f",
           "save",
           [UI.field("extra_field", "text", "Extra")],
           params: Map.new(1..64, fn i -> {"p#{i}", i} end)
         )
       ])},
      {"form nested params plus fields exceed recursive max_params_keys",
       UI.screen("S", [
         UI.form(
           "f",
           "save",
           [UI.field("extra_field", "text", "Extra")],
           params: %{"scope" => Map.new(1..63, fn i -> {"k#{i}", i} end)}
         )
       ])},
      {"duplicate list item ids",
       UI.screen("S", [UI.list([UI.list_item("1", "A"), UI.list_item("1", "B")])])},
      {"duplicate sibling node ids",
       UI.screen("S", [
         UI.list([UI.list_item("1", "A")], id: "dup"),
         UI.list([UI.list_item("2", "B")], id: "dup")
       ])},
      {"duplicate field names",
       UI.screen("S", [
         UI.form("f", "save", [UI.field("a", "text", "A"), UI.field("a", "text", "A2")])
       ])},
      {"select without options",
       UI.screen("S", [UI.form("f", "save", [UI.field("a", "select", "A")])])},
      {"unsupported action type",
       UI.screen("S", [],
         actions: [%{"type" => "invoke", "op" => "product.enter_safe_mode", "label" => "Boom"}]
       )},
      {"table with empty columns", UI.screen("S", [UI.table([], [])])},
      {"table with duplicate column keys",
       UI.screen("S", [UI.table([UI.column("a", "A"), UI.column("a", "A2")], [])])},
      {"table with undeclared cell key",
       UI.screen("S", [
         UI.table([UI.column("a", "A")], [UI.table_row("1", %{"other" => "x"})])
       ])},
      {"table with duplicate row ids",
       UI.screen("S", [
         UI.table([UI.column("a", "A")], [
           UI.table_row("1", %{"a" => "x"}),
           UI.table_row("1", %{"a" => "y"})
         ])
       ])},
      {"table exceeding max columns",
       UI.screen("S", [
         UI.table(Enum.map(1..17, &UI.column("c#{&1}", "C#{&1}")), [])
       ])},
      {"chart with unknown kind", UI.screen("S", [UI.chart(:pie, [{"A", 1}])])},
      {"chart with empty points", UI.screen("S", [UI.chart(:bar, [])])},
      {"chart with out-of-range height",
       UI.screen("S", [UI.chart(:bar, [{"A", 1}], height: 999)])},
      {"chart exceeding max points",
       UI.screen("S", [UI.chart(:line, Enum.map(1..61, &{"P#{&1}", &1}))])},
      {"progress with negative value", UI.screen("S", [UI.progress(-1)])},
      {"progress with zero max", UI.screen("S", [UI.progress(1, max: 0)])},
      {"badge with empty label", UI.screen("S", [UI.badge("")])},
      {"table cell with unsafe JS integer",
       UI.screen("S", [
         UI.table([UI.column("n", "N")], [UI.table_row("1", %{"n" => 9_007_199_254_740_993})])
       ])},
      {"chart point exceeding safe magnitude",
       UI.screen("S", [UI.chart(:line, [{"A", 1.0e20}])])},
      {"progress exceeding safe magnitude", UI.screen("S", [UI.progress(Integer.pow(10, 100))])}
    ]

    for {label, bad} <- invalid_trees do
      assert {:error, :invalid_ui, _} = Schema.validate_tree(bad), "expected #{label} to fail"
    end

    # Depth limit exceeded.
    deep = Enum.reduce(1..20, UI.markdown("leaf"), fn i, acc -> UI.section("S#{i}", [acc]) end)
    assert {:error, :invalid_ui, msg} = Schema.validate_tree(UI.screen("Deep", [deep]))
    assert msg =~ "maximum tree depth"

    # Byte payload limit exceeded.
    huge = UI.screen("Huge", [UI.markdown(String.duplicate("a", 270_000))])
    assert {:error, :payload_too_large, _} = Schema.validate_tree(huge)

    # Param, id, meta & request_id casters reject unsafe/oversized inputs.
    assert {:ok, "notes"} = Schema.cast_id("notes")
    assert :error = Schema.cast_id("__proto__")
    assert :error = Schema.cast_id("bad id")
    assert :error = Schema.cast_id("-leading")
    assert {:ok, %{"a" => 1}} = Schema.cast_params(%{"a" => 1})
    assert :error = Schema.cast_params(%{"__proto__" => 1})
    assert :error = Schema.cast_params(%{"big" => String.duplicate("x", 40_000)})
    assert {:ok, "req_1"} = Schema.cast_request_id("req_1")
    assert :error = Schema.cast_request_id("")
    assert :error = Schema.cast_request_id("bad\nid")
    assert :error = Schema.cast_request_id(String.duplicate("a", 200))

    assert {:error, _} = Schema.validate_meta(%{id: "x", title: "X", topics: ["invalid topic!"]})
    assert {:error, _} = Schema.validate_meta(%{id: "x", title: String.duplicate("a", 500)})

    assert {:error, _} =
             Schema.validate_meta(%DateTime{
               year: 2026,
               month: 1,
               day: 1,
               hour: 0,
               minute: 0,
               second: 0,
               std_offset: 0,
               utc_offset: 0,
               zone_abbr: "UTC",
               time_zone: "Etc/UTC"
             })

    # Action outcome normalization (including structs and invalid UTF-8 rejection).
    assert {:ok, %{"status" => "ok"}} = Schema.validate_action_outcome(:ok)

    assert {:ok, %{"status" => "invalid", "errors" => %{"title" => "req"}}} =
             Schema.validate_action_outcome({:invalid, %{title: "req"}})

    assert {:ok, %{"status" => "conflict", "message" => "stale"}} =
             Schema.validate_action_outcome({:conflict, "stale"})

    assert {:error, "action_failed", "nope"} = Schema.validate_action_outcome({:error, "nope"})
    assert {:error, "invalid_outcome", _} = Schema.validate_action_outcome(:weird)
    assert {:error, "invalid_outcome", _} = Schema.validate_action_outcome({:invalid, [a: "b"]})
    assert {:error, "invalid_outcome", _} = Schema.validate_action_outcome({:conflict, <<255>>})
    assert {:error, "invalid_outcome", _} = Schema.validate_action_outcome({:error, <<255>>})

    assert {:ok,
            %{"status" => "ok", "navigate" => %{"screen" => "notes", "params" => %{"id" => 1}}}} =
             Schema.validate_action_outcome(
               {:ok, %{navigate: %{screen: "notes", params: %{id: 1}}}}
             )

    assert {:error, "invalid_outcome", _} =
             Schema.validate_action_outcome({:ok, %{navigate: Date.utc_today()}})

    assert {:error, "invalid_outcome", _} =
             Schema.validate_action_outcome({:ok, Date.utc_today()})
  end

  defmodule NonDefaultScreen do
    @behaviour Helyx.UI.Screen

    @impl true
    def meta, do: %{id: "archive", title: "Archive", icon: "file"}

    @impl true
    def render(_params, _ctx), do: UI.screen("Archive", [])
  end

  defmodule SecondaryDefaultScreen do
    @behaviour Helyx.UI.Screen

    @impl true
    def meta, do: %{id: "home", title: "Home", icon: "check", default: true}

    @impl true
    def render(_params, _ctx), do: UI.screen("Home", [])
  end

  test "promotes default screen to index 0 and validates screen/action ids" do
    opts = [screens: [NonDefaultScreen, SecondaryDefaultScreen, BrokenMetaScreen]]
    assert {:ok, res} = Extension.run("ui.screens", %{}, %{}, opts)
    assert Enum.map(res["screens"], & &1["id"]) == ["home", "archive"]

    # Ops spec casts screen and action IDs strictly via Schema.cast_id/1.
    ops = Extension.ops(opts)
    {:required, screen_caster} = ops["ui.render"].params["screen"]
    {:required, action_caster} = ops["ui.action"].params["action"]
    assert :error = screen_caster.("__proto__")
    assert :error = action_caster.("bad id")
    assert {:ok, "home"} = screen_caster.("home")

    # find_screen/2 short-circuits on match without evaluating BrokenMetaScreen later in list.
    assert {:ok, %{"tree" => %{"title" => "Home"}}} =
             Extension.run("ui.render", %{"screen" => "home"}, %{}, opts)

    # Configuration errors (invalid workspace or >32 screens) are surfaced in `errors`.
    {:ok, cfg_res} =
      Extension.run(
        "ui.screens",
        %{},
        %{},
        workspace: :invalid_ws,
        screens: List.duplicate(NonDefaultScreen, 34)
      )

    assert cfg_res["workspace"] == "canvas"
    assert Enum.any?(cfg_res["errors"], &(&1["error"] =~ "workspace"))
    assert Enum.any?(cfg_res["errors"], &(&1["error"] =~ "exceeds maximum"))
  end

  test "end-to-end Notes vertical slice over WebSocket isolates broken screens and supports CRUD, pagination, search, and idempotency",
       %{tmp_dir: dir} do
    core_name = unique_name(:ui_core)
    sup_name = unique_name(:ui_sup)
    data_dir = Path.join(dir, "data")
    build_dir = Path.join(dir, "build")
    File.mkdir_p!(data_dir)
    fake_compiler = Path.join(dir, "noop_mix.sh")

    File.write!(
      fake_compiler,
      "#!/bin/sh\nmkdir -p \"${MIX_BUILD_PATH}/lib/notes_ui_test/ebin\"\nexit 0\n"
    )

    File.chmod!(fake_compiler, 0o755)

    # ops/1 is pure and never evaluates BrokenMetaScreen.meta/0.
    assert %{"ui.screens" => _, "ui.render" => _, "ui.action" => _} =
             Extension.ops(screens: [BrokenMetaScreen])

    start_supervised!(
      {Core,
       name: core_name,
       sessions_dir: data_dir,
       plugins: NotesProduct.bare_plugins(),
       plugin_config: %{
         product_db: [db: Module.concat(core_name, DB), data_dir: data_dir]
       },
       model: "fake/echo"}
    )

    start_supervised!(
      {ProductSupervisor,
       name: sup_name,
       core: core_name,
       product_module: NotesProduct,
       app: :notes_ui_test,
       namespace: NotesReloadTest,
       project_dir: dir,
       build_dir: build_dir,
       compiler: fake_compiler,
       data_dir: data_dir,
       state_file: Path.join(data_dir, "safe_mode.json")}
    )

    assert ProductSupervisor.status(sup_name).mode == :full

    ws = start_supervised!({WebSocket, core: core_name, port: 0})
    sock = Client.open(WebSocket.port(ws))

    # ui.screens returns valid screens and isolates BrokenMetaScreen into errors.
    %{"ok" => true, "result" => screens_res} = ws_call(sock, "s1", "ui.screens")
    assert screens_res["version"] == 1
    assert screens_res["title"] == "Notes"
    assert screens_res["workspace"] == "canvas"
    assert Enum.map(screens_res["screens"], & &1["id"]) == ["notes", "note_detail"]
    assert Enum.find(screens_res["screens"], &(&1["id"] == "note_detail"))["hidden"] == true
    assert [%{"module" => mod_str, "error" => err_str}] = screens_res["errors"]
    assert mod_str =~ "BrokenMetaScreen"
    assert err_str =~ "boom in meta/0"

    # Initial render shows 0 notes.
    %{"ok" => true, "result" => r1} = ws_call(sock, "r1", "ui.render", %{"screen" => "notes"})
    assert r1["topics"] == ["app.notes"]
    assert r1["tree"]["type"] == "screen"
    assert Enum.at(r1["tree"]["children"], 0)["value"] == "0"

    # Invalid create returns typed status: "invalid" in an ok frame (preserving field errors).
    %{"ok" => true, "result" => inv} =
      ws_call(sock, "a1", "ui.action", %{
        "screen" => "notes",
        "action" => "create",
        "params" => %{"title" => "   ", "body" => "x"}
      })

    assert inv["status"] == "invalid"
    assert inv["errors"]["title"] == "Title is required."

    # Conflict returns typed status: "conflict".
    %{"ok" => true, "result" => conf} =
      ws_call(sock, "a2", "ui.action", %{
        "screen" => "notes",
        "action" => "create",
        "params" => %{"title" => "conflict", "body" => "x"}
      })

    assert conf["status"] == "conflict"
    assert conf["message"] =~ "concurrently"

    # Valid create with request_id inserts once, touches app.notes, and dedupes on replay.
    rev_before = Changes.snapshot(core_name).revs["app.notes"] || 0

    %{"ok" => true, "result" => c1} =
      ws_call(sock, "a3", "ui.action", %{
        "screen" => "notes",
        "action" => "create",
        "params" => %{"title" => "First note", "body" => "Alpha body"},
        "request_id" => "req-note-1"
      })

    assert c1["status"] == "ok"
    assert c1["close_sheet"] == true
    assert (Changes.snapshot(core_name).revs["app.notes"] || 0) > rev_before

    %{"ok" => true, "result" => c1_replay} =
      ws_call(sock, "a3b", "ui.action", %{
        "screen" => "notes",
        "action" => "create",
        "params" => %{"title" => "First note", "body" => "Alpha body"},
        "request_id" => "req-note-1"
      })

    assert c1_replay["status"] == "ok"
    assert c1_replay["data"]["deduped"] == true

    # Add two more notes to verify pagination + search.
    for {title, body, rid} <- [
          {"Second note", "Beta details", "req-note-2"},
          {"Third note", "Gamma summary", "req-note-3"}
        ] do
      %{"ok" => true, "result" => %{"status" => "ok"}} =
        ws_call(sock, rid, "ui.action", %{
          "screen" => "notes",
          "action" => "create",
          "params" => %{"title" => title, "body" => body},
          "request_id" => rid
        })
    end

    # Page 1 (limit 2) returns 2 items + cursor; Page 2 returns remaining item.
    %{"ok" => true, "result" => p1} =
      ws_call(sock, "p1", "ui.render", %{"screen" => "notes", "params" => %{"limit" => 2}})

    list1 = Enum.at(p1["tree"]["children"], 1)
    assert length(list1["items"]) == 2
    assert is_binary(list1["next"])

    %{"ok" => true, "result" => p2} =
      ws_call(sock, "p2", "ui.render", %{
        "screen" => "notes",
        "params" => %{"limit" => 2, "cursor" => list1["next"]}
      })

    list2 = Enum.at(p2["tree"]["children"], 1)
    assert length(list2["items"]) == 1
    assert list2["next"] == nil

    # Server search filters accurately.
    %{"ok" => true, "result" => searched} =
      ws_call(sock, "q1", "ui.render", %{"screen" => "notes", "params" => %{"q" => "Beta"}})

    search_list = Enum.at(searched["tree"]["children"], 1)
    assert [note] = search_list["items"]
    assert note["title"] == "Second note"

    # Detail screen renders markdown + metadata + delete action; delete removes row & replays as conflict.
    %{"ok" => true, "result" => detail} =
      ws_call(sock, "d1", "ui.render", %{"screen" => "note_detail", "params" => note["params"]})

    assert detail["tree"]["title"] == "Second note"

    assert Enum.any?(
             detail["tree"]["children"],
             &(&1["type"] == "markdown" and &1["text"] == "Beta details")
           )

    %{"ok" => true, "result" => del1} =
      ws_call(sock, "del1", "ui.action", %{
        "screen" => "note_detail",
        "action" => "delete",
        "params" => note["params"]
      })

    assert del1["status"] == "ok"
    assert del1["navigate"] == %{"screen" => "notes"}

    %{"ok" => true, "result" => del2} =
      ws_call(sock, "del2", "ui.action", %{
        "screen" => "note_detail",
        "action" => "delete",
        "params" => note["params"]
      })

    assert del2["status"] == "conflict"

    # Unknown screen returns not_found.
    %{"ok" => false, "error" => %{"code" => "not_found"}} =
      ws_call(sock, "nf1", "ui.render", %{"screen" => "missing"})

    # Real ProductSupervisor.reload/2 keeps extensions marked as reloading throughout
    # child startup so wire clients receive `unavailable` (retry) instead of `unknown_op`.
    :persistent_term.put({NotesProduct, :reload_probe}, self())

    try do
      reload_task =
        Task.async(fn ->
          ProductSupervisor.reload(sup_name, scope: :server)
        end)

      assert_receive {:starting_children, sup_pid}, 5_000

      %{"ok" => false, "error" => %{"code" => "unavailable"}} =
        ws_call(sock, "rel1", "ui.screens")

      send(sup_pid, :continue_children)
      assert {:ok, _} = Task.await(reload_task, 5_000)

      %{"ok" => true, "result" => %{"screens" => _}} =
        ws_call(sock, "rel2", "ui.screens")
    after
      :persistent_term.erase({NotesProduct, :reload_probe})
    end

    :gen_tcp.close(sock)
  end

  defmodule SceneScreen do
    @behaviour Helyx.UI.Screen

    @impl true
    def meta do
      %{
        id: "scene",
        title: "3D Scene",
        icon: "chart",
        renderer: :web,
        entry: "clients/web/scene/index.ts",
        ops: ["scene.get", "scene.update", "scene.slow", "scene.hold"],
        topics: ["app.scene"],
        chrome: :minimal
      }
    end
  end

  defmodule KanbanScreen do
    @behaviour Helyx.UI.Screen

    @impl true
    def meta do
      %{
        id: "kanban",
        title: "Kanban",
        icon: "list",
        renderer: :web,
        ops: ["kanban.list", "kanban.create", "kanban.move", "kanban.delete"],
        topics: ["app.kanban"]
      }
    end
  end

  defmodule BadSurfaceOpScreen do
    @behaviour Helyx.UI.Screen

    @impl true
    def meta do
      %{
        id: "bad_op",
        title: "Bad",
        renderer: :web,
        ops: ["prompt"]
      }
    end
  end

  defmodule BadSurfaceEntryScreen do
    @behaviour Helyx.UI.Screen

    @impl true
    def meta do
      %{
        id: "bad_entry",
        title: "Bad Entry",
        renderer: :web,
        entry: "../secrets.ts",
        ops: []
      }
    end
  end

  defmodule SurfaceState do
    use Agent

    def start_link(opts) do
      Agent.start_link(
        fn -> %{scene: %{"shape" => "cube", "speed" => 1.0, "color" => "#5b8cff"}, cards: []} end,
        name: Keyword.fetch!(opts, :name)
      )
    end

    def get_scene(name), do: Agent.get(name, & &1.scene)

    def update_scene(name, patch) do
      Agent.get_and_update(name, fn state ->
        next = Map.merge(state.scene, patch)
        {next, %{state | scene: next}}
      end)
    end

    def list_cards(name), do: Agent.get(name, & &1.cards)

    def add_card(name, card) do
      Agent.get_and_update(name, fn state ->
        cards = state.cards ++ [card]
        {cards, %{state | cards: cards}}
      end)
    end

    def move_card(name, id, column) do
      Agent.get_and_update(name, fn state ->
        cards = Enum.map(state.cards, &replace_card_column(&1, id, column))
        {cards, %{state | cards: cards}}
      end)
    end

    defp replace_card_column(%{"id" => id} = card, id, column),
      do: Map.put(card, "column", column)

    defp replace_card_column(card, _id, _column), do: card

    def delete_card(name, id) do
      Agent.get_and_update(name, fn state ->
        cards = Enum.reject(state.cards, &(&1["id"] == id))
        {cards, %{state | cards: cards}}
      end)
    end
  end

  defmodule SceneTool do
    @behaviour Helyx.Tool

    @impl true
    def name, do: "update_scene"
    @impl true
    def description, do: "Updates the live 3D Web Surface scene"
    @impl true
    def parameters, do: %{"type" => "object", "properties" => %{}}

    @impl true
    def run(args, _cwd) do
      core = Helyx.Tool.context().core
      state_name = Core.plugin_config(core, :surface_state)
      next = SurfaceState.update_scene(state_name, Map.take(args, ["shape", "speed", "color"]))
      Helyx.Changes.touch(core, "app.scene")
      {:ok, JSON.encode!(next)}
    end
  end

  defmodule SceneExt do
    @behaviour Helyx.Transport.WebSocket.Extension

    @impl true
    def id, do: "scene"

    @impl true
    def ops(_opts) do
      %{
        "scene.get" => %{access: :credential, params: %{}},
        "scene.update" => %{
          access: :operator,
          params: %{
            "shape" => {:optional, :string},
            "speed" =>
              {:optional,
               fn
                 v when is_number(v) -> {:ok, v}
                 _ -> :error
               end},
            "color" => {:optional, :string},
            "cards" =>
              {:optional,
               fn
                 v when is_list(v) -> {:ok, v}
                 _ -> :error
               end},
            "blob" => {:optional, :string}
          }
        },
        "scene.slow" => %{
          access: :credential,
          deadline: 25,
          params: %{}
        },
        "scene.hold" => %{
          access: :credential,
          deadline: 5_000,
          params: %{}
        }
      }
    end

    @impl true
    def run("scene.get", _params, %{core: core}, _opts) do
      {:ok, SurfaceState.get_scene(Core.plugin_config(core, :surface_state))}
    end

    def run("scene.update", params, %{core: core}, _opts) do
      next = SurfaceState.update_scene(Core.plugin_config(core, :surface_state), params)
      Helyx.Changes.touch(core, "app.scene")
      {:ok, next}
    end

    def run("scene.slow", _params, %{core: core}, _opts) do
      Process.sleep(80)
      if notify = Core.plugin_config(core, :hold_notify), do: send(notify, :slow_done)
      {:ok, %{"done" => true}}
    end

    def run("scene.hold", _params, %{core: core}, _opts) do
      if notify = Core.plugin_config(core, :hold_notify) do
        send(notify, {:surface_holding, self()})

        receive do
          :release_hold -> {:ok, %{"released" => true}}
        after
          2_000 -> {:ok, %{"released" => false}}
        end
      else
        {:ok, %{"released" => true}}
      end
    end
  end

  defmodule KanbanExt do
    @behaviour Helyx.Transport.WebSocket.Extension

    @impl true
    def id, do: "kanban"

    @impl true
    def ops(_opts) do
      %{
        "kanban.list" => %{access: :credential, params: %{}},
        "kanban.create" => %{
          access: :operator,
          params: %{
            "title" => {:required, :string},
            "column" => {:optional, :string}
          }
        },
        "kanban.move" => %{
          access: :operator,
          params: %{
            "id" => {:required, :string},
            "column" => {:required, :string}
          }
        },
        "kanban.delete" => %{
          access: :operator,
          params: %{
            "id" => {:required, :string}
          }
        }
      }
    end

    @impl true
    def run("kanban.list", _params, %{core: core}, _opts) do
      {:ok, %{"cards" => SurfaceState.list_cards(Core.plugin_config(core, :surface_state))}}
    end

    def run("kanban.create", %{"title" => title} = params, %{core: core}, _opts) do
      card = %{"id" => "c1", "title" => title, "column" => Map.get(params, "column", "todo")}
      cards = SurfaceState.add_card(Core.plugin_config(core, :surface_state), card)
      Helyx.Changes.touch(core, "app.kanban")
      {:ok, %{"cards" => cards}}
    end

    def run("kanban.move", %{"id" => id, "column" => column}, %{core: core}, _opts) do
      cards = SurfaceState.move_card(Core.plugin_config(core, :surface_state), id, column)
      Helyx.Changes.touch(core, "app.kanban")
      {:ok, %{"cards" => cards}}
    end

    def run("kanban.delete", %{"id" => id}, %{core: core}, _opts) do
      cards = SurfaceState.delete_card(Core.plugin_config(core, :surface_state), id)
      Helyx.Changes.touch(core, "app.kanban")
      {:ok, %{"cards" => cards}}
    end
  end

  defmodule SecretExt do
    @behaviour Helyx.Transport.WebSocket.Extension

    @impl true
    def id, do: "secret"

    @impl true
    def ops(_opts), do: %{"secret.admin" => %{access: :operator, params: %{}}}

    @impl true
    def run("secret.admin", _params, _env, _opts), do: {:ok, %{"secret" => "must-not-reach"}}
  end

  defmodule WebSurfaceProduct do
    def plugins, do: [SceneTool]

    def children(%{core: core}) do
      [{SurfaceState, name: Core.plugin_config(core, :surface_state)}]
    end

    def wire_extensions do
      [
        SceneExt,
        KanbanExt,
        SecretExt,
        {Extension,
         title: "Studio",
         workspace: :canvas,
         screens: [SceneScreen, KanbanScreen, BadSurfaceOpScreen, BadSurfaceEntryScreen]}
      ]
    end
  end

  test "Helyx.UI.widget/3 validates screen escape-hatch nodes and is rejected in chat UI blocks" do
    widget =
      UI.widget("spark_card", %{"count" => 3, "label" => "CPU"},
        id: "w_cpu",
        fallback: UI.callout("Fallback", "CPU 3")
      )

    assert {:ok, screen} = Schema.validate_tree(UI.screen("Dash", [widget]))

    assert [%{"type" => "widget", "id" => "w_cpu", "name" => "spark_card", "fallback" => fb}] =
             screen["children"]

    assert fb["type"] == "callout"

    # Rejects screen fallback, invalid widget name, and non-map props.
    assert {:error, :invalid_ui, _} =
             Schema.validate_tree(
               UI.screen("Bad", [UI.widget("ok", %{}, fallback: UI.screen("Nested", []))])
             )

    assert {:error, :invalid_ui, _} =
             Schema.validate_tree(UI.screen("Bad", [UI.widget("bad name!", %{})]))

    assert {:error, :invalid_ui, _} =
             Schema.validate_tree(
               UI.screen("Bad", [%{"type" => "widget", "name" => "ok", "props" => "not_a_map"}])
             )

    # Display-only chat UI blocks remain strictly frozen and reject `widget`.
    assert {:error, _} = UI.to_ui_block(widget, "CPU 3")
  end

  test "end-to-end Web Surfaces over WebSocket: example discovery, ui.surface, allowlist + Authority enforcement, and agent tool mutation",
       %{tmp_dir: dir} do
    # Verify real zero-Node example surfaces in `examples/web_surfaces/` are discovered by UiBuilder.
    examples_root = Path.expand("../../../../examples/web_surfaces", __DIR__)
    entries = Helyx.ProductSupervisor.UiBuilder.find_entries(examples_root)

    assert Enum.map(entries, fn {name, _abs, rel} -> {name, rel} end) == [
             {"kanban", "clients/web/kanban/index.ts"},
             {"scene", "clients/web/scene/index.ts"}
           ]

    # Copy examples into tmp project and compile with deterministic stub esbuild.
    File.cp_r!(Path.join(examples_root, "clients"), Path.join(dir, "clients"))
    stub_esbuild = Path.join(dir, "stub-esbuild")

    File.write!(stub_esbuild, """
    #!/bin/sh
    set -eu
    entry="$1"
    outfile=""
    for arg in "$@"; do
      case "$arg" in --outfile=*) outfile="${arg#--outfile=}" ;; esac
    done
    cat "$entry" > "$outfile"
    css_src="$(dirname "$entry")/style.css"
    if [ -f "$css_src" ]; then
      cat "$css_src" > "${outfile%.js}.css"
    fi
    """)

    File.chmod!(stub_esbuild, 0o755)

    core_name = unique_name(:ws_surf_core)
    sup_name = unique_name(:ws_surf_sup)
    state_name = unique_name(:ws_surf_state)
    data_dir = Path.join(dir, "data")
    File.mkdir_p!(data_dir)

    start_supervised!(
      {Core,
       name: core_name,
       sessions_dir: data_dir,
       plugins: [Helyx.Provider.Fake],
       plugin_config: %{
         product_tool: [supervisor: sup_name, app: :surface_demo, source_dir: dir],
         surface_state: state_name,
         hold_notify: self()
       },
       model: "fake/echo"}
    )

    start_supervised!(
      {ProductSupervisor,
       name: sup_name,
       core: core_name,
       product_module: WebSurfaceProduct,
       namespace: SurfaceDemoTest,
       project_dir: dir,
       app: :surface_demo,
       esbuild: stub_esbuild,
       install_esbuild: false,
       data_dir: data_dir,
       state_file: Path.join(data_dir, "safe_mode.json")}
    )

    assert %{mode: :full} = ProductSupervisor.status(sup_name)
    assert {:ok, %{ui: %{status: :ready}}} = ProductSupervisor.reload(sup_name, scope: :ui)

    ws = start_supervised!({WebSocket, core: core_name, port: 0})
    sock = Client.open(WebSocket.port(ws))

    # 1. `ui.screens` returns both valid Web Surfaces with `rev`, `ops`, `chrome`, and isolates invalid metas.
    %{"ok" => true, "result" => screens_res} = ws_call(sock, "s1", "ui.screens")
    screens = screens_res["screens"]
    assert Enum.map(screens, & &1["id"]) == ["scene", "kanban"]
    [scene_meta, kanban_meta] = screens
    assert scene_meta["renderer"] == "web"
    assert scene_meta["chrome"] == "minimal"
    assert scene_meta["ops"] == ["scene.get", "scene.update", "scene.slow", "scene.hold"]
    assert is_binary(scene_meta["rev"]) and scene_meta["rev"] != ""
    assert kanban_meta["renderer"] == "web"
    assert is_binary(kanban_meta["rev"]) and kanban_meta["rev"] != ""

    # Invalid web surface metas (disallowed `prompt` op & `../secrets.ts` entry) are isolated into `errors`.
    assert length(screens_res["errors"]) == 2

    # 2. `ui.surface` serves JS+CSS on miss and `unchanged: true` without JS when `have` matches `rev`.
    %{"ok" => true, "result" => surf1} = ws_call(sock, "u1", "ui.surface", %{"screen" => "scene"})
    assert surf1["rev"] == scene_meta["rev"]
    assert surf1["unchanged"] == false
    assert surf1["js"] =~ "mountScene"
    assert surf1["css"] =~ ".scene-shell"

    %{"ok" => true, "result" => surf2} =
      ws_call(sock, "u2", "ui.surface", %{"screen" => "scene", "have" => scene_meta["rev"]})

    assert surf2["unchanged"] == true
    refute Map.has_key?(surf2, "js")

    # 3. `ui.surface_invoke` allows declared product ops and blocks undeclared/core/control ops.
    %{"ok" => true, "result" => %{"shape" => "cube"}} =
      ws_call(sock, "i1", "ui.surface_invoke", %{"screen" => "scene", "op" => "scene.get"})

    %{"ok" => true, "result" => %{"cards" => [%{"id" => "c1", "title" => "Ship #1226"}]}} =
      ws_call(sock, "i2", "ui.surface_invoke", %{
        "screen" => "kanban",
        "op" => "kanban.create",
        "params" => %{"title" => "Ship #1226", "column" => "doing"}
      })

    %{"ok" => true, "result" => %{"cards" => [%{"id" => "c1", "column" => "done"}]}} =
      ws_call(sock, "i2m", "ui.surface_invoke", %{
        "screen" => "kanban",
        "op" => "kanban.move",
        "params" => %{"id" => "c1", "column" => "done"}
      })

    %{"ok" => true, "result" => %{"cards" => []}} =
      ws_call(sock, "i2d", "ui.surface_invoke", %{
        "screen" => "kanban",
        "op" => "kanban.delete",
        "params" => %{"id" => "c1"}
      })

    # Surface params allow real interactive payloads (>64 nested keys, >200 list items, >32 KiB).
    big_cards = Enum.map(1..30, &%{"id" => "k#{&1}", "title" => "Card #{&1}", "col" => "todo"})

    %{"ok" => true} =
      ws_call(sock, "i-big", "ui.surface_invoke", %{
        "screen" => "scene",
        "op" => "scene.update",
        "params" => %{"cards" => big_cards, "blob" => String.duplicate("x", 40_000)}
      })

    assert {:ok, _} = Schema.cast_surface_params(%{"pts" => Enum.to_list(1..300)})

    # Target operation deadline (25 ms) is enforced on `ui.surface_invoke`.
    %{"ok" => false, "error" => %{"code" => "timeout"}} =
      ws_call(sock, "i-slow", "ui.surface_invoke", %{"screen" => "scene", "op" => "scene.slow"})

    assert_receive :slow_done, 1_000

    # Wait for the timed-out worker's `:EXIT` to be processed by Connection so all 4 slots are free.
    %{"ok" => true} =
      ws_call(sock, "i-sync", "ui.surface_invoke", %{"screen" => "scene", "op" => "scene.get"})

    # Server enforces max 4 concurrent `ui.surface_invoke` requests per connection.
    for n <- 1..4 do
      Client.send_frame(sock, %{
        "type" => "req",
        "id" => "hold-#{n}",
        "op" => "ui.surface_invoke",
        "params" => %{"screen" => "scene", "op" => "scene.hold"}
      })
    end

    held_pids =
      for _ <- 1..4 do
        assert_receive {:surface_holding, pid}, 2_000
        pid
      end

    Client.send_frame(sock, %{
      "type" => "req",
      "id" => "hold-5",
      "op" => "ui.surface_invoke",
      "params" => %{"screen" => "scene", "op" => "scene.hold"}
    })

    assert {:frame, %{"id" => "hold-5", "ok" => false, "error" => %{"code" => "busy"}}} =
             Client.recv(sock)

    Enum.each(held_pids, &send(&1, :release_hold))

    hold_replies =
      for _ <- 1..4 do
        {:frame, frame} = Client.recv(sock)
        frame
      end

    assert Enum.all?(hold_replies, &(&1["ok"] == true))

    for forbidden_op <- [
          "secret.admin",
          "kanban.list",
          "prompt",
          "answer",
          "set_mode",
          "product.reload",
          "pair.create",
          "ui.screens"
        ] do
      %{"ok" => false, "error" => %{"code" => "forbidden"}} =
        ws_call(sock, "f-#{forbidden_op}", "ui.surface_invoke", %{
          "screen" => "scene",
          "op" => forbidden_op
        })
    end

    # 4. Agent tool mutation updates Elixir state, bumps `app.scene`, and reflects immediately in `scene.get`.
    rev_before = Changes.snapshot(core_name).revs["app.scene"] || 0
    Process.put(:helyx_call, %{core: core_name})

    try do
      assert {:ok, _} = SceneTool.run(%{"shape" => "octahedron", "speed" => 2.5}, dir)
    after
      Process.delete(:helyx_call)
    end

    assert (Changes.snapshot(core_name).revs["app.scene"] || 0) > rev_before

    %{"ok" => true, "result" => %{"shape" => "octahedron", "speed" => 2.5}} =
      ws_call(sock, "i3", "ui.surface_invoke", %{"screen" => "scene", "op" => "scene.get"})

    # 5. Server-side Authority enforcement (including 2-tuple string codes from Authority.check/4).
    ro_env = %{
      core: core_name,
      extensions: %{ops: %{}},
      authorize: fn
        :credential, _params -> :ok
        :operator, _params -> {:error, "forbidden"}
      end
    }

    ext_opts = [screens: [SceneScreen, KanbanScreen]]

    assert {:ok, %{"shape" => "octahedron"}} =
             Extension.run(
               "ui.surface_invoke",
               %{"screen" => "scene", "op" => "scene.get", "params" => %{}},
               ro_env,
               ext_opts
             )

    assert {:error, "forbidden", _} =
             Extension.run(
               "ui.surface_invoke",
               %{"screen" => "scene", "op" => "scene.update", "params" => %{"speed" => 9}},
               ro_env,
               ext_opts
             )

    # Real `Ops.bind` with a STATIC UI extension + DYNAMIC target op pre-binds the target
    # generation; rotating product extensions before execution fails cleanly with `unavailable`.
    {:ok, static_ui_ext} =
      Helyx.Transport.WebSocket.Extension.index([{Extension, screens: [SceneScreen]}])

    bind_state = %{
      core: core_name,
      extensions: static_ui_ext,
      authorize: fn _target, _params -> :ok end
    }

    assert {:ok, bound_surface} =
             Helyx.Transport.WebSocket.Ops.bind(bind_state, "ui.surface_invoke", %{
               "screen" => "scene",
               "op" => "scene.get",
               "params" => %{}
             })

    # Re-registering product extensions rotates the dynamic target generation cleanly.
    {:ok, reindexed} =
      Helyx.Transport.WebSocket.Extension.index_product(WebSurfaceProduct.wire_extensions())

    Helyx.Transport.WebSocket.ProductExtensions.put_indexed(core_name, self(), reindexed)

    assert {:error, "unavailable", _} = Helyx.Transport.WebSocket.Ops.run(bound_surface.call)

    # 6. Safe mode unregisters product extensions (`unknown_op`) and refuses `ui.surface` (`unavailable`).
    assert :ok = ProductSupervisor.enter_safe_mode(sup_name)

    %{"ok" => false, "error" => %{"code" => "unknown_op"}} =
      ws_call(sock, "u3", "ui.surface", %{"screen" => "scene"})

    assert {:error, "unavailable", _} =
             Extension.run("ui.surface", %{"screen" => "scene"}, %{core: core_name}, ext_opts)

    :gen_tcp.close(sock)
  end
end
