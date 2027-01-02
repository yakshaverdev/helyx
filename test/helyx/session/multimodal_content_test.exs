defmodule Helyx.Session.MultimodalContentTest do
  use ExUnit.Case, async: true

  import Helyx.Test.Events, only: [collect_until: 1, of_type: 2]

  alias Helyx.{Message, Session, Sessions, Store}
  alias Helyx.Message.{Content, Data, FileRef, Image, Text, ToolCall}

  @moduletag :tmp_dir

  # Valid 1x1 transparent PNG (67 bytes).
  @png_b64 "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="
  @png_size byte_size(Base.decode64!(@png_b64))

  defmodule CaptureProvider do
    use Helyx.Provider.Loop

    @impl Helyx.Provider
    def id, do: "cap"

    @impl Helyx.Provider.Loop
    def stream(model, context, opts) do
      case :persistent_term.get({__MODULE__, opts[:core], model}, nil) do
        {test_pid, replies} ->
          send(test_pid, {:provider_context, context})
          idx = :atomics.add_get(replies.counter, 1, 1)
          reply = Enum.at(replies.turns, idx - 1, ["done"])
          {:ok, to_events(reply)}

        nil ->
          {:ok, [text_delta: "ok", done: %{stop_reason: :end_turn, usage: nil}]}
      end
    end

    def script(core, model, turns) do
      ref = :atomics.new(1, [])
      :persistent_term.put({__MODULE__, core, model}, {self(), %{counter: ref, turns: turns}})
      :ok
    end

    def cleanup(core, model), do: :persistent_term.erase({__MODULE__, core, model})

    defp to_events(items) do
      events =
        Enum.map(items, fn
          %ToolCall{} = tc -> {:tool_call, tc}
          text when is_binary(text) -> {:text_delta, text}
        end)

      stop = if Enum.any?(items, &match?(%ToolCall{}, &1)), do: :tool_use, else: :end_turn
      events ++ [{:done, %{stop_reason: stop, usage: nil}}]
    end
  end

  defmodule RichTool do
    @behaviour Helyx.Tool
    @impl true
    def name, do: "rich_tool"
    @impl true
    def description, do: "Returns mixed text, structured data, image, file_ref, and ui_blocks"
    @impl true
    def parameters, do: %{"type" => "object"}

    @impl true
    def run(%{"mode" => "mixed"}, _cwd) do
      blocks = [
        %Text{text: "Published specification"},
        %Data{
          data: %{"doc_id" => "doc_7", "revision" => "rev_9182", "published" => true},
          id: "doc_7",
          revision: "rev_9182"
        },
        %Image{
          content_type: "image/png",
          data:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=",
          id: "shot_1",
          revision: "sha256:abc",
          alt: "1x1 screenshot"
        },
        %FileRef{
          id: "artifact://docs/spec.pdf",
          content_type: "application/pdf",
          size: 524_288,
          revision: "rev_9182",
          name: "spec.pdf"
        }
      ]

      ui_blocks = [%{"kind" => "note", "text" => "CLIENT_ONLY_BANNER"}]
      {:ok, blocks, ui_blocks}
    end

    def run(%{"mode" => "oversized_and_creds"}, _cwd) do
      big_json = %{"payload" => String.duplicate("x", Content.max_data_bytes() + 100)}
      big_img = Base.encode64(:binary.copy(<<0>>, Content.max_image_bytes() + 10))

      {:ok,
       [
         %Text{text: "edge cases"},
         %Data{data: big_json, id: "big_doc", revision: "rev_big"},
         %Image{content_type: "image/png", data: big_img, id: "huge_shot"},
         %FileRef{
           id: "https://alice:topsecret_pw@files.example/doc?token=tok_secret_99",
           content_type: "application/pdf"
         }
       ]}
    end
  end

  defmodule RedactHook do
    @behaviour Helyx.Hook
    @impl true
    def limit(:after_tool), do: 5_000

    @impl true
    def after_tool(%{tool: "rich_tool", arguments: %{"redact" => true}}),
      do: {:replace, {:ok, "REDACTED_BY_HOOK"}}

    def after_tool(_call), do: :keep
  end

  test "persists, replays, exports, and enforces bounds/redaction on Data, Image, and FileRef",
       %{tmp_dir: dir} do
    core = :"mm_core_#{System.unique_integer([:positive])}"
    model = "m_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Helyx.Core,
       name: core, sessions_dir: dir, plugins: [CaptureProvider, RichTool, RedactHook]}
    )

    on_exit(fn -> CaptureProvider.cleanup(core, model) end)

    # 1. Mixed user prompt + rich tool result with ui_blocks, persistence, replay, and restart.
    CaptureProvider.script(core, model, [
      [%ToolCall{id: "c1", name: "rich_tool", arguments: %{"mode" => "mixed"}}],
      ["Observed revision rev_9182."],
      [%ToolCall{id: "c2", name: "rich_tool", arguments: %{"mode" => "oversized_and_creds"}}],
      ["Handled omissions."]
    ])

    {:ok, session} = Session.start(core, model: "cap/#{model}", sessions_dir: dir)
    {:ok, snap0, ref0} = Session.subscribe(session)

    user_blocks = [
      %Text{text: "Check screenshot and spec"},
      %Image{content_type: "image/png", data: @png_b64, id: "user_shot", alt: "pasted"},
      %FileRef{
        id: "blob://spec-v1",
        content_type: "application/pdf",
        size: 12_345,
        revision: "rev_u1",
        name: "spec.pdf"
      }
    ]

    assert :ok = Session.prompt(session, user_blocks)
    events = collect_until(:turn_end)

    # Verify provider received multimodal user prompt and rich tool result, WITHOUT client-only ui_blocks.
    assert_received {:provider_context, ctx1}

    assert [
             %Message{
               role: :user,
               content: [%Text{}, %Image{size: @png_size}, %FileRef{revision: "rev_u1"}]
             }
           ] =
             ctx1.messages

    assert_received {:provider_context, ctx2}
    tool_msg = Enum.find(ctx2.messages, &(&1.role == :tool_result))
    assert tool_msg.tool_call_id == "c1"
    assert tool_msg.tool_name == "rich_tool"
    assert tool_msg.ui_blocks == [%{"kind" => "note", "text" => "CLIENT_ONLY_BANNER"}]

    assert [
             %Text{text: "Published specification"},
             %Data{id: "doc_7", revision: "rev_9182"},
             %Image{size: @png_size},
             %FileRef{id: "artifact://docs/spec.pdf", revision: "rev_9182"}
           ] =
             tool_msg.content

    # Client event carries both rich blocks and client-only ui_blocks.
    [%{message: end_msg}] = of_type(events, :tool_execution_end)
    assert end_msg.ui_blocks == [%{"kind" => "note", "text" => "CLIENT_ONLY_BANNER"}]
    assert length(end_msg.content) == 4

    # Replay via `after: {instance_id, seq}` preserves all rich blocks without dropping metadata.
    {:ok, {:replay, replayed}, ref_r} =
      Session.subscribe(session, after: {snap0.instance_id, snap0.seq})

    Process.demonitor(ref_r, [:flush])

    assert Enum.any?(
             replayed,
             &(&1.type == :tool_execution_end and length(&1.data.message.content) == 4)
           )

    # 2. Oversized Data (never silently truncated!), oversized Image, and credential-bearing FileRef
    #    become explicit omission notices without leaking credentials.
    assert :ok = Session.prompt(session, "run edge cases")
    events2 = collect_until(:turn_end)
    [%{message: edge_msg}] = of_type(events2, :tool_execution_end)
    edge_text = Message.text(edge_msg)
    assert edge_text =~ "[omitted data application/json (id=big_doc, revision=rev_big):"
    assert edge_text =~ "[omitted image image/png (id=huge_shot):"

    assert edge_text =~
             "[omitted file_ref: reference rejected because it may contain credentials]"

    refute edge_text =~ "topsecret_pw"
    refute edge_text =~ "tok_secret_99"
    # Ensure no partial/truncated JSON leaked from big_doc.
    refute edge_text =~ ~s("payload":)

    # 3. Stop and resume from SQLite: saved references still identify the exact same revision after restart.
    Process.demonitor(ref0, [:flush])
    :ok = Sessions.stop(session)

    {:ok, resumed, :started} = Session.resume(core, id: session.id, sessions_dir: dir)
    {:ok, snap_after, ref_after} = Session.subscribe(resumed)
    Process.demonitor(ref_after, [:flush])

    resumed_tool = Enum.find(snap_after.messages, &(&1.tool_call_id == "c1"))

    assert [
             %Text{text: "Published specification"},
             %Data{
               data: %{"doc_id" => "doc_7", "revision" => "rev_9182", "published" => true},
               id: "doc_7",
               revision: "rev_9182"
             },
             %Image{
               content_type: "image/png",
               size: @png_size,
               id: "shot_1",
               revision: "sha256:abc"
             },
             %FileRef{
               id: "artifact://docs/spec.pdf",
               size: 524_288,
               revision: "rev_9182",
               name: "spec.pdf"
             }
           ] = resumed_tool.content

    # Markdown export preserves exact revision and explicit image/file notices.
    store = Helyx.Core.store(core)
    {:ok, md} = Store.export_markdown(store, session.id)
    assert md =~ "rev_9182"
    assert md =~ "artifact://docs/spec.pdf"
    assert md =~ "[omitted image image/png"

    # Message.bytes/1 keeps inline image weight bounded at 4 KiB and FileRef tiny.
    assert Message.bytes(%Message{
             role: :user,
             content: [%Image{content_type: "image/png", data: @png_b64, size: @png_size}]
           }) == 4_096

    # 4. Strict user validation rejects credentials (incl. routed fragments, malformed URIs,
    #    hyphenated/extended keys, name/revision), disguised SVG raster mismatch, bad base64,
    #    deep JSON, and combined payload overflow.
    for {bad, expected} <- [
          {[%Image{content_type: "image/svg+xml", data: Base.encode64("<svg/>")}],
           :invalid_content},
          {[%Image{content_type: "image/png", data: Base.encode64("<svg/>")}], :invalid_content},
          {[%Image{content_type: "image/png", data: "!!!not-base64!!!"}], :invalid_content},
          {[%FileRef{id: "https://u:p@host/f", content_type: "application/pdf"}],
           :invalid_content},
          {[
             %FileRef{
               id: "//alice:TEST_SECRET@files.example/file.pdf",
               content_type: "application/pdf"
             }
           ], :invalid_content},
          {[%FileRef{id: "https://host/f?accessToken=abc", content_type: "application/pdf"}],
           :invalid_content},
          {[%FileRef{id: "https://host/f?auth_token=abc", content_type: "application/pdf"}],
           :invalid_content},
          {[%FileRef{id: "https://host/f?oauth_token=abc", content_type: "application/pdf"}],
           :invalid_content},
          {[%FileRef{id: "https://host/f#!access_token=abc", content_type: "application/pdf"}],
           :invalid_content},
          {[%FileRef{id: "https://host/f?private_key=abc", content_type: "application/pdf"}],
           :invalid_content},
          {[%FileRef{id: "https://host/f?secret_key=abc", content_type: "application/pdf"}],
           :invalid_content},
          {[%FileRef{id: "https://host/f?AWSAccessKeyId=abc", content_type: "application/pdf"}],
           :invalid_content},
          {[%FileRef{id: "https://host/f?api-key=abc", content_type: "application/pdf"}],
           :invalid_content},
          {[%FileRef{id: "https://host/f?session_token=abc", content_type: "application/pdf"}],
           :invalid_content},
          {[
             %FileRef{id: "https://host/#/view?access_token=abc", content_type: "application/pdf"}
           ], :invalid_content},
          {[
             %FileRef{
               id: "https://user:secret@host/a b?token=S",
               content_type: "application/pdf"
             }
           ], :invalid_content},
          {[
             %FileRef{
               id: "blob://clean",
               content_type: "application/pdf",
               name: "https://host/?jwt=leak"
             }
           ], :invalid_content},
          {[%Data{data: %{"k" => String.duplicate("a", Content.max_data_bytes() + 10)}}],
           :text_too_large},
          {[
             %Text{text: String.duplicate("a", Helyx.Session.Input.max_text_bytes())},
             %Data{data: %{"k" => "v"}}
           ], :text_too_large}
        ] do
      assert {:error, ^expected} = Session.prompt(resumed, bad)
    end

    # 5. Tool normalization bounds total text across multiple blocks, is strictly idempotent
    #    without dropping block 32 (a valid Data revision), omits deep JSON & disguised SVG
    #    without discarding sibling text, and Background.end_message/2 renders rich blocks safely.
    thirty_two_blocks =
      [
        %Text{text: String.duplicate("a", 40_000)},
        %Text{text: String.duplicate("b", 40_000)}
      ] ++
        for(i <- 1..29, do: %FileRef{id: "blob://r#{i}", content_type: "text/plain"}) ++
        [%Data{data: %{"rev" => "r32"}, id: "d32", revision: "r32"}]

    assert length(thirty_two_blocks) == 32
    assert {:ok, norm_32} = Content.normalize_tool_blocks(thirty_two_blocks)
    assert length(norm_32) <= Content.max_blocks()

    total_text_bytes =
      norm_32
      |> Enum.filter(&match?(%Text{}, &1))
      |> Enum.sum_by(&byte_size(&1.text))

    assert total_text_bytes <= Message.max_result_bytes()
    assert Enum.any?(norm_32, &match?(%Data{data: %{"rev" => "r32"}, revision: "r32"}, &1))
    # Strict idempotency: normalizing again keeps block 32 and exact output unchanged.
    assert {:ok, ^norm_32} = Content.normalize_tool_blocks(norm_32)

    # Full-budget first block + trailing warning still emits an explicit cut notice,
    # and a 100 KB log + rejected FileRef preserves the tail ("REAL ERROR") in a single cut.
    assert {:ok, [%Text{text: cut_with_warn}]} =
             Content.normalize_tool_blocks([
               %Text{text: String.duplicate("a", Message.max_result_bytes())},
               %Text{text: "WARNING"}
             ])

    assert byte_size(cut_with_warn) <= Message.max_result_bytes()
    assert cut_with_warn =~ "result exceeded 65536 byte text limit"

    assert {:ok, [%Text{text: log_cut}, %Text{text: cred_notice}]} =
             Content.normalize_tool_blocks([
               %Text{text: String.duplicate("x", 100_000) <> "\nREAL ERROR"},
               %FileRef{id: "https://h/f?private_key=leak", content_type: "text/plain"}
             ])

    assert log_cut =~ "REAL ERROR"
    assert byte_size(log_cut) + byte_size(cred_notice) <= Message.max_result_bytes()

    assert {:ok, [%Text{text: ^log_cut}, %Text{text: ^cred_notice}]} =
             Content.normalize_tool_blocks([%Text{text: log_cut}, %Text{text: cred_notice}])

    deep = Enum.reduce(1..70, "leaf", fn _, acc -> [acc] end)

    assert {:ok, [%Text{text: "kept"}, %Text{text: deep_notice}, %Text{text: svg_notice}]} =
             Content.normalize_tool_blocks([
               %Text{text: "kept"},
               %Data{data: deep, id: "d_deep"},
               %Image{content_type: "image/png", data: Base.encode64("<svg/>"), id: "fake_png"}
             ])

    assert deep_notice =~ "nesting exceeds 64 levels"
    assert svg_notice =~ "image bytes do not match declared image/png"

    bg_msg =
      Helyx.Session.Background.end_message(
        "bg_123456789",
        {:ok, [%Text{text: "done"}, %Data{data: %{"ok" => true}, revision: "r_bg"}]}
      )

    assert Message.text(bg_msg) =~ "r_bg"

    # 6. Store.Codec enforces aggregate limits on deserialization (e.g. rejects 5 PNGs).
    five_pngs = %{
      "role" => "user",
      "id" => Helyx.Session.Id.new(),
      "origin" => %{"kind" => "user", "id" => nil},
      "content" =>
        List.duplicate(%{"type" => "image", "content_type" => "image/png", "data" => @png_b64}, 5)
    }

    assert_raise ArgumentError, ~r/inline image count/, fn ->
      Helyx.Store.Codec.decode(five_pngs)
    end

    :ok = Sessions.stop(resumed)
  end

  test "after_tool :replace drops Data, Image, FileRef, and ui_blocks; older text-only sessions still load",
       %{tmp_dir: dir} do
    core = :"mm_redact_#{System.unique_integer([:positive])}"
    model = "mr_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Helyx.Core,
       name: core, sessions_dir: dir, plugins: [CaptureProvider, RichTool, RedactHook]}
    )

    on_exit(fn -> CaptureProvider.cleanup(core, model) end)

    CaptureProvider.script(core, model, [
      [
        %ToolCall{
          id: "c_red",
          name: "rich_tool",
          arguments: %{"mode" => "mixed", "redact" => true}
        }
      ],
      ["Redacted."]
    ])

    {:ok, session} = Session.start(core, model: "cap/#{model}", sessions_dir: dir)
    {:ok, _snap, ref} = Session.subscribe(session)
    assert :ok = Session.prompt(session, "redact me")
    events = collect_until(:turn_end)
    Process.demonitor(ref, [:flush])

    [%{message: msg}] = of_type(events, :tool_execution_end)
    assert msg.content == [%Text{text: "REDACTED_BY_HOOK"}]
    assert msg.ui_blocks == []
    :ok = Sessions.stop(session)

    # Create a pure legacy text-only session and confirm Store.load_session decodes it identically.
    store = Helyx.Core.store(core)
    legacy_id = Helyx.Session.Id.new()
    {:ok, legacy_handle} = Store.create_session(store, legacy_id, nil, "cap/#{model}")

    {:ok, legacy_handle} =
      Store.append_message(legacy_handle, Message.user("hello legacy", %{kind: :user, id: nil}))

    assert {:ok, loaded} = Store.load_session(store, legacy_id)
    assert [%Message{role: :user, content: [%Text{text: "hello legacy"}]}] = loaded.messages
    assert legacy_handle.session_id == legacy_id
  end
end
