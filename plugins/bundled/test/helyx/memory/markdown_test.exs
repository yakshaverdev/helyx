defmodule Helyx.Memory.MarkdownTest do
  use ExUnit.Case, async: true

  alias Helyx.Memory.Markdown
  alias Helyx.Message

  @moduletag :tmp_dir

  # Largest Core `recall_ms` (2,000 ms default + 7,000 ms load margin = 9,000 ms).
  @recall_ms 2_000
  @load_ms 7_000
  @load_write_ms 30_000

  defp user(text, id), do: %{Message.user(text, %{kind: :user, id: nil}) | id: id}

  defp assistant(text, id, stop \\ :end_turn) do
    %Message{role: :assistant, content: [%Message.Text{text: text}], id: id, stop_reason: stop}
  end

  defp sync(dir, messages) do
    entries = Enum.map(messages, &%{message: &1, persisted: true})
    Markdown.sync(entries, dir: dir, session_id: "s1")
  end

  defp recall(dir, text), do: Markdown.recall(%{text: text, origin: nil}, dir: dir)
  defp logs(dir), do: Path.wildcard(Path.join([dir, "log", "*.md"]))
  defp times(dir), do: Path.wildcard(Path.join([dir, "log", "time", "*", "*.md"]))
  defp hash(id), do: Base.encode16(:crypto.hash(:sha256, id), case: :lower)

  defp time_name(dir, seq, hash) do
    bucket = seq |> div(1_000) |> Integer.to_string() |> String.pad_leading(9, "0")
    name = (seq |> Integer.to_string() |> String.pad_leading(12, "0")) <> "-#{hash}.md"
    Path.join([dir, "log", "time", bucket, name])
  end

  defp write!(path, text) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
  end

  defp parallel_sync(fun) do
    results =
      1..8
      |> Task.async_stream(fn _ -> fun.() end, timeout: @load_write_ms, on_timeout: :kill_task)
      |> Enum.map(fn
        {:ok, result} -> result
        {:exit, :timeout} -> flunk("concurrent sync timed out after #{@load_write_ms} ms")
      end)

    assert Enum.uniq(results) == [:ok]
  end

  defp populate_buckets(dir, buckets) do
    for bucket <- buckets do
      first = time_name(dir, bucket * 1_000, hash("m#{bucket * 1_000}"))
      write!(first, "zephyr old #{bucket}\n")

      for n <- (bucket * 1_000 + 1)..(bucket * 1_000 + 999)//1 do
        :ok = :prim_file.make_link(first, time_name(dir, n, hash("m#{n}")))
      end
    end
  end

  test "sync deduplicates by id, hard-links time names, and filters replies", %{tmp_dir: dir} do
    call = %Message.ToolCall{id: "c", name: "bash", arguments: %{}}
    content = [%Message.Text{text: "run it"}, call]

    batch = [
      user("deploy the frontend", "u1"),
      assistant("half", "a-abort", :aborted),
      assistant("broken", "a-err", :error),
      %{assistant("run it", "a1", :tool_use) | content: content}
    ]

    assert :ok = sync(dir, batch)
    assert :ok = sync(dir, batch)
    parallel_sync(fn -> sync(dir, batch) end)

    assert length(logs(dir)) == 2
    assert Path.wildcard(Path.join([dir, "log", ".tmp-*"]), match_dot: true) == []
    assert times(dir) == [time_name(dir, 0, hash("u1")), time_name(dir, 1, hash("a1"))]

    for {id, seq} <- [{"u1", 0}, {"a1", 1}] do
      id_stat = File.stat!(Path.join([dir, "log", hash(id) <> ".md"]))
      time_stat = File.stat!(time_name(dir, seq, hash(id)))
      assert id_stat.links == 2, id
      assert id_stat.inode == time_stat.inode, id
    end

    reply_text = File.read!(Path.join([dir, "log", hash("a1") <> ".md"]))
    assert reply_text =~ ~r/^<!-- helyx-memory role=assistant origin=none id="a1" session=s1 /
    assert reply_text =~ "run it\n[tool call: bash]\n"
  end

  test "concurrent syncs of new messages store each once with hard links", %{tmp_dir: dir} do
    messages = for n <- 1..20, do: user("m#{n}", "u#{n}")
    parallel_sync(fn -> sync(dir, Enum.shuffle(messages)) end)

    assert length(logs(dir)) == 20
    assert length(times(dir)) == 20

    for time <- times(dir) do
      <<_seq::binary-12, ?-, hash::binary-64, ".md">> = Path.basename(time)
      assert File.stat!(time).inode == File.stat!(Path.join([dir, "log", hash <> ".md"])).inode
    end
  end

  test "sync tracks highest bucket seq and skips scan on duplicate replay", %{tmp_dir: dir} do
    write!(time_name(dir, 1_998, hash("x")), "old\n")
    write!(time_name(dir, 41, hash("y")), "old\n")
    File.mkdir_p!(Path.join([dir, "log", "time", "not-a-bucket"]))

    existing = [user("one", "u1"), user("two", "u2")]
    assert :ok = sync(dir, existing)
    assert File.exists?(time_name(dir, 1_999, hash("u1")))
    assert File.exists?(time_name(dir, 2_000, hash("u2")))

    File.mkdir_p!(Path.join([dir, "log", "time", "000000007"]))
    assert :ok = sync(dir, [user("three", "u3")])
    assert File.exists?(time_name(dir, 7_000, hash("u3")))

    # A non-directory at the highest bucket fails next_seq, but duplicate replay skips it.
    blocker = Path.join([dir, "log", "time", "000000008"])
    write!(blocker, "not a folder\n")
    assert :ok = sync(dir, existing)

    with_new = existing ++ [user("four", "u4")]
    assert sync(dir, with_new) == {:error, "memory folder failed: not a directory"}

    File.rm!(blocker)
    assert :ok = sync(dir, with_new)
    assert File.exists?(time_name(dir, 7_001, hash("u4")))
  end

  test "recall greps notes and logs with labels and deduped time names", %{tmp_dir: dir} do
    write!(time_name(dir, 0, hash("u1")), "frontend crash\n")
    msgs = [user("please deploy the frontend", "u1"), assistant("frontend deployed", "a1")]
    assert :ok = sync(dir, msgs)
    assert File.exists?(time_name(dir, 1, hash("u1")))

    write!(Path.join([dir, "log", "time", "000000000", "bad.md"]), "frontend bad\n")
    bad_name = Path.basename(time_name(dir, 5, hash("x")))
    write!(Path.join([dir, "log", "time", "12", bad_name]), "frontend bad\n")
    note = "the frontend deploy needs a token"
    {:ok, "saved"} = Markdown.write_note(note, dir)

    assert {:ok, [best | rest]} = recall(dir, "Deploy the FRONTEND?")
    assert best == %{id: "notes.md:1", source: "notes.md:1", text: "- " <> note}

    texts = Enum.map(rest, & &1.text)
    assert length(rest) == 2
    assert "please deploy the frontend" in texts
    assert "(generated by the assistant) frontend deployed" in texts
    id_re = ~r"^log/time/000000000/00000000000[12]-[0-9a-f]{64}\.md:2$"
    assert Enum.all?(rest, &(&1.id =~ id_re))

    # Single-word recall must preserve newest-first ordering across log entries.
    assert {:ok, [^best, newest, older]} = recall(dir, "frontend")
    assert newest.text =~ "frontend deployed"
    assert older.text == "please deploy the frontend"
  end

  test "recall enforces bounds, file filters, path limit, and glob dirs", %{tmp_dir: dir} do
    long = String.duplicate("é", 600)
    {_, 0} = System.cmd("mkfifo", [Path.join(dir, "fifo.md")])

    for {name, data} <- [
          {"a.md", for(i <- 1..40, do: "alpha #{i} #{long}\n")},
          {"big.md", ["beta\n", String.duplicate("x", 1_048_576)]},
          {"ok.md", "beta here\n"},
          {String.duplicate("n", 237) <> ".md", "gamma\n"},
          {String.duplicate("o", 238) <> ".md", "gamma\n"}
        ] do
      File.write!(Path.join(dir, name), data)
    end

    assert {:ok, []} = recall(dir, "a an to")
    assert {:ok, records} = recall(dir, "alpha")
    assert length(records) == 32
    assert Enum.all?(records, &(byte_size(&1.text) in 1_023..1_024 and String.valid?(&1.text)))
    assert {:ok, [%{source: "ok.md:1"}]} = recall(dir, "beta")
    assert {:ok, [%{id: id}]} = recall(dir, "gamma")
    assert byte_size(id) == 242

    mem = Path.join(dir, "mem[ab]")
    write!(Path.join([dir, "mema", "x.md"]), "zebra elsewhere\n")
    {:ok, "saved"} = Markdown.write_note("zebra note", mem)
    assert {:ok, [%{id: "notes.md:1"}]} = recall(mem, "zebra")
  end

  # 1,000+ files: ~1 s on a loaded machine.
  @tag :slow
  test "recall reads notes then newest log files past 1,000 log files", %{tmp_dir: dir} do
    for n <- 0..1_099 do
      write!(time_name(dir, n, String.pad_leading("#{n}", 64, "0")), "zephyr old #{n} k#{n}x\n")
    end

    {:ok, "saved"} = Markdown.write_note("zephyr note", dir)
    :ok = sync(dir, [user("zephyr quokka new", "u-new")])
    assert File.exists?(time_name(dir, 1_100, hash("u-new")))

    assert {:ok, [first, second | rest]} = recall(dir, "zephyr quokka")
    assert first.text == "zephyr quokka new"
    assert second.id == "notes.md:1"
    assert Enum.map(rest, & &1.text) == for(n <- 1_099..1_070//-1, do: "zephyr old #{n} k#{n}x")
    assert {:ok, [%{text: "zephyr old 102 k102x"}]} = recall(dir, "k102x k101x")
  end

  # 100,000 hard-linked names: setup and cleanup take ~100 s on a loaded machine.
  @tag :slow
  @tag timeout: 600_000
  test "recall over 100,000 log files finishes within largest recall_ms", %{tmp_dir: dir} do
    on_exit(fn -> File.rm_rf!(dir) end)
    populate_buckets(dir, 0..99)
    :ok = sync(dir, [user("zephyr quokka new", "u-new")])

    task = Task.async(fn -> recall(dir, "zephyr quokka") end)
    yielded = Task.yield(task, @recall_ms + @load_ms)
    result = yielded || Task.shutdown(task, :brutal_kill)

    assert yielded != nil, "recall timed out at #{@recall_ms + @load_ms} ms (#852)"
    assert {:ok, {:ok, [%{text: "zephyr quokka new"} | _]}} = result
  end

  # 1,000+ files: ~1 s on a loaded machine.
  @tag :slow
  test "listing error during next_seq fails sync past 1,000 messages", %{tmp_dir: dir} do
    populate_buckets(dir, 0..1)
    time = Path.join([dir, "log", "time"])
    bucket = Path.join(time, "000000001")
    on_exit(fn -> for d <- [time, bucket], do: File.chmod(d, 0o755) end)

    for folder <- [bucket, time] do
      File.chmod!(folder, 0o300)
      result = sync(dir, [user("zephyr new", "u-new")])
      assert result == {:error, "memory folder failed: permission denied"}, folder
      refute File.exists?(Path.join([dir, "log", hash("u-new") <> ".md"]))
      File.chmod!(folder, 0o755)
    end

    :ok = sync(dir, [user("zephyr new", "u-new")])
    assert File.exists?(time_name(dir, 2_000, hash("u-new")))
  end

  test "write_note enforces bounds, single-line format, and regular files", %{tmp_dir: dir} do
    assert {:error, _} = Markdown.write_note("", dir)
    assert {:error, _} = Markdown.write_note(String.duplicate("a", 4_097), dir)
    assert {:ok, "saved"} = Markdown.write_note(String.duplicate("a", 4_096), dir)
    assert {:ok, "saved"} = Markdown.write_note("two\nlines", dir)

    lines = dir |> Path.join("notes.md") |> File.read!() |> String.split("\n", trim: true)
    assert [_, "- two lines"] = lines
    assert Markdown.run(%{"text" => 1}, dir) == {:error, "text must be a string"}

    fifo_dir = Path.join(dir, "fifo")
    File.mkdir_p!(fifo_dir)
    {_, 0} = System.cmd("mkfifo", [Path.join(fifo_dir, "notes.md")])
    assert {:error, "memory write failed: " <> _} = Markdown.write_note("hi", fifo_dir)
  end

  test "registers as both a memory and a tool plugin" do
    core = :"core_#{System.unique_integer([:positive])}"
    plugins = [Helyx.Provider.Fake, Helyx.ModelContext.Default, Markdown]
    start_supervised!({Helyx.Core, name: core, plugins: plugins})
    assert Helyx.Core.plugins(core, Helyx.Memory) == [Markdown]
    assert Helyx.Core.plugins(core, Helyx.Tool) == [Markdown]
  end
end
