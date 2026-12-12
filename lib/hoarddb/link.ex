# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Boeger IT Sh.p.k
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

defmodule Hoarddb.Link do
  @moduledoc """
  One authenticated connection to one node: TLS 1.3 to the node's self-signed
  ed25519 certificate, trusted by pin, known-servers file or `insecure: true`
  (decided right after the handshake, before the password is used), the
  scram-argon2id login, and then any number of requests in flight, each matched to
  its reply by request id however the replies are ordered.

  The link never redials and never resends: a request whose answer did not come
  ends in an error that says what is known, and the caller decides.

      {:ok, link} =
        Hoarddb.Link.start_link(
          address: "localhost:7433",
          user: "ada",
          password: "secret",
          fingerprint: "SHA256:..."
        )

      {:ok, reply_frame} = Hoarddb.Link.call(link, encoded_frame, 5_000)

  ## Options

    * `:address` - `host:port`, `[v6]:port` or a bare host (port 7433).
    * `:user`, `:password` - the account. `:password` may be left out when
      `:derived` is given.
    * `:derived` - the keys of an earlier login (`derived/1`, `Hoarddb.Link.Login`):
      the login answers the challenge from them and runs no Argon2id, and a
      challenge at another salt fails with `:salt_mismatch` before any proof is
      sent.
    * `:fingerprint` / `:fingerprints` - the key the server printed at start.
    * `:known_servers` - the path of a known-servers trust file, used when no
      fingerprint is given.
    * `:insecure` - `true` to trust any key; the link says so on stderr.
    * `:dial_timeout` - milliseconds for the TCP and TLS connect (default 5000).
    * `:request_timeout` - milliseconds for each login step (default 30000).

  With none of the trust options set the link refuses to connect.
  """

  use GenServer

  alias Hoarddb.Link.Error
  alias Hoarddb.Link.Login
  alias Hoarddb.Trust.KnownServers
  alias Hoarddb.Trust.Policy
  alias Hoarddb.Wire.Frame

  @alpn "hoarddb/1"
  @prefix_size 5
  @id_size 16
  @default_dial_timeout 5_000
  @default_request_timeout 30_000

  defmodule State do
    @moduledoc false
    @enforce_keys [:socket, :address, :info]
    defstruct [:socket, :address, :info, :derived, buffer: <<>>, pending: %{}]
  end

  @doc """
  Dials the node, checks its key, logs in and starts the process that owns the
  connection. Fails with a `Hoarddb.Link.Error` before anything is spawned, so a
  refusal never crashes the caller.
  """
  @spec start_link(keyword()) :: {:ok, pid()} | {:error, Error.t()}
  def start_link(options) when is_list(options) do
    with {:ok, address} <- fetch_string(options, :address),
         {:ok, user} <- fetch_string(options, :user),
         {:ok, password} <- password(options),
         {:ok, policy} <- Policy.from_options(address, options),
         {:ok, host, port} <- split_address(address),
         {:ok, socket} <- dial(address, host, port, options),
         {:ok, info, derived} <- authenticate(socket, address, policy, user, password, options) do
      state = %State{socket: socket, address: address, info: info, derived: derived}

      case GenServer.start_link(__MODULE__, state) do
        {:ok, pid} ->
          :ok = :ssl.controlling_process(socket, pid)
          GenServer.cast(pid, :activate)
          {:ok, pid}

        {:error, reason} ->
          :ssl.close(socket)

          {:error,
           Error.new(
             :connection_failed,
             "The link process did not start: #{inspect(reason)}. Fix: check the options of Hoarddb.Link.start_link/1 and that the supervisor that starts it is running."
           )}
      end
    end
  end

  @doc """
  Sends one encoded frame (`Hoarddb.Wire.Frame.encode/1`) and returns the reply
  frame that carries the same request id. Calls from several processes are in
  flight together; each gets its own reply. A call that times out leaves the link
  open and drops its late reply.
  """
  @spec call(GenServer.server(), binary(), timeout()) ::
          {:ok, Frame.t()} | {:error, Error.t()}
  def call(link, frame_bytes, timeout) when is_binary(frame_bytes) do
    GenServer.call(link, {:call, frame_bytes, timeout}, :infinity)
  catch
    :exit, _reason ->
      {:error,
       Error.new(
         :connection_ended,
         "The connection is closed. Fix: connect again with Hoarddb.Link.start_link/1; if a " <>
           "write was in flight its outcome is unknown, so send it again under the same " <>
           "request id."
       )}
  end

  @doc "What the server told this connection at login."
  @spec info(GenServer.server()) :: Login.info()
  def info(link), do: GenServer.call(link, :info)

  @doc "The keys this connection's login used, for the next connection of the same account."
  @spec derived(GenServer.server()) :: Login.derived()
  def derived(link), do: GenServer.call(link, :derived)

  @doc "Closes the connection; calls still waiting end with a connection-ended error."
  @spec close(GenServer.server()) :: :ok
  def close(link), do: GenServer.stop(link, :normal)

  ## connect

  # With kept keys the password is not needed (the client no longer holds it).
  defp password(options) do
    if Keyword.get(options, :derived), do: {:ok, nil}, else: fetch_string(options, :password)
  end

  defp fetch_string(options, key) do
    case Keyword.get(options, key) do
      value when is_binary(value) and value != "" ->
        {:ok, value}

      _missing ->
        {:error, Error.new(:bad_option, "Option #{key}: is required. Fix: pass #{key}: \"...\".")}
    end
  end

  defp split_address(address) do
    case parse_address(String.trim(address)) do
      {:ok, host, port} when port in 1..65_535 -> {:ok, host, port}
      _ -> {:error, bad_address(address)}
    end
  end

  defp parse_address("[" <> rest) do
    with [host, tail] <- String.split(rest, "]", parts: 2),
         {:ok, tuple} <- :inet.parse_address(String.to_charlist(host)) do
      case tail do
        "" -> {:ok, tuple, KnownServers.default_port()}
        ":" <> port -> port(tuple, port)
        _ -> :error
      end
    else
      _ -> :error
    end
  end

  defp parse_address(text) do
    case String.split(text, ":") do
      [host] when host != "" -> {:ok, String.to_charlist(host), KnownServers.default_port()}
      [host, port] when host != "" -> port(String.to_charlist(host), port)
      _ -> :error
    end
  end

  defp port(host, text) do
    case Integer.parse(text) do
      {port, ""} -> {:ok, host, port}
      _ -> :error
    end
  end

  defp bad_address(address) do
    Error.new(
      :bad_option,
      "Option address: #{inspect(address)} is not host:port. Fix: write it as " <>
        "\"host:7433\", or \"[::1]:7433\" for an IPv6 address."
    )
  end

  defp dial(address, host, port, options) do
    {:ok, _apps} = Application.ensure_all_started(:ssl)
    timeout = Keyword.get(options, :dial_timeout, @default_dial_timeout)

    # The certificate is judged by the trust policy once the handshake is done and
    # before any application byte is sent, so the TLS layer itself verifies
    # nothing and sends no server name: the key is the identity, not a host name.
    tls_options = [
      versions: [:"tlsv1.3"],
      verify: :verify_none,
      server_name_indication: :disable,
      alpn_advertised_protocols: [@alpn],
      active: false,
      mode: :binary,
      packet: :raw,
      nodelay: true
    ]

    case :ssl.connect(host, port, tls_options, timeout) do
      {:ok, socket} ->
        {:ok, socket}

      {:error, reason} ->
        {:error,
         Error.new(
           :connection_failed,
           "Connecting to #{address} failed: #{format_reason(reason)}. Fix: check that " <>
             "hoarddb-server is running there and the address and port are right, or raise " <>
             "dial_timeout:."
         )}
    end
  end

  defp authenticate(socket, address, policy, user, password, options) do
    timeout = Keyword.get(options, :request_timeout, @default_request_timeout)

    with {:ok, der} <- peer_certificate(socket, address),
         :ok <- Policy.verify(policy, address, der),
         {:ok, info, derived} <-
           Login.login(
             user,
             password,
             address,
             &login_exchange(socket, address, &1, &2, timeout),
             Keyword.get(options, :derived)
           ) do
      {:ok, info, derived}
    else
      {:error, error} ->
        :ssl.close(socket)
        {:error, error}
    end
  end

  defp peer_certificate(socket, address) do
    case :ssl.peercert(socket) do
      {:ok, der} ->
        {:ok, der}

      {:error, _reason} ->
        {:error,
         Error.new(
           :unsupported_key,
           "The server at #{address} presented no certificate. Fix: check the address, and " <>
             "that hoarddb-server is what listens there."
         )}
    end
  end

  # One login frame: written under a fresh id, then the next frame read, before the
  # process that matches replies by id exists.
  defp login_exchange(socket, address, opcode, payload, timeout) do
    id = :crypto.strong_rand_bytes(@id_size)
    bytes = Frame.encode(Frame.new(opcode, id, payload))

    with :ok <- :ssl.send(socket, bytes),
         {:ok, frame} <- read_frame(socket, timeout) do
      {:ok, frame}
    else
      {:error, %Error{} = error} ->
        {:error, error}

      {:error, reason} ->
        {:error,
         Error.new(
           :connection_failed,
           "Sending the login to #{address} failed: #{format_reason(reason)}. Fix: check that " <>
             "hoarddb-server is running there; if the server closed the connection without a " <>
             "word it may be refusing connections from this host past its limit " <>
             "(HOARDDB_TCP_MAX_CONNS_PER_IP, 64 by default): share one link across your " <>
             "workers or raise that limit."
         )}
    end
  end

  defp read_frame(socket, timeout) do
    with {:ok, prefix} <- :ssl.recv(socket, @prefix_size, timeout),
         :ok <- judge_prefix(prefix),
         <<_version, length::little-unsigned-32>> = prefix,
         {:ok, body} <- :ssl.recv(socket, length, timeout) do
      decode(prefix <> body)
    end
  end

  defp judge_prefix(prefix) do
    <<version, length::little-unsigned-32>> = prefix

    if version != Frame.protocol_version() or length < Frame.min_length() or
         length > Frame.max_length() do
      # Frame.decode names the rule the prefix breaks, with its fix.
      decode(prefix)
    else
      :ok
    end
  end

  defp decode(bytes) do
    {:ok, Frame.decode(bytes)}
  rescue
    error in Frame.Refusal -> {:error, Error.new(:connection_ended, Exception.message(error))}
  end

  defp format_reason(reason) do
    case reason do
      {:tls_alert, {alert, text}} -> "TLS alert #{alert}: #{text}"
      other -> if is_atom(other), do: to_string(other), else: inspect(other)
    end
  end

  ## server

  @impl GenServer
  def init(%State{} = state), do: {:ok, state}

  @impl GenServer
  def handle_cast(:activate, %State{socket: socket} = state) do
    case :ssl.setopts(socket, active: :once) do
      :ok -> {:noreply, state}
      {:error, reason} -> end_connection(state, format_reason(reason))
    end
  end

  @impl GenServer
  def handle_call(:info, _from, %State{info: info} = state), do: {:reply, info, state}

  def handle_call(:derived, _from, %State{derived: derived} = state),
    do: {:reply, derived, state}

  def handle_call({:call, bytes, timeout}, from, %State{} = state) do
    case request_id(bytes) do
      {:error, error} ->
        {:reply, {:error, error}, state}

      {:ok, id} ->
        send_request(bytes, id, timeout, from, state)
    end
  end

  @impl GenServer
  def handle_info({:ssl, socket, data}, %State{socket: socket} = state) do
    case take_frames(state.buffer <> data, []) do
      {:ok, frames, rest} ->
        state = Enum.reduce(frames, %{state | buffer: rest}, &deliver/2)

        case :ssl.setopts(socket, active: :once) do
          :ok -> {:noreply, state}
          {:error, reason} -> end_connection(state, format_reason(reason))
        end

      {:error, message} ->
        end_connection(state, message)
    end
  end

  def handle_info({:ssl_closed, socket}, %State{socket: socket} = state) do
    end_connection(state, "the server closed the connection")
  end

  def handle_info({:ssl_error, socket, reason}, %State{socket: socket} = state) do
    end_connection(state, format_reason(reason))
  end

  def handle_info({:timeout, id}, %State{pending: pending} = state) do
    case Map.pop(pending, id) do
      {nil, _pending} ->
        {:noreply, state}

      {{from, _timer, timeout}, rest} ->
        GenServer.reply(from, {:error, timeout_error(state.address, id, timeout)})
        {:noreply, %{state | pending: rest}}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, %State{socket: socket} = state) do
    fail_pending(state, "the connection was closed by this client")
    :ssl.close(socket)
    :ok
  end

  defp request_id(bytes) do
    # Frame.decode validates the version, the length word and the whole frame, so a
    # request that is not a frame never reaches the wire.
    %Frame{request_id: id, length: length} = Frame.decode(bytes)

    if byte_size(bytes) == @prefix_size + length do
      {:ok, id}
    else
      {:error,
       Error.new(
         :bad_request,
         "The bytes passed to Hoarddb.Link.call/3 hold one frame and #{byte_size(bytes) - @prefix_size - length} " <>
           "more bytes. Fix: pass exactly the bytes of Hoarddb.Wire.Frame.encode/1."
       )}
    end
  rescue
    error in Frame.Refusal ->
      {:error,
       Error.new(
         :bad_request,
         "The bytes passed to Hoarddb.Link.call/3 are not a frame: #{Exception.message(error)}. Fix: pass the bytes that Hoarddb.Wire.Frame.encode/1 returns."
       )}
  end

  defp send_request(bytes, id, timeout, from, %State{pending: pending} = state) do
    if Map.has_key?(pending, id) do
      {:reply,
       {:error,
        Error.new(
          :duplicate_request_id,
          "Request id #{Base.encode16(id, case: :lower)} is already in flight on the " <>
            "connection to #{state.address}. Fix: give every call its own request id."
        )}, state}
    else
      case :ssl.send(state.socket, bytes) do
        :ok ->
          timer = Process.send_after(self(), {:timeout, id}, timeout)
          {:noreply, %{state | pending: Map.put(pending, id, {from, timer, timeout})}}

        {:error, reason} ->
          # A write that failed may have sent half a frame, so the stream cannot
          # be trusted afterwards.
          GenServer.reply(from, {:error, ended(state.address, format_reason(reason))})
          end_connection(state, format_reason(reason))
      end
    end
  end

  defp deliver(%Frame{request_id: id} = frame, %State{pending: pending} = state) do
    case Map.pop(pending, id) do
      {{from, timer, _timeout}, rest} ->
        Process.cancel_timer(timer)
        GenServer.reply(from, {:ok, frame})
        %{state | pending: rest}

      {nil, _pending} ->
        # A reply whose call gave up is dropped.
        state
    end
  end

  defp take_frames(<<version, length::little-unsigned-32, _::binary>> = buffer, frames) do
    if version != Frame.protocol_version() or length < Frame.min_length() or
         length > Frame.max_length() do
      refusal(binary_part(buffer, 0, @prefix_size))
    else
      total = @prefix_size + length

      if byte_size(buffer) >= total do
        <<whole::binary-size(total), rest::binary>> = buffer
        take_frames(rest, [Frame.decode(whole) | frames])
      else
        {:ok, Enum.reverse(frames), buffer}
      end
    end
  end

  defp take_frames(buffer, frames), do: {:ok, Enum.reverse(frames), buffer}

  defp refusal(prefix) do
    Frame.decode(prefix)
    {:error, "the server sent bytes that are not a frame"}
  rescue
    error in Frame.Refusal -> {:error, Exception.message(error)}
  end

  defp end_connection(%State{} = state, why) do
    fail_pending(state, why)
    {:stop, :normal, %{state | pending: %{}}}
  end

  defp fail_pending(%State{pending: pending, address: address}, why) do
    for {_id, {from, timer, _timeout}} <- pending do
      Process.cancel_timer(timer)
      GenServer.reply(from, {:error, ended(address, why)})
    end

    :ok
  end

  defp ended(address, why) do
    Error.new(
      :connection_ended,
      "The connection to #{address} ended: #{why}. Fix: connect again with " <>
        "Hoarddb.Link.start_link/1; if a write was in flight its outcome is unknown, so " <>
        "send it again under the same request id."
    )
  end

  defp timeout_error(address, id, timeout) do
    hex = Base.encode16(id, case: :lower)

    Error.new(
      :timeout,
      "No answer to request id #{hex} from #{address} within #{timeout} ms, so the server " <>
        "may or may not have applied it. Fix: to retry a write safely send it again under " <>
        "the same request id #{hex}, or give the call a longer timeout."
    )
  end
end
