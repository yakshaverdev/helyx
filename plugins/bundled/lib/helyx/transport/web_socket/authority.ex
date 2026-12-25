defmodule Helyx.Transport.WebSocket.Authority do
  @moduledoc """
  The authority of the connections of `Helyx.Transport.WebSocket`: who a
  connection is, and what it may do. A product gives it with the option
  `authority: {module, arg}`; `Helyx.Hub.authority/1` gives the value for a
  Hub. The transport names no Hub module.

  Each callback runs in the process of the transport that calls it.
  """

  @typedoc "The second element of the `:authority` option."
  @type arg :: term()

  @typedoc "The credential of a connection that `hello/2` returned, opaque to the transport."
  @type auth :: term()

  @typedoc """
  The `hello` of a connection: the nonce of its challenge, the `token` and
  `proof` fields of the frame (each nil when absent), and the connection pid.
  """
  @type hello :: %{
          nonce: binary(),
          token: String.t() | nil,
          proof: String.t() | nil,
          connection: pid()
        }

  @typedoc "A wire error code, such as `\"session_not_found\"`."
  @type code :: String.t()

  @typedoc "An operation name or an extension access level checked by `check/4`."
  @type target :: String.t() | Helyx.Transport.WebSocket.Extension.access()

  @doc """
  The credential of a connection, in the connection process. `:error`
  closes with `4401`; `{:error, :busy}` and an exit close with `4503`.
  """
  @callback hello(arg(), hello()) :: {:ok, auth()} | :error | {:error, :busy}

  @doc """
  Authorizes a request, pairing operation, subscription, or extension access
  level. Runs after the transport checks params, except for pairing operations
  (`:operator`), where `check/4` runs before `Pairing` validates `params`. An
  exit answers as a `timeout`.
  """
  @callback check(arg(), auth(), target(), params :: map()) :: :ok | {:error, code()}

  @doc """
  Runs `hub.*` and `session.organize` operations in the worker within the
  operation deadline. The transport does not call `check/4` first; this
  callback decides access. An exit answers as a `timeout`.
  """
  @callback run(arg(), auth(), op :: String.t(), params :: map()) ::
              {:ok, map()} | {:error, code(), text :: String.t()}

  @doc """
  The credential of a paired peer of the public listener, after the pairing
  checked the key of its row. `:error` closes with `4401`; `{:error, :busy}`
  closes with `4503`.
  """
  @callback paired(arg(), kind :: String.t(), name :: String.t(), connection :: pid()) ::
              {:ok, auth()} | :error | {:error, :busy}

  @doc """
  A request of the webhook path of the transport, `POST /hooks/<id>`.
  A transport whose authority does not export this callback answers 404.
  """
  @callback webhook(arg(), id :: String.t(), %{
              headers: [{String.t(), String.t()}],
              body: binary()
            }) ::
              {:ok, status :: 200..599, body :: String.t()}

  @doc """
  A records subscription of the connection: it registers `pid` and answers the
  first list and the feed process (`Helyx.Hub.RecordFeed`) to monitor. The
  transport does not call `check/4` first; this callback decides access. A
  transport whose authority does not export it answers `unknown_op`.
  """
  @callback records(arg(), auth(), pid()) ::
              {:ok, map(), pid() | nil} | {:error, code(), text :: String.t()}

  @optional_callbacks webhook: 3, paired: 4, records: 3
end
