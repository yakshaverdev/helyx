defmodule Helyx.MultimodalPipelineTest do
  # Not async: end-to-end OpenAI HTTP inspection sets :openai_req_options.
  use ExUnit.Case, async: false

  alias Helyx.{Compaction, Context, Core, Event, Message, Session}
  alias Helyx.Message.{Data, FileRef, Image, Text, ToolCall}
  alias Helyx.Provider.OpenAI.Messages, as: OpenAIMessages
  alias Helyx.Tool.MCP.Result, as: MCPResult
  alias Helyx.Transport.WebSocket.{Ops, Wire}
  alias Plug.Conn

  # Valid 1x1 transparent PNG (67 bytes).
  @png_b64 "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="
  @png_size byte_size(Base.decode64!(@png_b64))

  defmodule TestOpenAI do
    @moduledoc false
    use Helyx.Provider.OpenAI, id: "test-openai", base_url: "http://localhost:11434/v1"
  end

  defmodule TextOnlyGateway do
    @moduledoc false
    use Helyx.Provider.OpenAI,
      id: "text-only-gw",
      base_url: "http://localhost:11434/v1",
      catalog: "openrouter",
      supports_images: false
  end

  defmodule RichSnapshotTool do
    @moduledoc false
    @behaviour Helyx.Tool

    @png "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="

    @impl true
    def name, do: "snapshot"
    @impl true
    def description, do: "Returns structured revision, screenshot PNG, and client-only UI block."
    @impl true
    def parameters, do: %{"type" => "object"}

    @impl true
    def run(_args, _cwd) do
      {:ok,
       [
         %Text{text: "Captured viewport"},
         %Data{
           data: %{"doc_id" => "d42", "revision" => "rev_e2e"},
           id: "d42",
           revision: "rev_e2e"
         },
         %Image{
           content_type: "image/png",
           data: @png,
           size: byte_size(Base.decode64!(@png)),
           alt: "page"
         }
       ], [%{"kind" => "note", "text" => "CLIENT_ONLY_UI_BLOCK_SECRET"}]}
    end
  end

  test "MCP Result preserves mixed text + structuredContent, decodes PNG screenshots and FileRefs, and explicitly omits unsupported/credential payloads" do
    # 1. Mixed text + structuredContent preserves BOTH text summary and exact revision ID.
    mixed = %{
      "content" => [%{"type" => "text", "text" => "Published document"}],
      "structuredContent" => %{"doc_id" => "d42", "revision" => "rev_9911"}
    }

    assert {:ok,
            [
              %Text{text: "Published document"},
              %Data{data: %{"doc_id" => "d42", "revision" => "rev_9911"}}
            ]} = MCPResult.text(mixed)

    # Codemode `prefer_structured?: true` stays exact JSON string.
    assert {:ok, json} = MCPResult.text(mixed, prefer_structured?: true)
    assert JSON.decode!(json) == %{"doc_id" => "d42", "revision" => "rev_9911"}

    # 2. Valid screenshot + resource_link + audio/SVG/credential-bearing link.
    rich = %{
      "content" => [
        %{"type" => "text", "text" => "Captured screen"},
        %{"type" => "image", "mimeType" => "image/png", "data" => @png_b64},
        %{"type" => "image", "mimeType" => "image/svg+xml", "data" => Base.encode64("<svg/>")},
        %{"type" => "audio", "mimeType" => "audio/mpeg", "data" => Base.encode64("abc")},
        %{
          "type" => "resource_link",
          "uri" => "artifact://build/report.pdf",
          "mimeType" => "application/pdf",
          "name" => "report.pdf",
          "size" => 2048
        },
        %{
          "type" => "resource_link",
          "uri" => "https://user:secret@host/file.pdf?token=leak"
        }
      ]
    }

    assert {:ok, [t1, img, svg_note, audio_note, ref, cred_note]} = MCPResult.text(rich)
    assert %Text{text: "Captured screen"} = t1
    assert %Image{content_type: "image/png", data: @png_b64, size: @png_size} = img
    assert %Text{text: "[omitted image image/svg+xml: unsupported image content type]"} = svg_note

    assert %Text{text: "[omitted audio audio/mpeg: 3 bytes; inline audio not supported]"} =
             audio_note

    assert %FileRef{
             id: "artifact://build/report.pdf",
             content_type: "application/pdf",
             name: "report.pdf",
             size: 2048
           } = ref

    assert %Text{
             text: "[omitted file_ref: reference rejected because it may contain credentials]"
           } =
             cred_note

    refute cred_note.text =~ "secret"
    refute cred_note.text =~ "leak"
  end

  test "OpenAI encoder sends MCP screenshots + exact revisions, deduplicates repeated refs, and makes unsupported/expired/revoked/oversized content explicit" do
    call1 = %ToolCall{id: "call_pub", name: "mcp__publish", arguments: %{"doc" => "d42"}}
    call2 = %ToolCall{id: "call_shot", name: "mcp__screenshot", arguments: %{}}

    {:ok, pub_blocks} =
      MCPResult.text(%{
        "content" => [%{"type" => "text", "text" => "Published"}],
        "structuredContent" => %{"doc_id" => "d42", "revision" => "rev_9911"}
      })

    {:ok, shot_blocks} =
      MCPResult.text(%{
        "content" => [
          %{"type" => "text", "text" => "Viewport captured"},
          %{"type" => "image", "mimeType" => "image/png", "data" => @png_b64}
        ]
      })

    repeated_ref = %FileRef{
      id: "blob://diagram-1",
      content_type: "image/png",
      size: @png_size,
      revision: "rev_d1",
      name: "diagram.png"
    }

    messages = [
      Message.user([%Text{text: "Inspect"}, repeated_ref]),
      %Message{role: :assistant, content: [call1, call2]},
      Message.tool_result(call1, {:ok, pub_blocks}),
      Message.tool_result(call2, {:ok, shot_blocks}),
      Message.user([
        %Text{text: "Check again"},
        repeated_ref,
        %FileRef{id: "blob://old", content_type: "image/png", revision: "rev_exp"},
        %FileRef{id: "blob://private", content_type: "application/pdf", revision: "rev_priv"},
        %FileRef{id: "blob://huge", content_type: "image/png", revision: "rev_huge"}
      ])
    ]

    ctx = %Context{system: ["sys"], messages: messages}

    resolve_calls = :atomics.new(1, [])

    resolver = fn
      %FileRef{id: "blob://diagram-1"}, _rctx ->
        :atomics.add(resolve_calls, 1, 1)
        {:ok, {:image, "image/png", @png_b64}}

      %FileRef{id: "blob://old"}, _rctx ->
        {:error, :expired}

      %FileRef{id: "blob://private"}, _rctx ->
        {:error, :revoked}

      %FileRef{id: "blob://huge"}, _rctx ->
        {:error, :too_large}
    end

    wire = OpenAIMessages.encode(ctx, supports_images?: true, content_resolver: resolver)

    # Repeated reference resolved only ONCE (newest occurrence inlined; earlier occurrence stubbed).
    assert :atomics.get(resolve_calls, 1) == 1

    # Contiguous tool batch keeps BOTH role: "tool" messages before the attached-image user message.
    roles = Enum.map(wire, & &1.role)
    assert roles == ["system", "user", "assistant", "tool", "tool", "user", "user"]

    # Earlier user message stubs the repeated ref; newest user message gets the resolved PNG + omissions.
    [_, first_user, _, tool_pub, tool_shot, tool_img_user, second_user] = wire
    assert is_binary(first_user.content)
    assert first_user.content =~ "blob://diagram-1"
    assert first_user.content =~ "already included in conversation"

    # Mixed text + structuredContent preserves BOTH text and exact revision ID.
    assert tool_pub.tool_call_id == "call_pub"
    assert tool_pub.content =~ "Published"
    assert tool_pub.content =~ ~s("revision":"rev_9911")

    # Tool screenshot follows the tool batch as a valid OpenAI image_url part.
    assert tool_shot.tool_call_id == "call_shot"
    assert tool_shot.content =~ "Viewport captured"
    assert tool_shot.content =~ "attached in following user message"

    assert Enum.any?(tool_img_user.content, fn
             %{type: "image_url", image_url: %{url: "data:image/png;base64," <> @png_b64}} -> true
             _ -> false
           end)

    # Newest user message carries the resolved image_url and explicit expired/revoked/too_large omissions.
    assert is_list(second_user.content)

    assert Enum.any?(second_user.content, fn
             %{type: "image_url", image_url: %{url: "data:image/png;base64," <> @png_b64}} -> true
             _ -> false
           end)

    second_text =
      second_user.content
      |> Enum.filter(&(&1.type == "text"))
      |> Enum.map_join("\n", & &1.text)

    assert second_text =~
             "[omitted file_ref image/png (id=blob://old, revision=rev_exp): reference expired]"

    assert second_text =~
             "[omitted file_ref application/pdf (id=blob://private, revision=rev_priv): access revoked]"

    assert second_text =~
             "[omitted file_ref image/png (id=blob://huge, revision=rev_huge): payload exceeds limit]"

    # When endpoint has supports_images?: false, NO image_url is emitted and omissions are explicit.
    text_only_wire =
      OpenAIMessages.encode(ctx, supports_images?: false, content_resolver: resolver)

    assert Enum.map(text_only_wire, & &1.role) == [
             "system",
             "user",
             "assistant",
             "tool",
             "tool",
             "user"
           ]

    refute Enum.any?(text_only_wire, fn m -> is_list(m.content) end)
    assert Enum.at(text_only_wire, 4).content =~ "provider does not support image input"
  end

  test "Compaction.Summary preserves structured revisions and FileRefs, and WebSocket Ops validates multimodal prompts" do
    # 1. Compaction summary prompt retains exact Data revision and FileRef metadata.
    call = %ToolCall{id: "c1", name: "publish", arguments: %{}}

    m1 = %{
      Message.user([
        %Text{text: "Publish"},
        %FileRef{id: "art://1", content_type: "application/pdf", revision: "rev_a"}
      ])
      | id: "m1"
    }

    m2 = %Message{role: :assistant, id: "m2", content: [call]}

    m4 = %{Message.user("next step") | id: "m4"}

    m5 = %Message{
      role: :assistant,
      id: "m5",
      model: "openai/gpt-4o",
      usage: %Helyx.Usage{context_tokens: 50_000, context_window: 100_000},
      content: [%Text{text: String.duplicate("x", 100_000)}]
    }

    # Compaction summary shares one 2,000 B prose budget across all text blocks in a tool result,
    # preserves trailing revisions intact, and omits oversized Data without truncating JSON.
    many_prose = List.duplicate(%Text{text: String.duplicate("p", 2_000)}, 31)

    big_data = %Data{
      data: %{"items" => List.duplicate("abcdef", 500)},
      id: "doc_big",
      revision: "rev_big"
    }

    m3_long = %{
      Message.tool_result(
        call,
        {:ok,
         many_prose ++
           [
             %Data{data: %{"rev" => "rev_b"}, id: "doc_1", revision: "rev_b"},
             big_data
           ]}
      )
      | id: "m3"
    }

    ctx = %Context{system: ["sys"], messages: [m1, m2, m3_long, m4, m5]}

    {:summarize, plan} =
      Compaction.Summary.compact(ctx,
        trigger: :manual,
        model: %Helyx.ModelRef{provider: "openai", model: "gpt-4o"},
        instructions: ""
      )

    prompt_text = Message.text(hd(plan.context.messages))
    assert byte_size(prompt_text) < 8_000
    assert prompt_text =~ "art://1"
    assert prompt_text =~ "rev_a"
    assert prompt_text =~ ~s("rev":"rev_b")
    assert prompt_text =~ "[omitted data application/json (id=doc_big, revision=rev_big):"
    refute prompt_text =~ ~s("items":[)

    # 2. WebSocket Ops accepts text-only, content-only, and text+content prompts, and rejects invalid/credential blocks.
    assert {:ok, _fun} = Ops.check(:fake_core, "prompt", %{"session" => "s1", "text" => "hi"})

    assert {:ok, _fun} =
             Ops.check(:fake_core, "prompt", %{
               "session" => "s1",
               "text" => "look",
               "content" => [
                 %{"type" => "image", "content_type" => "image/png", "data" => @png_b64},
                 %{
                   "type" => "file_ref",
                   "id" => "blob://1",
                   "content_type" => "application/pdf",
                   "revision" => "r1"
                 }
               ]
             })

    assert {:ok, _fun} =
             Ops.check(:fake_core, "prompt", %{
               "session" => "s1",
               "content" => [%{"type" => "data", "data" => %{"k" => 1}}]
             })

    assert :bad_params = Ops.check(:fake_core, "prompt", %{"session" => "s1"})
    assert :bad_params = Ops.check(:fake_core, "prompt", %{"session" => "s1", "content" => []})

    assert :bad_params =
             Ops.check(:fake_core, "prompt", %{
               "session" => "s1",
               "content" => [
                 %{
                   "type" => "file_ref",
                   "id" => "https://u:p@host/x",
                   "content_type" => "text/plain"
                 }
               ]
             })

    # 3. Wire.event/1 encodes Data, Image, and FileRef blocks cleanly for clients.
    wire_ev =
      Wire.event(%Event{
        type: :tool_execution_end,
        session_id: "s1",
        instance_id: "i1",
        turn_id: "t1",
        seq: 1,
        data: %{
          message:
            Message.tool_result(
              call,
              {:ok,
               [
                 %Data{data: %{"rev" => "r1"}, id: "d1", revision: "r1"},
                 %Image{content_type: "image/png", data: @png_b64, size: @png_size, alt: "shot"},
                 %FileRef{
                   id: "blob://1",
                   content_type: "application/pdf",
                   size: 99,
                   revision: "r1",
                   name: "a.pdf"
                 }
               ]}
            )
        }
      })

    assert [
             %{
               "type" => "data",
               "content_type" => "application/json",
               "data" => %{"rev" => "r1"},
               "id" => "d1",
               "revision" => "r1"
             },
             %{
               "type" => "image",
               "content_type" => "image/png",
               "data" => @png_b64,
               "size" => @png_size,
               "alt" => "shot"
             },
             %{
               "type" => "file_ref",
               "id" => "blob://1",
               "content_type" => "application/pdf",
               "size" => 99,
               "revision" => "r1",
               "name" => "a.pdf"
             }
           ] = wire_ev["data"]["message"]["content"]
  end

  test "end-to-end Session + OpenAI HTTP request delivers tool PNG and exact revision while omitting client ui_blocks" do
    test_pid = self()
    req_counter = :atomics.new(1, [])

    sse = fn chunks ->
      Enum.map_join(chunks, fn
        "[DONE]" -> "data: [DONE]\n\n"
        chunk -> "data: #{JSON.encode!(chunk)}\n\n"
      end)
    end

    Application.put_env(:helyx_plugins, :openai_req_options,
      plug: fn conn ->
        {:ok, body, conn} = Conn.read_body(conn)
        n = :atomics.add_get(req_counter, 1, 1)
        send(test_pid, {:http_request, n, body, JSON.decode!(body)})

        chunks =
          if n == 1 do
            [
              %{
                choices: [
                  %{
                    delta: %{
                      tool_calls: [
                        %{
                          index: 0,
                          id: "call_snap",
                          function: %{name: "snapshot", arguments: "{}"}
                        }
                      ]
                    },
                    finish_reason: nil
                  }
                ]
              },
              %{choices: [%{delta: %{}, finish_reason: "tool_calls"}]},
              "[DONE]"
            ]
          else
            [
              %{
                choices: [%{delta: %{content: "Saw screenshot and rev_e2e"}, finish_reason: nil}]
              },
              %{choices: [%{delta: %{}, finish_reason: "stop"}]},
              "[DONE]"
            ]
          end

        conn
        |> Conn.put_resp_content_type("text/event-stream")
        |> Conn.send_resp(200, sse.(chunks))
      end
    )

    on_exit(fn -> Application.delete_env(:helyx_plugins, :openai_req_options) end)

    core = :"multimodal_e2e_#{System.unique_integer([:positive])}"
    start_supervised!({Core, name: core, plugins: [TestOpenAI, RichSnapshotTool]})

    {:ok, session} = Session.start(core, model: "test-openai/gpt-4o", cwd: ".")
    {:ok, _snap, _ref} = Session.subscribe(session)
    :ok = Session.prompt(session, "Take a screenshot")

    assert_receive {:http_request, 1, _raw1, _json1}, 5_000

    assert_receive {:helyx_event,
                    %Event{type: :tool_execution_end, data: %{message: tool_record}}},
                   5_000

    assert tool_record.ui_blocks == [%{"kind" => "note", "text" => "CLIENT_ONLY_UI_BLOCK_SECRET"}]
    assert_receive {:http_request, 2, raw2, json2}, 5_000
    assert_receive {:helyx_event, %Event{type: :turn_end}}, 5_000

    # Client-only ui_blocks NEVER enter the model HTTP request.
    refute raw2 =~ "CLIENT_ONLY_UI_BLOCK_SECRET"

    # Model receives exact revision JSON in role: "tool" and PNG data URI in the following user message.
    tool_msg = Enum.find(json2["messages"], &(&1["role"] == "tool"))
    assert tool_msg["tool_call_id"] == "call_snap"
    assert tool_msg["content"] =~ "rev_e2e"

    img_msg = List.last(json2["messages"])
    assert img_msg["role"] == "user"

    assert Enum.any?(img_msg["content"], fn
             %{
               "type" => "image_url",
               "image_url" => %{"url" => "data:image/png;base64," <> @png_b64}
             } ->
               true

             _ ->
               false
           end)
  end

  test "OpenAI gives budget to newest screenshots, keeps distinct nil-revision images, caches/bounds/sanitizes resolver, joins multi-text blocks, and respects per-model supports_images" do
    png_bytes = Base.decode64!(@png_b64)

    pngs =
      for i <- 1..10 do
        b64 = Base.encode64(png_bytes <> <<i::16>>)

        %Image{
          content_type: "image/png",
          data: b64,
          size: byte_size(png_bytes) + 2,
          id: "screen://current"
        }
      end

    msgs =
      Enum.map(pngs, fn img -> Message.user([%Text{text: "one"}, %Text{text: "two"}, img]) end)

    wire = OpenAIMessages.encode(%Context{system: [], messages: msgs}, supports_images?: true)
    assert length(wire) == 10

    for {m, idx} <- Enum.with_index(wire, 1) do
      if idx <= 2 do
        assert is_binary(m.content)
        assert m.content =~ "one\ntwo"
        assert m.content =~ "request image budget exceeded"
      else
        assert is_list(m.content)
        assert Enum.any?(m.content, &(&1.type == "image_url"))
      end
    end

    # Resolver caching, safe error sanitization, call/byte budgets, and supports_images?: false skip.
    calls = :atomics.new(1, [])

    resolver = fn
      %FileRef{id: "blob://fail"}, _ctx ->
        :atomics.add(calls, 1, 1)
        {:error, "fetch https://secret.example/?token=TOP_SECRET_LEAK"}

      %FileRef{id: "blob://img"}, _ctx ->
        :atomics.add(calls, 1, 1)
        {:ok, {:image, "image/png", @png_b64}}

      %FileRef{id: "blob://txt-" <> _}, _ctx ->
        :atomics.add(calls, 1, 1)
        {:ok, {:text, String.duplicate("x", 60_000)}}
    end

    fail_refs = List.duplicate(%FileRef{id: "blob://fail", content_type: "text/plain"}, 10)

    [fail_wire] =
      OpenAIMessages.encode(%Context{messages: [Message.user(fail_refs)]},
        content_resolver: resolver
      )

    assert :atomics.get(calls, 1) == 1
    assert fail_wire.content =~ "could not resolve reference"
    refute fail_wire.content =~ "TOP_SECRET_LEAK"

    [no_img_wire] =
      OpenAIMessages.encode(
        %Context{
          messages: [Message.user([%FileRef{id: "blob://img", content_type: "image/png"}])]
        },
        supports_images?: false,
        content_resolver: resolver
      )

    assert :atomics.get(calls, 1) == 1
    assert no_img_wire.content =~ "provider does not support image input"

    # 17 distinct text FileRefs -> newest (#17) resolves; oldest (#1) gets limit exceeded.
    small_resolver = fn
      %FileRef{id: "blob://doc-" <> n}, _ctx -> {:ok, {:text, "content-#{n}"}}
      %FileRef{id: "blob://newest-img"}, _ctx -> {:ok, {:image, "image/png", @png_b64}}
    end

    seventeen =
      for i <- 1..17,
          do: Message.user([%FileRef{id: "blob://doc-#{i}", content_type: "text/plain"}])

    wire_17 =
      OpenAIMessages.encode(%Context{messages: seventeen}, content_resolver: small_resolver)

    assert hd(wire_17).content =~ "request reference resolution limit exceeded"
    assert List.last(wire_17).content =~ "content-17"

    # 8 older inline screenshots + 1 newest image FileRef -> newest FileRef wins image_url, oldest inline loses.
    mixed_img_msgs =
      Enum.take(pngs, 8)
      |> Enum.map(&Message.user([&1]))
      |> Kernel.++([Message.user([%FileRef{id: "blob://newest-img", content_type: "image/png"}])])

    wire_mixed =
      OpenAIMessages.encode(%Context{messages: mixed_img_msgs},
        supports_images?: true,
        content_resolver: small_resolver
      )

    assert is_binary(hd(wire_mixed).content)
    assert hd(wire_mixed).content =~ "request image budget exceeded"
    assert is_list(List.last(wire_mixed).content)
    assert Enum.any?(List.last(wire_mixed).content, &(&1.type == "image_url"))

    # 10 distinct 60 KiB text refs hit the 256 KiB resolved content budget; newest (#10) wins.
    txt_refs = for i <- 1..10, do: %FileRef{id: "blob://txt-#{i}", content_type: "text/plain"}

    [txt_wire] =
      OpenAIMessages.encode(%Context{messages: [Message.user(txt_refs)]},
        content_resolver: resolver
      )

    assert txt_wire.content =~ "request resolved content budget exceeded"
    assert byte_size(txt_wire.content) < 300_000

    loop_state =
      Helyx.Provider.Loop.new(TestOpenAI, "gpt-4o",
        core: :c,
        content_resolver: resolver,
        supports_images: false
      )

    assert loop_state.opts[:content_resolver] == resolver
    assert loop_state.opts[:supports_images] == false

    # Per-model :models config `supports_images: false` disables image_url on an image-capable endpoint.
    core = :"mm_model_cap_#{System.unique_integer([:positive])}"
    test_pid = self()

    Application.put_env(:helyx_plugins, :openai_req_options,
      plug: fn conn ->
        {:ok, body, conn} = Conn.read_body(conn)
        send(test_pid, {:model_cap_req, JSON.decode!(body)})

        conn
        |> Conn.put_resp_content_type("text/event-stream")
        |> Conn.send_resp(
          200,
          ~s(data: {"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}]}\n\ndata: [DONE]\n\n)
        )
      end
    )

    on_exit(fn -> Application.delete_env(:helyx_plugins, :openai_req_options) end)

    start_supervised!(
      {Core,
       name: core,
       plugins: [TestOpenAI, TextOnlyGateway],
       plugin_config: %{
         models: %{"test-openai/text-only-model" => [supports_images: false]}
       }}
    )

    ctx = %Context{
      messages: [
        Message.user([
          %Text{text: "look"},
          %Image{content_type: "image/png", data: @png_b64, size: @png_size}
        ])
      ]
    }

    assert {:ok, stream} =
             TestOpenAI.stream("text-only-model", ctx, core: core, session_id: "s1")

    _ = Enum.to_list(stream)
    assert_receive {:model_cap_req, req_json}, 5_000
    [user_req] = req_json["messages"]
    assert is_binary(user_req["content"])
    assert user_req["content"] =~ "provider does not support image input"

    # Explicit endpoint `supports_images: false` is NOT overridden by catalog image support.
    assert {:ok, stream2} =
             TextOnlyGateway.stream("openai/gpt-4o", ctx, core: core, session_id: "s2")

    _ = Enum.to_list(stream2)
    assert_receive {:model_cap_req, gw_json}, 5_000
    [gw_user] = gw_json["messages"]
    assert is_binary(gw_user["content"])
    assert gw_user["content"] =~ "provider does not support image input"
  end

  test "MCPServer harness bridge encodes rich tool results (Text + Data + Image) over HTTP without crashing" do
    core = :"mm_mcp_srv_#{System.unique_integer([:positive])}"
    start_supervised!({Core, name: core, plugins: [Helyx.Provider.Fake]})
    transport = start_supervised!({Helyx.Transport.WebSocket, core: core, port: 0})
    _port = Helyx.Transport.WebSocket.port(transport)

    tools = [%{name: "inspect", description: "Inspects.", parameters: %{"type" => "object"}}]
    {:ok, url, token} = Helyx.MCPServer.grant(core, tools)

    call_task =
      Task.async(fn ->
        Req.post!(url,
          json: %{
            jsonrpc: "2.0",
            id: 1,
            method: "tools/call",
            params: %{name: "inspect", arguments: %{}}
          },
          headers: [authorization: "Bearer " <> token],
          retry: false,
          receive_timeout: 5_000
        )
      end)

    assert_receive {:mcp_call, _caller, _ref, "inspect", %{}} = msg, 5_000

    {[{:event, "t1", {:tool_request, call_id, "inspect", %{}, :unjoined}}], calls} =
      Helyx.MCPServer.request(%{}, "t1", msg)

    rich_result =
      {:ok,
       [
         %Text{text: "Inspected"},
         %Data{data: %{"rev" => "r_bridge"}, id: "d1", revision: "r_bridge"},
         %Image{content_type: "image/png", data: @png_b64, size: @png_size}
       ]}

    _calls = Helyx.MCPServer.result(calls, call_id, rich_result)
    resp = Task.await(call_task, 5_000)

    assert resp.status == 200
    assert resp.body["result"]["isError"] == false

    assert [
             %{"type" => "text", "text" => "Inspected"},
             %{"type" => "text", "text" => data_text},
             %{"type" => "image", "mimeType" => "image/png", "data" => @png_b64}
           ] = resp.body["result"]["content"]

    assert data_text =~ "r_bridge"
  end
end
