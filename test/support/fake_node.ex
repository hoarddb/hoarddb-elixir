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
defmodule Hoarddb.Test.FakeNode do
  @moduledoc """
  A scripted stand-in for one hoardDB node: a TLS 1.3 listener with a throwaway
  ed25519 certificate that accepts one connection and hands it to a script. The
  certificate comes from the `openssl` binary, so its key is computed outside the
  driver and the fingerprint a test pins is not the driver's own arithmetic.
  """

  alias Hoarddb.Bson.Document
  alias Hoarddb.Bson.Reader
  alias Hoarddb.Bson.Value
  alias Hoarddb.Bson.Writer
  alias Hoarddb.Auth.Scram
  alias Hoarddb.Trust.Fingerprint
  alias Hoarddb.Wire.Frame

  @auth 0x01
  @auth_ok 0x02
  @auth_fail 0x03
  @auth_challenge 0x05
  @auth_proof 0x06

  defstruct [:address, :fingerprint, :pid, :dir]

  @doc """
  Starts the node. `script` is called in the accepting process with the TLS socket
  once the handshake is done; when it returns the socket is closed. The returned
  struct names the address and the fingerprint of the node's key.
  """
  @spec start((term() -> term())) :: %__MODULE__{}
  def start(script) do
    dir = Path.join(System.tmp_dir!(), "hoarddb-fake-node-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    key = Path.join(dir, "key.pem")
    cert = Path.join(dir, "cert.pem")

    {_, 0} =
      System.cmd(
        "openssl",
        ~w(req -x509 -newkey ed25519 -nodes -keyout #{key} -out #{cert} -subj /CN=node -days 2),
        stderr_to_stdout: true
      )

    {spki, 0} = System.cmd("openssl", ["pkey", "-in", key, "-pubout", "-outform", "DER"])
    fingerprint = spki |> binary_part(byte_size(spki), -32) |> Fingerprint.of()

    {:ok, _} = Application.ensure_all_started(:ssl)

    {:ok, listener} =
      :ssl.listen(0,
        certfile: String.to_charlist(cert),
        keyfile: String.to_charlist(key),
        versions: [:"tlsv1.3"],
        alpn_preferred_protocols: ["hoarddb/1"],
        reuseaddr: true,
        active: false,
        mode: :binary
      )

    {:ok, {_, port}} = :ssl.sockname(listener)

    pid =
      spawn_link(fn ->
        with {:ok, transport} <- :ssl.transport_accept(listener, 10_000),
             {:ok, socket} <- :ssl.handshake(transport, 10_000) do
          script.(socket)
          :ssl.close(socket)
        end

        :ssl.close(listener)
      end)

    %__MODULE__{address: "localhost:#{port}", fingerprint: fingerprint, pid: pid, dir: dir}
  end

  @doc "Reads one whole frame, or `{:error, reason}` when the peer closed or stayed silent."
  @spec read_frame(term(), timeout()) :: {:ok, Frame.t()} | {:error, term()}
  def read_frame(socket, timeout \\ 10_000) do
    with {:ok, prefix} <- :ssl.recv(socket, 5, timeout),
         <<_version, length::little-32>> = prefix,
         {:ok, body} <- :ssl.recv(socket, length, timeout) do
      {:ok, Frame.decode(prefix <> body)}
    end
  end

  @doc "Writes one frame."
  @spec send_frame(term(), non_neg_integer(), binary(), binary()) :: :ok | {:error, term()}
  def send_frame(socket, opcode, request_id, payload) do
    :ssl.send(socket, Frame.encode(Frame.new(opcode, request_id, payload)))
  end

  @doc """
  The server half of the login for account `user` with `password`: challenges,
  checks the proof, and answers AUTH_OK with a server-final the client can verify,
  or AUTH_FAIL (CREDENTIALS) when the proof is not the one the password makes.
  Returns `:ok` or `:rejected`. Options: `:salt` (the 16 bytes the node challenges
  with, to play a node that holds an older or newer copy of the account) and
  `:bad_signature`.
  """
  @spec login(term(), String.t(), String.t(), keyword()) :: :ok | :rejected | :challenged_only
  def login(socket, user, password, options \\ []) do
    case login_if_open(socket, user, password, options) do
      :closed -> raise "the client closed before the login began"
      other -> other
    end
  end

  @doc "Like `login/3`, but `:closed` when the client hangs up before its first login frame."
  @spec login_if_open(term(), String.t(), String.t(), keyword()) ::
          :ok | :rejected | :closed | :challenged_only
  def login_if_open(socket, user, password, options \\ []) do
    case read_frame(socket) do
      {:ok, %Frame{opcode: @auth} = first} -> login_from(first, socket, user, password, options)
      {:error, _closed} -> :closed
    end
  end

  defp login_from(
         %Frame{request_id: first_id, payload: first_payload},
         socket,
         user,
         password,
         options
       ) do
    "n,," <> bare = message(first_payload)
    ["n=" <> ^user, "r=" <> client_nonce] = String.split(bare, ",")

    salt = Keyword.get_lazy(options, :salt, fn -> :crypto.strong_rand_bytes(16) end)
    nonce = client_nonce <> Base.encode64(:crypto.strong_rand_bytes(18))
    server_first = "r=#{nonce},s=#{Base.encode64(salt)},i=3,k=65536,l=1"
    send_frame(socket, @auth_challenge, first_id, document(%{"message" => server_first}))

    case read_frame(socket) do
      {:ok, %Frame{opcode: @auth_proof} = proof} ->
        finish_login(proof, socket, {bare, password, salt, nonce, server_first}, options)

      {:error, _closed} ->
        # The client read the challenge and hung up without a proof.
        :challenged_only
    end
  end

  defp finish_login(
         %Frame{request_id: final_id, payload: final_payload},
         socket,
         {bare, password, salt, nonce, server_first},
         options
       ) do
    {:ok, keys} =
      Scram.derive(password, salt, %Scram.Parameters{
        iterations: 3,
        memory_kib: 65_536,
        parallelism: 1
      })

    auth_message = Scram.auth_message(bare, server_first, nonce)

    expected =
      Scram.client_final(
        nonce,
        Scram.client_proof(keys.client_key, keys.stored_key, auth_message)
      )

    if message(final_payload) == expected do
      signature = Scram.server_signature(keys.server_key, auth_message)
      # `bad_signature: true` is a server that does not hold the account's credential.
      signature =
        if options[:bad_signature],
          do: :crypto.exor(signature, <<1>> <> :binary.copy(<<0>>, byte_size(signature) - 1)),
          else: signature

      signature = Base.encode64(signature)

      ok =
        Document.new([
          {"server_final", Value.string("v=" <> signature)},
          {"success", Value.boolean(true)},
          {"server_version", Value.string("fake-node")},
          {"protocol_version", Value.int64(1)},
          {"capabilities", Value.array([])},
          {"password_min_length", Value.int32(8)}
        ])

      send_frame(socket, @auth_ok, final_id, Writer.write(ok))
      :ok
    else
      fail = %{"reason" => 1, "message" => "invalid credentials"}

      doc =
        Document.new([
          {"reason", Value.int32(fail["reason"])},
          {"message", Value.string(fail["message"])}
        ])

      send_frame(socket, @auth_fail, final_id, Writer.write(doc))
      :rejected
    end
  end

  @doc "A BSON document of text fields."
  @spec document(%{String.t() => String.t()}) :: binary()
  def document(fields) do
    fields
    |> Enum.map(fn {name, text} -> {name, Value.string(text)} end)
    |> Document.new()
    |> Writer.write()
  end

  defp message(payload) do
    {:ok, %Value{payload: text}} = payload |> Reader.read() |> Document.fetch("message")
    text
  end
end
