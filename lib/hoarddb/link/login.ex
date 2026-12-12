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
defmodule Hoarddb.Link.Login do
  @moduledoc """
  The client side of the scram-argon2id login on one connection: two round trips,
  and the server must prove it holds the account's credential before the
  connection is used. The caller supplies `exchange`, a function that sends one
  login frame and returns the frame that answers it, so the exchange is tested
  without a socket.

  The Argon2id derivation (about 100 ms and 64 MiB) runs once per login, in the
  calling process, and the password is not kept.
  """

  alias Hoarddb.Auth.Scram
  alias Hoarddb.Bson.Document
  alias Hoarddb.Bson.ProtocolError
  alias Hoarddb.Bson.Reader
  alias Hoarddb.Bson.Value
  alias Hoarddb.Bson.Writer
  alias Hoarddb.Link.Error
  alias Hoarddb.Wire.Frame

  @mechanism "scram-argon2id"
  @client_name "hoarddb-elixir"
  @client_nonce_bytes 24

  @auth 0x01
  @auth_ok 0x02
  @auth_fail 0x03
  @auth_challenge 0x05
  @auth_proof 0x06
  @error 0xA2

  @type exchange :: (non_neg_integer(), binary() -> {:ok, Frame.t()} | {:error, Error.t()})

  @typedoc "What the server told this connection at login."
  @type info :: %{
          server_version: String.t(),
          protocol_version: integer(),
          capabilities: [String.t()],
          password_min_length: integer()
        }

  @typedoc """
  The keys one derivation made, with the salt and work factors it was made at. A
  client keeps them and answers every later connection's challenge from them, so
  Argon2id runs once per client.
  """
  @type derived :: %{salt: binary(), parameters: Scram.Parameters.t(), keys: Scram.Keys.t()}

  @doc """
  Logs `user` in with `password` over `exchange`. `address` only names the server in
  messages.
  """
  @spec run(String.t(), String.t(), String.t(), exchange()) :: {:ok, info()} | {:error, Error.t()}
  def run(user, password, address, exchange) do
    case login(user, password, address, exchange, nil) do
      {:ok, info, _derived} -> {:ok, info}
      {:error, error} -> {:error, error}
    end
  end

  @doc """
  Like `run/4`, and returns the keys the login used. With `derived` the password is
  not needed and nothing is derived: a challenge at another salt or work factors is
  refused with a `:salt_mismatch` error (carrying the `offer`) before any proof is
  sent.
  """
  @spec login(String.t(), String.t() | nil, String.t(), exchange(), derived() | nil) ::
          {:ok, info(), derived()} | {:error, Error.t()}
  def login(user, password, address, exchange, derived) do
    with :ok <- usable(user, password, derived),
         client_nonce = Base.encode64(:crypto.strong_rand_bytes(@client_nonce_bytes)),
         {:ok, first_message} <- scram(Scram.client_first(user, client_nonce)),
         {:ok, bare} <- scram(Scram.client_first_bare(user, client_nonce)),
         {:ok, challenge} <- exchange.(@auth, first_request(first_message)),
         {:ok, server_first} <- challenge_message(challenge, user, address),
         {:ok, offered} <-
           challenge(Scram.parse_server_first(server_first, client_nonce), address),
         {:ok, derived} <- keys_for(password, derived, offered, address) do
      keys = derived.keys
      auth_message = Scram.auth_message(bare, server_first, offered.combined_nonce)
      proof = Scram.client_proof(keys.client_key, keys.stored_key, auth_message)
      final = Scram.client_final(offered.combined_nonce, proof)

      with {:ok, reply} <- exchange.(@auth_proof, document([{"message", Value.string(final)}])),
           :ok <- accepted_frame(reply, user, address) do
        with {:ok, info} <-
               accepted(reply.payload, keys.server_key, auth_message, user, address) do
          {:ok, info, derived}
        end
      end
    end
  end

  defp usable(user, password, derived) do
    cond do
      derived == nil and password in [nil, ""] ->
        {:error,
         Error.new(
           :rejected,
           "There is no password to log in \"#{user}\" with. Fix: set the password: option."
         )}

      true ->
        case Scram.sasl_name(user) do
          {:ok, _name} -> :ok
          {:error, message} -> {:error, Error.new(:rejected, message)}
        end
    end
  end

  defp scram({:ok, text}), do: {:ok, text}
  defp scram({:error, message}), do: {:error, Error.new(:rejected, message)}

  defp challenge({:ok, offered}, _address), do: {:ok, offered}

  defp challenge({:error, detail}, address) do
    {:error,
     Error.new(
       :challenge_refused,
       "The server at #{address} sent a login challenge this driver refuses, so nothing was " <>
         "derived or sent: #{detail} Fix: connect to a hoardDB node of this version; check " <>
         "the address."
     )}
  end

  defp first_request(message) do
    document([
      {"mechanism", Value.string(@mechanism)},
      {"message", Value.string(message)},
      {"protocol_version", Value.int64(Frame.protocol_version())},
      {"capabilities", Value.array([])},
      {"client", Value.string(@client_name)}
    ])
  end

  defp document(pairs), do: pairs |> Document.new() |> Writer.write()

  defp keys_for(password, nil, offered, address) do
    case Scram.derive(password, offered.salt, offered.parameters) do
      {:ok, keys} ->
        {:ok, %{salt: offered.salt, parameters: offered.parameters, keys: keys}}

      {:error, message} ->
        {:error,
         Error.new(
           :challenge_refused,
           "The server at #{address} sent a login challenge this driver cannot derive " <>
             "from: #{message}. Fix: connect to a hoardDB node of this version; check that the address names a hoardDB server."
         )}
    end
  end

  defp keys_for(_password, derived, offered, address) do
    if Hoarddb.Link.Credential.fits?(derived, {offered.salt, offered.parameters}) do
      {:ok, derived}
    else
      {:error,
       %{
         Error.new(
           :salt_mismatch,
           "The server at #{address} challenged with a salt or work factors other than the " <>
             "ones this client derived its keys at, so no proof was sent. Fix: retry in a " <>
             "moment or use another node."
         )
         | offer: {offered.salt, offered.parameters}
       }}
    end
  end

  defp challenge_message(%Frame{opcode: @auth_challenge, payload: payload}, _user, address) do
    case read_text(payload, "message") do
      {:ok, text} ->
        {:ok, text}

      {:error, detail} ->
        {:error,
         Error.new(
           :challenge_refused,
           "The server at #{address} sent a login challenge this driver refuses, so nothing " <>
             "was derived or sent: #{detail}. Fix: connect to a hoardDB node of this " <>
             "version; check the address."
         )}
    end
  end

  defp challenge_message(frame, user, address), do: {:error, refused(frame, user, address)}

  defp accepted_frame(%Frame{opcode: @auth_ok}, _user, _address), do: :ok
  defp accepted_frame(frame, user, address), do: {:error, refused(frame, user, address)}

  defp accepted(payload, server_key, auth_message, user, address) do
    with {:ok, document} <- decode(payload, user, address),
         {:ok, %Value{type: :string, payload: server_final}} when server_final != "" <-
           fetch_or_missing(document, "server_final", user, address),
         true <- Scram.check_server_final(server_final, server_key, auth_message) do
      successful(document, user)
    else
      {:error, %Error{} = error} ->
        {:error, error}

      _other ->
        {:error,
         proof_failure(user, address, "its server_final does not check against this login's keys")}
    end
  end

  defp successful(document, user) do
    case Document.fetch(document, "success") do
      {:ok, %Value{type: :boolean, payload: false}} ->
        {:error,
         Error.new(
           :rejected,
           "The server refused the #{@mechanism} login for \"#{user}\" (not successful): " <>
             "#{end_sentence(text(document, "message"))} Fix: check the user name and the password."
         )}

      _ ->
        {:ok,
         %{
           server_version: text(document, "server_version"),
           protocol_version: number(document, "protocol_version"),
           capabilities: strings(document, "capabilities"),
           password_min_length: number(document, "password_min_length")
         }}
    end
  end

  defp fetch_or_missing(document, name, user, address) do
    case Document.fetch(document, name) do
      {:ok, value} -> {:ok, value}
      :error -> {:error, proof_failure(user, address, "its AUTH_OK carries no #{name}")}
    end
  end

  defp decode(payload, user, address) do
    {:ok, Reader.read(payload)}
  rescue
    error in ProtocolError ->
      {:error,
       proof_failure(user, address, "its AUTH_OK does not decode: #{Exception.message(error)}")}
  end

  defp proof_failure(user, address, detail) do
    Error.new(
      :server_proof_failed,
      "The server at #{address} could not prove it holds the credential of user \"#{user}\" " <>
        "(#{detail}); it is not the hoardDB node it claims to be, or its user store is " <>
        "damaged. Nothing was sent after the login. Fix: check the address and pin the " <>
        "server's key with fingerprint:."
    )
  end

  # A reply that is not the next step of the exchange.
  defp refused(%Frame{opcode: @auth_fail, payload: payload}, user, _address) do
    {reason, message} = auth_fail(payload)

    {kind, name, fix} =
      case reason do
        1 ->
          {:rejected, "CREDENTIALS",
           "Check the user name and the password (user \"#{user}\"). The driver does not retry a refused password."}

        5 ->
          {:protocol_mismatch, "PROTOCOL_MISMATCH",
           "Upgrade the driver or the server so both speak protocol version 1."}

        6 ->
          {:rate_limited, "RATE_LIMITED",
           "No credential was checked. Wait at least 5 seconds, then connect again; do not retry in a loop."}

        8 ->
          {:server_unavailable, "INTERNAL",
           "The node cannot answer a login yet. Retry in a moment or use another node."}

        9 ->
          {:exchange_broken, "EXCHANGE",
           "The login exchange broke its rules; report it with the server version."}

        other ->
          {:unexpected_reply, "UNKNOWN(#{other})", "Report the number with the server version."}
      end

    Error.new(
      kind,
      "The server refused the #{@mechanism} login for \"#{user}\" (#{name}): " <>
        "#{end_sentence(message)} Fix: #{fix}"
    )
  end

  defp refused(%Frame{opcode: @error, payload: payload}, user, address) do
    text =
      case read_text(payload, "message") do
        {:ok, text} -> text
        {:error, detail} -> "(an error frame this driver could not decode: #{detail})"
      end

    Error.new(
      :unexpected_reply,
      "The server at #{address} answered the login of \"#{user}\" with an error: #{text} " <>
        "Fix: if it names a connection limit, share one link across your workers or raise " <>
        "the server's per-address limit."
    )
  end

  defp refused(%Frame{opcode: opcode}, _user, address) do
    Error.new(
      :unexpected_reply,
      "The server at #{address} answered the login with an unexpected frame (opcode " <>
        "#{opcode}). Fix: check that the address is a hoardDB node."
    )
  end

  # An empty AUTH_FAIL is what older servers send for a refused password.
  defp auth_fail(<<>>), do: {1, ""}

  defp auth_fail(payload) do
    document = Reader.read(payload)
    reason = number(document, "reason")
    {if(reason in 1..255, do: reason, else: 1), text(document, "message")}
  rescue
    error in ProtocolError ->
      {8,
       "The server sent an AUTH_FAIL this driver could not decode (#{Exception.message(error)})."}
  end

  defp read_text(payload, name) do
    case payload |> Reader.read() |> Document.fetch(name) do
      {:ok, %Value{type: :string, payload: text}} -> {:ok, text}
      _ -> {:error, "its payload has no #{name}"}
    end
  rescue
    error in ProtocolError ->
      {:error, "its payload does not decode (#{Exception.message(error)})"}
  end

  defp text(document, name) do
    case Document.fetch(document, name) do
      {:ok, %Value{type: :string, payload: text}} -> text
      _ -> ""
    end
  end

  defp number(document, name) do
    case Document.fetch(document, name) do
      {:ok, %Value{type: type, payload: number}} when type in [:int32, :int64] -> number
      _ -> 0
    end
  end

  defp strings(document, name) do
    case Document.fetch(document, name) do
      {:ok, %Value{type: :array, payload: items}} ->
        for %Value{type: :string, payload: text} <- items, do: text

      _ ->
        []
    end
  end

  # The server's text is passed on verbatim; a full stop is added only so the
  # driver's own sentence that follows reads as one.
  defp end_sentence(""), do: ""

  defp end_sentence(text) do
    if String.ends_with?(text, [".", "!", "?"]), do: text, else: text <> "."
  end
end
