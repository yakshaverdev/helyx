defmodule Helyx.Transport.WireBoundsTest do
  # `plugins/bundled/priv/wire/bounds.json` holds the bounds and error codes
  # of the wire for the package (`Helyx.Transport.WebSocket.Bounds`), and
  # `test/fixtures/wire/bounds.json` holds the shared cross-language fixture
  # copy read by the Rust client tests. Both copies stay identical, and the
  # schema of the wire doc names the same error codes.
  use ExUnit.Case, async: true

  alias Helyx.Transport.WebSocket
  alias Helyx.Transport.WebSocket.Bounds

  @doc_path Path.expand("../../../../../docs/features/wire-protocol.md", __DIR__)
  @fixture_path Path.expand("../../../../../test/fixtures/wire/bounds.json", __DIR__)
  @packaged_path Path.expand("../../../priv/wire/bounds.json", __DIR__)

  test "the packaged bounds match the shared wire fixture" do
    assert File.read!(@packaged_path) == File.read!(@fixture_path)
  end

  test "the file names the protocol of the server" do
    assert JSON.decode!(File.read!(@packaged_path))["protocol"] == WebSocket.protocol()
  end

  test "the schema of the wire doc names the error codes of the file" do
    [_, rest] = String.split(File.read!(@doc_path), "\nerror_code = ", parts: 2)
    [rule, _] = String.split(rest, "\n\n", parts: 2)
    codes = Regex.scan(~r/"([a-z0-9_]+)"/, rule, capture: :all_but_first) |> List.flatten()
    assert codes == Enum.map(Bounds.error_codes(), &Atom.to_string/1)
  end
end
